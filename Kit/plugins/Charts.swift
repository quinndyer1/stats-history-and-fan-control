//
//  Chart.swift
//  Kit
//
//  Created by Serhiy Mytrovtsiy on 17/04/2020.
//  Using Swift 5.0.
//  Running on macOS 10.15.
//
//  Copyright © 2020 Serhiy Mytrovtsiy. All rights reserved.
//
// swiftlint:disable file_length

import Cocoa
import QuartzCore
import Darwin
import Compression

// MARK: - Timestamped chart history policy

public enum ChartHistoryRange: String, CaseIterable {
    // Keep the original saved keys for 5m, 1h and Since boot.
    case recent, fifteenMinutes, hour, sixHours, day, boot
    public var title: String {
        switch self {
        case .recent: return "5m"
        case .fifteenMinutes: return "15m"
        case .hour: return "1h"
        case .sixHours: return "6h"
        case .day: return "24h"
        case .boot: return "Since boot"
        }
    }
    public var description: String {
        switch self {
        case .recent: return "Last 5 minutes"
        case .fifteenMinutes: return "Last 15 minutes"
        case .hour: return "Last hour"
        case .sixHours: return "Last 6 hours"
        case .day: return "Last 24 hours"
        case .boot: return "Since this Mac last restarted"
        }
    }
    public var seconds: TimeInterval? {
        switch self {
        case .recent: return 300
        case .fifteenMinutes: return 900
        case .hour: return 3600
        case .sixHours: return 21600
        case .day: return 86400
        case .boot: return nil
        }
    }
}

internal struct ChartHistorySample: Codable, Equatable {
    var time: TimeInterval
    var value: Double
    var gapBefore: Bool = false
    // A continuity ID survives first/min/max/last compaction. One old missing
    // interval must not turn every later observation in the bucket into a gap.
    var runID: Int64? = nil

    private enum CodingKeys: String, CodingKey { case time, value, gapBefore, runID }

    init(time: TimeInterval, value: Double, gapBefore: Bool = false, runID: Int64? = nil) {
        self.time = time; self.value = value; self.gapBefore = gapBefore; self.runID = runID
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.time = try values.decode(TimeInterval.self, forKey: .time)
        self.value = try values.decode(Double.self, forKey: .value)
        self.gapBefore = try values.decodeIfPresent(Bool.self, forKey: .gapBefore) ?? false
        self.runID = try values.decodeIfPresent(Int64.self, forKey: .runID)
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(self.time, forKey: .time)
        try values.encode(self.value, forKey: .value)
        // Keep the original key explicit so the prior app can read the archive
        // if the user rolls back this update.
        try values.encode(self.gapBefore, forKey: .gapBefore)
        try values.encodeIfPresent(self.runID, forKey: .runID)
    }
}

internal struct ChartHistoryBucket: Codable {
    var index: Int64
    var first: ChartHistorySample
    var last: ChartHistorySample
    var low: ChartHistorySample
    var high: ChartHistorySample
    var hasGap: Bool

    init(index: Int64, sample: ChartHistorySample) {
        self.index = index; self.first = sample; self.last = sample
        self.low = sample; self.high = sample; self.hasGap = sample.gapBefore
    }

    mutating func merge(_ other: ChartHistoryBucket) {
        self.last = other.last
        if other.low.value < self.low.value { self.low = other.low }
        if other.high.value > self.high.value { self.high = other.high }
        self.hasGap = self.hasGap || other.hasGap
    }

    var samples: [ChartHistorySample] {
        var seen = Set<TimeInterval>()
        return [self.first, self.low, self.high, self.last].sorted { $0.time < $1.time }.filter {
            seen.insert($0.time).inserted
        }.map {
            var point = $0
            // Old caches did not keep gap locations. Their uncertain buckets
            // remain separate observations instead of inventing continuity.
            if self.hasGap && point.runID == nil { point.gapBefore = true }
            return point
        }
    }
}

internal struct ChartHistorySeries: Codable {
    static let rawLimit = 7200
    static let bucketLimit = 512
    static let rollingBucketLimit = 721
    var raw: [ChartHistorySample] = []
    var buckets: [ChartHistoryBucket] = []
    var bucketWidth: TimeInterval = 5
    var expectedInterval: TimeInterval = 1
    var recentIntervals: [TimeInterval] = []
    var lastTime: TimeInterval?
    var currentRunID: Int64? = nil
    // Separate rolling detail from the all-boot archive. Otherwise a long boot
    // eventually makes even the 6h view use 20–40 minute buckets.
    var rollingBuckets: [ChartHistoryBucket]? = nil
    var rollingBucketWidth: TimeInterval? = nil

    mutating func append(value: Double, time: TimeInterval, bootTime: TimeInterval) {
        guard value.isFinite, time.isFinite, time >= bootTime, time - bootTime <= 315_360_000,
              time >= (self.lastTime ?? bootTime) else { return }
        if self.lastTime == time { return }
        let delta = self.lastTime.map { time - $0 }
        let gap = delta.map { $0 > max(5, self.expectedInterval * 3) } ?? false
        if let delta, delta > 0, delta <= 300 {
            self.recentIntervals.append(delta)
            if self.recentIntervals.count > 9 { self.recentIntervals.removeFirst() }
            let ordered = self.recentIntervals.sorted()
            self.expectedInterval = min(300, max(0.25, ordered[ordered.count / 2]))
        }
        if self.currentRunID == nil { self.currentRunID = 0 }
        if gap { self.currentRunID = (self.currentRunID ?? 0) + 1 }
        let point = ChartHistorySample(time: time, value: value, gapBefore: gap, runID: self.currentRunID)
        self.raw.append(point)
        self.lastTime = time
        if self.raw.count > Self.rawLimit { self.raw.removeFirst(self.raw.count - Self.rawLimit) }
        // Trim in batches so recording does not shift an hour of samples every second.
        if self.raw.count > 256, self.raw[255].time < time - 3600 {
            self.raw.removeAll { $0.time < time - 3600 }
        }
        let rollingWidth = self.rollingBucketWidth ?? 120
        self.rollingBucketWidth = rollingWidth
        if self.rollingBuckets == nil { self.rollingBuckets = [] }
        let rollingIndex = Int64((time - bootTime) / rollingWidth)
        let rollingBucket = ChartHistoryBucket(index: rollingIndex, sample: point)
        if self.rollingBuckets?.last?.index == rollingIndex {
            self.rollingBuckets![self.rollingBuckets!.count - 1].merge(rollingBucket)
        } else {
            self.rollingBuckets!.append(rollingBucket)
            let earliestIndex = rollingIndex - Int64(ceil(86400 / rollingWidth))
            self.rollingBuckets!.removeAll { $0.index < earliestIndex }
        }
        let index = Int64((time - bootTime) / self.bucketWidth)
        let bucket = ChartHistoryBucket(index: index, sample: point)
        if self.buckets.last?.index == index { self.buckets[self.buckets.count - 1].merge(bucket) }
        else { self.buckets.append(bucket) }
        while self.buckets.count > Self.bucketLimit {
            self.bucketWidth *= 2
            var compact: [ChartHistoryBucket] = []
            for var old in self.buckets {
                old.index /= 2
                if compact.last?.index == old.index { compact[compact.count - 1].merge(old) }
                else { compact.append(old) }
            }
            self.buckets = compact
        }
    }

    func query(start: TimeInterval, end: TimeInterval, limit: Int) -> [ChartHistorySample] {
        guard start.isFinite, end.isFinite, end > start, limit >= 2 else { return [] }
        let rawStart = self.raw.first?.time ?? .greatestFiniteMagnitude
        var visible: [ChartHistorySample] = []

        func appendBuckets(_ buckets: [ChartHistoryBucket], before cutoff: TimeInterval) {
            guard start < cutoff else { return }
            for bucket in buckets where bucket.last.time >= start && bucket.first.time <= end && bucket.first.time < cutoff {
                for sample in bucket.samples where sample.time >= start && sample.time <= end && sample.time < cutoff {
                    visible.append(sample)
                }
            }
        }

        // On a short boot the archive can have finer detail than the rolling
        // tier. Keep that detail after a relaunch, when raw samples are empty.
        if start < rawStart {
            if let rolling = self.rollingBuckets, let first = rolling.first,
               self.buckets.isEmpty || self.bucketWidth > (self.rollingBucketWidth ?? 120) {
                appendBuckets(self.buckets, before: min(rawStart, first.first.time))
                appendBuckets(rolling, before: rawStart)
            } else {
                appendBuckets(self.buckets, before: rawStart)
            }
        }
        visible.append(contentsOf: self.raw.lazy.filter { $0.time >= start && $0.time <= end })
        guard visible.count > limit else { return Self.markContinuity(visible) }
        // Keep both extrema in each time bin; averaging alone would erase spikes.
        let bins = max(1, limit / 4)
        let width = (end - start) / Double(bins)
        var compact: [ChartHistoryBucket] = []
        for point in visible {
            let index = min(Int64(bins - 1), Int64((point.time - start) / width))
            let bucket = ChartHistoryBucket(index: index, sample: point)
            if compact.last?.index == index { compact[compact.count - 1].merge(bucket) }
            else { compact.append(bucket) }
        }
        return Self.markContinuity(compact.flatMap { $0.samples })
    }

    private static func markContinuity(_ samples: [ChartHistorySample]) -> [ChartHistorySample] {
        var previous: ChartHistorySample?
        return samples.map { sample in
            var result = sample
            if let previous {
                if let previousID = previous.runID, let currentID = sample.runID {
                    // Retained extrema are observations, not evenly spaced bins.
                    // Connect only measurements from the same uninterrupted run.
                    result.gapBefore = previousID != currentID
                } else if previous.runID != nil || sample.runID != nil {
                    result.gapBefore = true
                }
            }
            previous = sample
            return result
        }
    }

    // Used only on a checkpoint copy if the fixed global cache budget would be
    // exceeded. Keep peaks and continuity; reduce rolling resolution, not the
    // collector's raw observations or its temperature baseline.
    mutating func compactRollingCheckpoint() -> Bool {
        guard let rolling = self.rollingBuckets, rolling.count > 1 else {
            if self.rollingBuckets != nil { self.rollingBuckets = nil; self.rollingBucketWidth = nil; return true }
            return false
        }
        self.rollingBucketWidth = (self.rollingBucketWidth ?? 120) * 2
        var compact: [ChartHistoryBucket] = []
        for var bucket in rolling {
            bucket.index /= 2
            if compact.last?.index == bucket.index { compact[compact.count - 1].merge(bucket) }
            else { compact.append(bucket) }
        }
        self.rollingBuckets = compact
        return true
    }

    // Chart extrema are useful for drawing, but bias a statistical baseline.
    // Use raw observations and weight each value only by a measured, uninterrupted
    // interval leading to the next reading. Never learn from sleep or extrapolate
    // the last value into unobserved time. The current/latest reading is excluded.
    func baseline(now: TimeInterval) -> Double? {
        guard now.isFinite else { return nil }
        let observations = self.raw.filter { $0.time <= now }.dropLast()
        guard observations.count >= 10 else { return nil }
        let start = now - 1800
        var weighted: [(value: Double, duration: TimeInterval)] = []
        var coverage: TimeInterval = 0
        var contributing = Set<TimeInterval>()
        for (previous, next) in zip(observations, observations.dropFirst()) {
            guard !next.gapBefore else { continue }
            let duration = min(now, next.time) - max(start, previous.time)
            guard duration > 0 else { continue }
            weighted.append((previous.value, duration))
            coverage += duration
            contributing.insert(previous.time)
            contributing.insert(next.time)
        }
        guard coverage >= 300, contributing.count >= 10 else { return nil }
        weighted.sort { $0.value < $1.value }
        let midpoint = coverage / 2
        var accumulated: TimeInterval = 0
        for (index, observation) in weighted.enumerated() {
            accumulated += observation.duration
            if accumulated == midpoint, index + 1 < weighted.count {
                return (observation.value + weighted[index + 1].value) / 2
            }
            if accumulated > midpoint { return observation.value }
        }
        return weighted.last?.value
    }

    var isValid: Bool {
        self.bucketWidth.isFinite && self.bucketWidth >= 5 && self.bucketWidth <= 315_360_000 &&
        self.expectedInterval.isFinite && self.expectedInterval >= 0.25 && self.expectedInterval <= 300 &&
        self.recentIntervals.count <= 9 && self.recentIntervals.allSatisfy { $0.isFinite && $0 > 0 && $0 <= 300 } &&
        self.buckets.count <= Self.bucketLimit && self.raw.count <= Self.rawLimit &&
        (self.rollingBucketWidth.map { $0.isFinite && $0 >= 120 && $0 <= 315_360_000 } ?? true) &&
        (self.rollingBuckets?.count ?? 0) <= Self.rollingBucketLimit &&
        (self.rollingBuckets ?? []).allSatisfy { bucket in
            bucket.index >= 0 && bucket.samples.allSatisfy { Self.isValidSample($0) }
        } &&
        (self.lastTime?.isFinite ?? true) && (self.currentRunID.map { $0 >= 0 && $0 <= 315_360_000 } ?? true) &&
        self.raw.allSatisfy { Self.isValidSample($0) } &&
        self.buckets.allSatisfy { bucket in
            bucket.index >= 0 && bucket.samples.allSatisfy { Self.isValidSample($0) }
        }
    }

    private static func isValidSample(_ sample: ChartHistorySample) -> Bool {
        sample.time.isFinite && sample.value.isFinite && (sample.runID.map { $0 >= 0 && $0 <= 315_360_000 } ?? true)
    }
}

public struct ChartTemperatureAppearance {
    public enum Component { case processor, battery, storage, ambient, other }
    public let fraction: Double
    public let description: String

    // One continuous palette for sensor labels and temperature history. Its
    // absolute component bounds stay fixed when changing the time window.
    internal static let paletteFractions: [Double] = [0, 0.40, 0.55, 0.82, 1]
    internal static var paletteColors: [NSColor] { [.systemBlue, .systemTeal, .systemOrange, .systemRed, .systemRed] }

    public var color: NSColor { Self.color(fraction: self.fraction) }

    internal static func color(fraction: Double) -> NSColor {
        let value = min(1, max(0, fraction))
        let stops = Self.paletteFractions
        let colors = Self.paletteColors
        for index in 1..<stops.count where value <= stops[index] {
            let progress = CGFloat((value - stops[index-1]) / (stops[index] - stops[index-1]))
            return Self.blend(colors[index-1], colors[index], fraction: progress)
        }
        return colors[colors.count-1]
    }

    private static func blend(_ first: NSColor, _ second: NSColor, fraction: CGFloat) -> NSColor {
        guard let a = first.usingColorSpace(.deviceRGB), let b = second.usingColorSpace(.deviceRGB) else { return first }
        let t = min(1, max(0, fraction))
        return NSColor(deviceRed: a.redComponent + (b.redComponent-a.redComponent)*t,
                       green: a.greenComponent + (b.greenComponent-a.greenComponent)*t,
                       blue: a.blueComponent + (b.blueComponent-a.blueComponent)*t, alpha: 1)
    }

    internal static func readableColor(_ color: NSColor, darkMode: Bool) -> NSColor {
        darkMode ? color : Self.blend(color, .labelColor, fraction: 0.32)
    }

    public func displayColor(darkMode: Bool) -> NSColor {
        Self.readableColor(self.color, darkMode: darkMode)
    }

    internal static func bounds(for component: Component) -> (lower: Double, upper: Double) {
        // Display ranges, never hardware damage or shutdown thresholds.
        switch component {
        case .processor: return (30, 90)
        case .battery: return (20, 45)
        case .storage: return (25, 70)
        case .ambient: return (15, 40)
        case .other: return (25, 75)
        }
    }

    public static func evaluate(celsius: Double, baseline: Double?, component: Component) -> ChartTemperatureAppearance? {
        guard celsius.isFinite, celsius >= -20, celsius <= 150 else { return nil }
        // These are visual display ranges, not hardware damage or shutdown limits.
        let bounds = Self.bounds(for: component)
        let absolute = min(1, max(0, (celsius - bounds.0) / (bounds.1 - bounds.0)))
        // History adjusts the shade within its absolute temperature band. A cool
        // component must not turn amber merely because it was previously idle,
        // and sustained high temperatures must never become a new cool normal.
        let relative: Double
        if let baseline, baseline.isFinite { relative = min(0.08, max(0, (celsius - baseline - 3) / 100)) }
        else { relative = 0 }
        let ceiling = absolute < 0.55 ? 0.55.nextDown : absolute < 0.82 ? 0.82.nextDown : 1
        let fraction = min(ceiling, absolute + relative)
        let description = absolute >= 0.82 ? "Hot" : absolute >= 0.55 ? "Warm" : "Cool"
        return ChartTemperatureAppearance(fraction: fraction, description: description)
    }
}


// A single fixed Celsius gradient is clipped to both the filled area and its
// smoothed edge. Building it once per visible draw costs a handful of stops,
// rather than recoloring each sample or learning a new palette from the view.
internal struct ChartTemperatureGradient {
    let gradient: CGGradient
    let start: CGPoint
    let end: CGPoint

    init?(component: ChartTemperatureAppearance.Component, x: CGFloat, darkMode: Bool = true, y: (Double) -> CGFloat) {
        let bounds = ChartTemperatureAppearance.bounds(for: component)
        var values: [(celsius: Double, color: NSColor)] = [(-20, .systemBlue)]
        for (fraction, color) in zip(ChartTemperatureAppearance.paletteFractions, ChartTemperatureAppearance.paletteColors) {
            values.append((bounds.lower + fraction * (bounds.upper - bounds.lower), color))
        }
        values.append((150, .systemRed))
        let first = y(values[0].celsius)
        let last = y(values[values.count-1].celsius)
        guard first.isFinite, last.isFinite, abs(last-first) > 0.001 else { return nil }
        var colors: [CGColor] = []
        var locations: [CGFloat] = []
        for value in values {
            let position = (y(value.celsius)-first)/(last-first)
            guard position.isFinite, let color = ChartTemperatureAppearance.readableColor(value.color, darkMode: darkMode).usingColorSpace(.deviceRGB)?.cgColor else { continue }
            // Some scales clamp values at the plot boundary. Only one stop is
            // needed at the resulting shared position.
            if let previous = locations.last, position <= previous { continue }
            locations.append(position)
            colors.append(color)
        }
        guard colors.count >= 2,
              let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: locations) else { return nil }
        self.gradient = gradient
        self.start = CGPoint(x: x, y: first)
        self.end = CGPoint(x: x, y: last)
    }

    func draw(in path: NSBezierPath, context: CGContext, opacity: CGFloat, strokeWidth: CGFloat? = nil) {
        context.saveGState()
        context.addPath(Self.cgPath(path))
        if let strokeWidth {
            context.setLineWidth(strokeWidth)
            context.setLineJoin(.round)
            context.setLineCap(.round)
            context.replacePathWithStrokedPath()
        }
        context.clip()
        context.setAlpha(opacity)
        context.drawLinearGradient(self.gradient, start: self.start, end: self.end,
                                   options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        context.restoreGState()
    }

    private static func cgPath(_ path: NSBezierPath) -> CGPath {
        // NSBezierPath.cgPath requires a newer macOS than Stats's macOS12
        // target. This bounded conversion also preserves cubic interpolation.
        let result = CGMutablePath()
        let points = UnsafeMutablePointer<NSPoint>.allocate(capacity: 3)
        defer { points.deallocate() }
        for index in 0..<path.elementCount {
            let element = path.element(at: index, associatedPoints: points)
            switch element {
            case .moveTo: result.move(to: points[0])
            case .lineTo: result.addLine(to: points[0])
            case .curveTo: result.addCurve(to: points[2], control1: points[0], control2: points[1])
            case .closePath: result.closeSubpath()
            default:
                if #available(macOS 14.0, *), element == .quadraticCurveTo {
                    result.addQuadCurve(to: points[1], control: points[0])
                }
            }
        }
        return result
    }
}

// MARK: - Local boot-session history cache

// The same cache path accepts the original JSON and a bounded LZFSE envelope.
// Its length is checked before allocation; a complete stream and exact length
// are required so a damaged header cannot request unbounded decompression.
internal enum ChartHistoryCacheCodec {
    static let maximumBytes = 64 * 1024 * 1024
    static let magic = Array("STHSLZ01".utf8)
    static let headerBytes = 20

    // Encode each series once and assemble the standard JSON envelope from
    // already escaped JSON values. This avoids encoding the whole cache a second
    // time solely to enforce its fixed budget.
    static func checkpoint(bootID: String, series: [String: ChartHistorySeries]) -> Data? {
        let encoder = JSONEncoder()
        guard let encodedBootID = try? encoder.encode(bootID) else { return nil }
        let keys = series.keys.sorted()
        var encodedKeys: [String: Data] = [:]
        var overhead = encodedBootID.count + 64
        for key in keys {
            guard let encodedKey = try? encoder.encode(key) else { return nil }
            encodedKeys[key] = encodedKey
            overhead += encodedKey.count + 2
        }
        let budget = (Self.maximumBytes - overhead) / max(1, series.count)
        guard budget > 0 else { return nil }
        var result = Data("{\"version\":1,\"bootID\":".utf8)
        result.append(encodedBootID)
        result.append(Data(",\"series\":{".utf8))
        for (index, key) in keys.enumerated() {
            guard var value = series[key], var encoded = try? encoder.encode(value) else { return nil }
            while encoded.count > budget {
                guard value.compactRollingCheckpoint(), let reduced = try? encoder.encode(value) else { return nil }
                encoded = reduced
            }
            if index > 0 { result.append(0x2c) }
            result.append(encodedKeys[key]!)
            result.append(0x3a)
            result.append(encoded)
        }
        result.append(Data("}}".utf8))
        return result.count <= Self.maximumBytes ? result : nil
    }

    static func encode(_ json: Data) -> Data? {
        guard !json.isEmpty, json.count <= Self.maximumBytes else { return nil }
        var compressed = Data(count: min(Self.maximumBytes - Self.headerBytes, json.count + 65_536))
        let count = compressed.withUnsafeMutableBytes { destination in
            json.withUnsafeBytes { source in
                compression_encode_buffer(destination.bindMemory(to: UInt8.self).baseAddress!, destination.count,
                    source.bindMemory(to: UInt8.self).baseAddress!, source.count, nil, COMPRESSION_LZFSE)
            }
        }
        guard count > 0 else { return nil }
        compressed.count = count
        var result = Data(Self.magic)
        let length = UInt64(json.count)
        for shift in stride(from: 56, through: 0, by: -8) { result.append(UInt8((length >> shift) & 0xff)) }
        let payloadLength = UInt32(compressed.count)
        for shift in stride(from: 24, through: 0, by: -8) { result.append(UInt8((payloadLength >> shift) & 0xff)) }
        result.append(compressed)
        return result
    }

    static func decode(_ data: Data) -> Data? {
        guard !data.isEmpty, data.count <= Self.maximumBytes else { return nil }
        // The JSON decoder still validates the original, uncompressed format.
        guard data.starts(with: Self.magic) else { return data }
        guard data.count > Self.headerBytes else { return nil }
        let length = data.dropFirst(8).prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        guard length > 0, length <= UInt64(Self.maximumBytes) else { return nil }
        let payloadLength = data.dropFirst(16).prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard payloadLength == data.count - Self.headerBytes else { return nil }
        var json = Data(count: Int(length))
        let valid = json.withUnsafeMutableBytes { destination in
            data.withUnsafeBytes { source in
                let sourcePointer = source.bindMemory(to: UInt8.self).baseAddress!.advanced(by: Self.headerBytes)
                let destinationPointer = destination.bindMemory(to: UInt8.self).baseAddress!
                var stream = compression_stream(dst_ptr: destinationPointer, dst_size: 0,
                                                src_ptr: sourcePointer, src_size: 0, state: nil)
                guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_LZFSE) == COMPRESSION_STATUS_OK else { return false }
                defer { compression_stream_destroy(&stream) }
                stream.src_ptr = sourcePointer
                stream.src_size = data.count - Self.headerBytes
                stream.dst_ptr = destinationPointer
                stream.dst_size = destination.count
                let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                return status == COMPRESSION_STATUS_END && stream.src_size == 0 && stream.dst_size == 0
            }
        }
        return valid ? json : nil
    }

    static func read(from file: URL) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        do {
            let length = try handle.seekToEnd()
            guard length > 0, length <= UInt64(Self.maximumBytes) else { return nil }
            try handle.seek(toOffset: 0)
            var data = Data()
            data.reserveCapacity(Int(length))
            while data.count < Int(length) {
                guard let part = try handle.read(upToCount: Int(length) - data.count), !part.isEmpty else { return nil }
                data.append(part)
            }
            // Reject a file that grew after its bounded length was measured.
            guard (try handle.read(upToCount: 1) ?? Data()).isEmpty else { return nil }
            return Self.decode(data)
        } catch { return nil }
    }

    static func write(_ data: Data, to file: URL) throws {
        guard !data.isEmpty, data.count <= Self.maximumBytes else {
            throw CocoaError(.fileWriteOutOfSpace)
        }
        let directory = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        let temporary = directory.appendingPathComponent(".ChartHistory-\(UUID().uuidString).tmp")
        var descriptor = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer {
            if descriptor >= 0 { Darwin.close(descriptor) }
            Darwin.unlink(temporary.path)
        }
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let written = Darwin.write(descriptor, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if written < 0 && errno == EINTR { continue }
                guard written > 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(written < 0 ? errno : EIO)) }
                offset += written
            }
        }
        let closed = Darwin.close(descriptor)
        descriptor = -1
        guard closed == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        guard Darwin.rename(temporary.path, file.path) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    }
}

public final class ChartHistoryStore {
    public static let shared = ChartHistoryStore()
    private static let seriesLimit = 256
    private let queue = DispatchQueue(label: "eu.exelban.Stats.ChartHistory", qos: .utility)
    private let persistenceQueue = DispatchQueue(label: "eu.exelban.Stats.ChartHistory.Cache", qos: .utility)
    private var series: [String: ChartHistorySeries] = [:]
    private var dirty = false
    private var baselines: [String: (time: TimeInterval, value: Double?)] = [:]
    private var timer: DispatchSourceTimer?
    private let file: URL?
    private let bootID: String
    public let bootTime: TimeInterval
    private struct Cache: Codable {
        let version: Int
        let bootID: String
        var series: [String: ChartHistorySeries]
    }

    internal init(file: URL? = nil, bootID: String? = nil, bootTime: TimeInterval? = nil, schedulesSave: Bool = true) {
        var size = 0
        sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0)
        var bytes = [CChar](repeating: 0, count: max(1, size))
        let status = sysctlbyname("kern.bootsessionuuid", &bytes, &size, nil, 0)
        self.bootID = bootID ?? (status == 0 ? String(cString: bytes) : UUID().uuidString)
        var boot = timeval()
        var bootSize = MemoryLayout<timeval>.size
        let bootStatus = sysctlbyname("kern.boottime", &boot, &bootSize, nil, 0)
        self.bootTime = bootTime ?? (bootStatus == 0 ? Double(boot.tv_sec) : Date().timeIntervalSince1970 - ProcessInfo.processInfo.systemUptime)
        #if STATS_HISTORY_ONLY
        let directory = Store.historyIdentifier
        #else
        let directory = "eu.exelban.Stats"
        #endif
        self.file = file ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent(directory).appendingPathComponent("ChartHistory-v1.json")
        if let file = self.file, let json = ChartHistoryCacheCodec.read(from: file),
           let cache = try? JSONDecoder().decode(Cache.self, from: json),
           cache.version == 1, cache.bootID == self.bootID, cache.series.count <= Self.seriesLimit {
            let latest = Date().timeIntervalSince1970 + 300
            self.series = cache.series.filter {
                $0.value.isValid && ($0.value.lastTime.map { $0 >= self.bootTime && $0 <= latest } ?? true)
            }
        }
        if schedulesSave {
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + 60, repeating: 60, leeway: .seconds(10))
            timer.setEventHandler { [weak self] in self?.saveLocked() }
            timer.resume()
            self.timer = timer
            NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { [weak self] _ in
                self?.flush()
            }
        }
    }

    deinit { self.timer?.cancel() }

    public func append(key: String, value: Double, date: Date = Date()) {
        guard !key.isEmpty, key.count <= 256, value.isFinite else { return }
        self.queue.sync {
            guard self.series[key] != nil || self.series.count < Self.seriesLimit else { return }
            self.series[key, default: ChartHistorySeries()].append(value: value, time: date.timeIntervalSince1970, bootTime: self.bootTime)
            self.dirty = true
        }
    }

    internal func snapshot(key: String, range: ChartHistoryRange, now: Date = Date(), limit: Int = 800) -> (samples: [ChartHistorySample], start: TimeInterval, end: TimeInterval) {
        let end = now.timeIntervalSince1970
        let start = max(self.bootTime, range.seconds.map { end - $0 } ?? self.bootTime)
        return self.queue.sync { (self.series[key]?.query(start: start, end: max(start + 1, end), limit: limit) ?? [], start, max(start + 1, end)) }
    }

    public func baseline(key: String, now: Date = Date()) -> Double? {
        self.queue.sync {
            let time = now.timeIntervalSince1970
            guard time.isFinite, let series = self.series[key] else { return nil }
            if let cached = self.baselines[key], time >= cached.time, time - cached.time < 30 {
                return cached.value
            }
            let value = series.baseline(now: time)
            self.baselines[key] = (time, value)
            return value
        }
    }

    internal func flush() {
        self.queue.sync { self.saveLocked() }
        self.persistenceQueue.sync {}
    }

    private func saveLocked() {
        guard self.dirty, let file = self.file else { return }
        // The archive contains all observations at bounded resolution; recent raw
        // points need not be duplicated on disk every minute.
        var archived = self.series
        for key in archived.keys { archived[key]?.raw = [] }
        let cache = Cache(version: 1, bootID: self.bootID, series: archived)
        self.dirty = false
        // Encoding and disk I/O never hold the collector's serial queue.
        self.persistenceQueue.async {
            guard let json = ChartHistoryCacheCodec.checkpoint(bootID: cache.bootID, series: cache.series),
                  let data = ChartHistoryCacheCodec.encode(json) else { return }
            do {
                try ChartHistoryCacheCodec.write(data, to: file)
            } catch { /* History is optional; a cache failure must not stop sensors. */ }
        }
    }
}

// MARK: - History time axis

internal enum ChartHistoryAxis {
    struct Label {
        let time: TimeInterval
        let x: Double
        let width: Double
    }

    static func dateFormat(range: ChartHistoryRange, span: TimeInterval) -> String {
        if range == .boot || span > 86400 { return "MM/dd HH:mm" }
        return range == .recent ? "HH:mm:ss" : "HH:mm"
    }

    /// Endpoints belong to the requested time window, even when collection
    /// started later or missing observations leave part of that window blank.
    static func labels(start: TimeInterval, end: TimeInterval, plotWidth: Double, textWidths: [Double], spacing: Double = 8) -> [Label] {
        guard start.isFinite, end.isFinite, end > start, plotWidth.isFinite,
              textWidths.count == 3, textWidths.allSatisfy({ $0.isFinite && $0 >= 0 }),
              plotWidth >= textWidths[0] + textWidths[2] + spacing else { return [] }
        let first = Label(time: start, x: 0, width: textWidths[0])
        let last = Label(time: end, x: plotWidth - textWidths[2], width: textWidths[2])
        let middle = Label(time: start + (end - start)/2, x: (plotWidth - textWidths[1])/2, width: textWidths[1])
        if middle.x >= first.width + spacing && middle.x + middle.width + spacing <= last.x {
            return [first, middle, last]
        }
        return [first, last]
    }
}

// MARK: - History range control

private final class ChartHistoryRangeControl: NSSegmentedControl {
    static let preferredWidth: CGFloat = 224
    var onSelect: ((ChartHistoryRange) -> Void)?
    init(range: ChartHistoryRange) {
        super.init(frame: .zero)
        self.segmentCount = ChartHistoryRange.allCases.count
        self.trackingMode = .selectOne
        self.segmentStyle = .rounded
        self.controlSize = .mini
        self.font = .systemFont(ofSize: 10, weight: .medium)
        let widths: [CGFloat] = [30, 34, 28, 28, 34, 70]
        for (index, range) in ChartHistoryRange.allCases.enumerated() {
            self.setLabel(range.title, forSegment: index)
            self.setWidth(widths[index], forSegment: index)
            self.setToolTip(range.description, forSegment: index)
        }
        self.select(range)
        self.target = self; self.action = #selector(self.changed)
        self.toolTip = "Choose 5 minutes, 15 minutes, 1 hour, 6 hours, 24 hours, or since the last restart. Blank gaps mean no readings were recorded. Narrow columns are isolated older readings with reduced detail. Curves retain measured highs and lows."
        self.setAccessibilityLabel("History time range")
        self.setAccessibilityHelp("Choose how much recorded history to show. Missing readings remain blank.")
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func select(_ range: ChartHistoryRange) {
        self.selectedSegment = ChartHistoryRange.allCases.firstIndex(of: range) ?? 0
        self.setAccessibilityValue(range.description)
    }
    @objc private func changed() {
        guard ChartHistoryRange.allCases.indices.contains(self.selectedSegment) else { return }
        let range = ChartHistoryRange.allCases[self.selectedSegment]
        self.setAccessibilityValue(range.description)
        self.onSelect?(range)
    }
}

private func sanitized(_ values: [ColorValue]) -> [ColorValue] {
    values.map { v in
        guard !v.value.isFinite else { return v }
        var clean = ColorValue(0, color: v.color)
        clean.ts = v.ts
        return clean
    }
}

internal func scaleValue(scale: Scale = .linear, value: Double, maxValue: Double, zeroValue: Double, maxHeight: CGFloat, limit: Double) -> CGFloat {
    var value = value
    if scale == .none && value > 1 && maxValue != 0 {
        value /= maxValue
    }
    var localMaxValue = maxValue
    var y = value * maxHeight
    
    switch scale {
    case .square:
        if value > 0 {
            value = sqrt(value)
        }
        if localMaxValue > 0 {
            localMaxValue = sqrt(maxValue)
        }
    case .cube:
        if value > 0 {
            value = cbrt(value)
        }
        if localMaxValue > 0 {
            localMaxValue = cbrt(maxValue)
        }
    case .logarithmic:
        if value > 0 {
            value = log(value/zeroValue)
        }
        if localMaxValue > 0 {
            localMaxValue = log(maxValue/zeroValue)
        }
    case .fixed:
        if value > limit {
            value = limit
        }
        localMaxValue = limit
    default: break
    }
    
    if value < 0 {
        value = 0
    }
    if localMaxValue <= 0 {
        localMaxValue = 1
    }
    
    if scale != .none {
        y = (maxHeight * value)/localMaxValue
    }
    
    return y
}

private func drawToolTip(_ frame: NSRect, _ point: CGPoint, value: String, subtitle: String? = nil) {
    guard !value.isEmpty else { return }
    
    let compact = frame.height < 100 || frame.width < 220
    let margin: CGFloat = compact ? 3 : 6
    let available = frame.insetBy(dx: margin, dy: margin)
    let paddingX: CGFloat = compact ? 6 : 10
    let paddingY: CGFloat = compact ? 3 : 7
    let spacing: CGFloat = compact ? 1 : 3
    let gap: CGFloat = compact ? 8 : 12
    
    let paragraph = NSMutableParagraphStyle()
    paragraph.lineBreakMode = .byTruncatingTail
    
    let valueString = NSAttributedString(string: value, attributes: [
        .font: NSFont.monospacedDigitSystemFont(ofSize: compact ? 11 : 12, weight: .semibold),
        .foregroundColor: NSColor.labelColor,
        .paragraphStyle: paragraph
    ])
    
    let subtitleString = NSAttributedString(string: subtitle ?? "", attributes: [
        .font: NSFont.monospacedDigitSystemFont(ofSize: compact ? 9 : 10, weight: .regular),
        .foregroundColor: NSColor.secondaryLabelColor,
        .paragraphStyle: paragraph
    ])
    
    let valueHeight = ceil(valueString.size().height)
    let subtitleHeight = ceil(subtitleString.size().height)
    let showSubtitle = subtitle != nil && valueHeight + subtitleHeight + spacing + paddingY*2 <= available.height
    
    let width = min(
        ceil(max(valueString.size().width, showSubtitle ? subtitleString.size().width : 0)) + paddingX*2,
        available.width
    )
    let height = valueHeight + (showSubtitle ? subtitleHeight + spacing : 0) + paddingY*2
    guard width > paddingX*2, height <= available.height else { return }
    
    let x = point.x + width + gap > available.maxX ? point.x - width - gap : point.x + gap
    let y = point.y + height + gap > available.maxY ? point.y - height - gap : point.y + gap
    let rect = CGRect(
        x: max(available.minX, min(x, available.maxX - width)),
        y: max(available.minY, min(y, available.maxY - height)),
        width: width,
        height: height
    )
    
    let radius: CGFloat = compact ? 6 : 8
    let box = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
    
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.12)
    shadow.shadowBlurRadius = compact ? 4 : 8
    shadow.shadowOffset = NSSize(width: 0, height: compact ? -1 : -2)
    shadow.set()
    
    NSColor.windowBackgroundColor.setFill()
    box.fill()
    NSGraphicsContext.restoreGraphicsState()
    
    NSColor.separatorColor.setStroke()
    box.lineWidth = 0.5
    box.stroke()
    
    valueString.draw(in: CGRect(
        x: rect.minX+paddingX,
        y: rect.maxY-paddingY-valueHeight,
        width: width-paddingX*2,
        height: valueHeight
    ))
    if showSubtitle {
        subtitleString.draw(in: CGRect(
            x: rect.minX+paddingX,
            y: rect.minY+paddingY,
            width: width-paddingX*2,
            height: subtitleHeight
        ))
    }
}

// MARK: - Shape-preserving history interpolation

internal enum ChartHistoryCurve {
    struct Segment {
        let end: CGPoint
        let control1: CGPoint
        let control2: CGPoint
    }

    // Interpolate the measured points without averaging away peaks. Weighted
    // harmonic tangents stop at local extrema, and the controls stay inside each
    // interval's measured range, so a curve cannot invent an overshoot.
    static func segments(_ points: [CGPoint]) -> [Segment] {
        guard points.count >= 2 else { return [] }
        let widths = zip(points, points.dropFirst()).map { max(CGFloat.ulpOfOne, $1.x - $0.x) }
        let slopes = zip(points, points.dropFirst()).enumerated().map { index, pair in
            (pair.1.y - pair.0.y) / widths[index]
        }
        var tangents = Array(repeating: CGFloat(0), count: points.count)
        tangents[0] = slopes[0]; tangents[points.count - 1] = slopes[slopes.count - 1]
        if points.count > 2 {
            for index in 1..<(points.count - 1) {
                let before = slopes[index - 1], after = slopes[index]
                guard before != 0, after != 0, (before > 0) == (after > 0) else { continue }
                let leftWeight = 2 * widths[index] + widths[index - 1]
                let rightWeight = widths[index] + 2 * widths[index - 1]
                tangents[index] = (leftWeight + rightWeight) / (leftWeight / before + rightWeight / after)
            }
        }
        return (0..<(points.count - 1)).map { index in
            let first = points[index], last = points[index + 1], third = widths[index] / 3
            let lower = min(first.y, last.y), upper = max(first.y, last.y)
            return Segment(end: last,
                control1: CGPoint(x: first.x + third, y: min(upper, max(lower, first.y + tangents[index] * third))),
                control2: CGPoint(x: last.x - third, y: min(upper, max(lower, last.y - tangents[index + 1] * third))))
        }
    }
}

public class ChartView: NSView {
    public var id: String = UUID().uuidString
    fileprivate let stateQueue: DispatchQueue
    
    fileprivate var animationEnabled: Bool = false
    fileprivate let animationDuration: CFTimeInterval = 0.25
    
    fileprivate init(frame: NSRect, queueLabel: String) {
        self.stateQueue = DispatchQueue(label: queueLabel, attributes: .concurrent)
        super.init(frame: frame)
        self.wantsLayer = true
        self.layerContentsRedrawPolicy = .onSetNeedsDisplay
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    fileprivate func read<T>(_ block: () -> T) -> T {
        self.stateQueue.sync(execute: block)
    }
    
    fileprivate func write(_ block: @escaping () -> Void) {
        self.stateQueue.async(flags: .barrier, execute: block)
    }
    
    fileprivate func displayIfVisible() {
        self.onMain { [weak self] in
            guard let self, self.window?.isVisible ?? false else { return }
            self.needsDisplay = true
        }
    }
    
    public func setAnimation(_ enabled: Bool) {
        self.write { self.animationEnabled = enabled }
    }
    
    fileprivate var animationsAllowed: Bool {
        self.read { self.animationEnabled } && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }
    
    fileprivate func onMain(_ block: @escaping () -> Void) {
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }
    
    fileprivate func fadeTransition() {
        let transition = CATransition()
        transition.type = .fade
        transition.duration = self.animationDuration
        transition.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        self.layer?.add(transition, forKey: kCATransition)
    }
    
    fileprivate func fadeOrDisplay() {
        self.onMain { [weak self] in
            guard let self, self.window?.isVisible ?? false else { return }
            if self.animationsAllowed {
                self.fadeTransition()
            }
            self.needsDisplay = true
        }
    }
}

public final class LineChartData {
    private let lock = NSLock()
    private var points: [DoubleValue?]
    private var head: Int = 0
    
    public init(capacity: Int) {
        self.points = Array(repeating: nil, count: max(capacity, 2))
    }
    
    public var capacity: Int {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.points.count
    }
    
    public func snapshot() -> [DoubleValue?] {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.orderedPointsLocked()
    }
    
    public func append(_ value: DoubleValue) {
        var value = value
        if !value.value.isFinite {
            let ts = value.ts
            value = DoubleValue(0)
            value.ts = ts
        }
        self.lock.lock()
        defer { self.lock.unlock() }
        let n = self.points.count
        guard n > 0 else { return }
        
        if let stats = self.intervalStatsLocked() {
            let gap = value.ts.timeIntervalSince(stats.lastTs)
            if gap >= 2.0, gap > stats.typical * 1.5 {
                let missing = min(Int((gap / stats.typical).rounded()) - 1, n - 1)
                for _ in 0..<max(0, missing) {
                    self.points[self.head] = nil
                    self.head = (self.head + 1) % n
                }
            }
        }
        
        self.points[self.head] = value
        self.head = (self.head + 1) % n
    }
    
    fileprivate func clear() {
        self.lock.lock()
        defer { self.lock.unlock() }
        self.points = Array(repeating: nil, count: self.points.count)
        self.head = 0
    }
    
    public func resize(_ capacity: Int) {
        let capacity = max(capacity, 2)
        self.lock.lock()
        defer { self.lock.unlock() }
        guard self.points.count != capacity else { return }
        let ordered = self.orderedPointsLocked()
        if capacity < ordered.count {
            self.points = Array(ordered.suffix(capacity))
        } else {
            self.points = Array(repeating: nil, count: capacity - ordered.count) + ordered
        }
        self.head = 0
    }
    
    public func setPoints(_ points: [DoubleValue]) {
        self.lock.lock()
        defer { self.lock.unlock() }
        self.points = points.map { Optional($0) }
        self.head = 0
    }
    
    private func orderedPointsLocked() -> [DoubleValue?] {
        let n = self.points.count
        guard n > 0 else { return [] }
        var result: [DoubleValue?] = []
        result.reserveCapacity(n)
        for i in 0..<n {
            result.append(self.points[(self.head + i) % n])
        }
        return result
    }
    
    private func intervalStatsLocked() -> (lastTs: Date, typical: TimeInterval)? {
        var deltas: [TimeInterval] = []
        var prev: Date?
        var lastTs: Date?
        let n = self.points.count
        for i in 0..<n {
            let p = self.points[(self.head + i) % n]
            if let p {
                if let prev {
                    let d = p.ts.timeIntervalSince(prev)
                    if d > 0 { deltas.append(d) }
                }
                prev = p.ts
                lastTs = p.ts
            } else {
                prev = nil
            }
        }
        guard let lastTs, deltas.count >= 2 else { return nil }
        deltas.sort()
        return (lastTs, deltas[deltas.count / 2])
    }
    
}

public class LineChartView: ChartView {
    private final class PlotView: NSView {
        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            (self.superview as? LineChartView)?.drawChart()
        }
    }
    
    private let plot = PlotView()
    private let minMaxLabel = NSTextField(labelWithString: "")
    private static let xLegendFont = NSFont.systemFont(ofSize: 9, weight: .light)
    private static let xLegendSampleWidth = "00:00:00".widthOfString(usingFont: xLegendFont)
    
    private let dateFormatter = DateFormatter()
    
    private let history: LineChartData
    private var shadowPoints: [DoubleValue?] = []
    private var transparent: Bool = true
    private var gradientFill: Bool = true
    private var flipY: Bool = false
    private var minMax: Bool = false
    private var color: NSColor
    private var temperatureComponent: ChartTemperatureAppearance.Component?
    private var displaySmoothingThreshold: Double? = nil
    private var suffix: String
    private var toolTipFunc: ((DoubleValue) -> String)?
    private var isTooltipEnabled: Bool = true
    private var xLegend: Bool = false
    private var yLegend: Bool = false
    
    private var scale: Scale
    private var fixedScale: Double
    private var zeroValue: Double
    private let legendDateFormatter = DateFormatter()
    
    private var cursor: NSPoint? = nil
    private var stop: Bool = false
    private var lastSlideAt: CFTimeInterval = 0
    private var historyKey: String?
    private var historyRange: ChartHistoryRange = .recent
    private var historyControl: ChartHistoryRangeControl?
    private var historyHeaderHeight: CGFloat = 0
    private var shadowTimeWindow: (start: TimeInterval, end: TimeInterval)?
    
    private var tooltipEnabledSnapshot: Bool {
        self.read { self.isTooltipEnabled }
    }
    
    public init(
        frame: NSRect = .zero,
        num: Int = 60,
        suffix: String = "%",
        color: NSColor = .controlAccentColor,
        scale: Scale = .none,
        fixedScale: Double = 1,
        zeroValue: Double = 0.01,
        animation: Bool = true,
        history: LineChartData? = nil
    ) {
        self.history = history ?? LineChartData(capacity: num)
        self.suffix = suffix
        self.color = color
        self.scale = scale
        self.fixedScale = fixedScale
        self.zeroValue = zeroValue
        
        super.init(frame: frame, queueLabel: "eu.exelban.Stats.Charts.Line")
        self.animationEnabled = animation
        
        self.plot.frame = self.bounds
        self.plot.autoresizingMask = [.width, .height]
        self.plot.wantsLayer = true
        self.addSubview(self.plot)
        
        self.minMaxLabel.font = NSFont.systemFont(ofSize: 9, weight: .light)
        self.minMaxLabel.isHidden = true
        self.addSubview(self.minMaxLabel)
        
        self.dateFormatter.dateFormat = "dd/MM HH:mm:ss"
        self.legendDateFormatter.dateFormat = "HH:mm:ss"
        
        self.addTrackingArea(NSTrackingArea(
            rect: CGRect(x: 0, y: 0, width: self.frame.width, height: self.frame.height),
            options: [
                .activeAlways,
                .mouseEnteredAndExited,
                .mouseMoved,
                .inVisibleRect
            ],
            owner: self, userInfo: nil
        ))
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    public override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        
        self.plot.needsDisplay = true
    }
    
    internal func drawChart() {
        var originalPoints: [DoubleValue?] = []
        var shadowPoints: [DoubleValue?] = []
        var transparent: Bool = true
        var gradientFill: Bool = true
        var flipY: Bool = false
        var minMax: Bool = false
        var color: NSColor = .controlAccentColor
        var temperatureComponent: ChartTemperatureAppearance.Component?
        var displaySmoothingThreshold: Double? = nil
        var suffix: String = "%"
        var toolTipFunc: ((DoubleValue) -> String)?
        var isTooltipEnabled: Bool = true
        var xLegend: Bool = false
        var yLegend: Bool = false
        var scale: Scale = .none
        var fixedScale: Double = 1
        var zeroValue: Double = 0.01
        var historyKey: String?
        var historyRange: ChartHistoryRange = .recent
        var historyHeaderHeight: CGFloat = 0
        self.read {
            originalPoints = self.history.snapshot()
            shadowPoints = self.shadowPoints
            transparent = self.transparent
            gradientFill = self.gradientFill
            flipY = self.flipY
            minMax = self.minMax
            color = self.color
            temperatureComponent = self.temperatureComponent
            displaySmoothingThreshold = self.displaySmoothingThreshold
            suffix = self.suffix
            toolTipFunc = self.toolTipFunc
            isTooltipEnabled = self.isTooltipEnabled
            xLegend = self.xLegend
            yLegend = self.yLegend
            scale = self.scale
            fixedScale = self.fixedScale
            zeroValue = self.zeroValue
            historyKey = self.historyKey
            historyRange = self.historyRange
            historyHeaderHeight = self.historyHeaderHeight
        }

        var timeWindow: (start: TimeInterval, end: TimeInterval)?
        if let historyKey, !self.stop {
            let snapshot = ChartHistoryStore.shared.snapshot(key: historyKey, range: historyRange, limit: max(80, Int(self.bounds.width * 3)))
            var observations: [DoubleValue?] = []
            for sample in snapshot.samples {
                if sample.gapBefore { observations.append(nil) }
                var point = DoubleValue(sample.value)
                point.ts = Date(timeIntervalSince1970: sample.time)
                observations.append(point)
            }
            originalPoints = observations
            timeWindow = (snapshot.start, snapshot.end)
        }
        if self.stop { timeWindow = self.shadowTimeWindow }
        
        let points = stop ? shadowPoints : originalPoints
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let plotHeight = max(1, self.bounds.height - historyHeaderHeight)
        if points.isEmpty {
            self.minMaxLabel.isHidden = true
            if historyKey != nil {
                let text = NSAttributedString(string: "Collecting history…", attributes: [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: NSColor.secondaryLabelColor])
                text.draw(at: NSPoint(x: max(4, (self.bounds.width - text.size().width)/2), y: max(3, (plotHeight - text.size().height)/2)))
            }
            if timeWindow == nil { return }
        }
        context.setShouldAntialias(true)
        var maxValue: Double = 0
        var minValue: Double? = nil
        for case let point? in points {
            maxValue = max(maxValue, point.value)
            minValue = min(minValue ?? point.value, point.value)
        }
        
        let lineColor: NSColor = color
        var gradientColor: NSColor = color.withAlphaComponent(0.5)
        if !transparent {
            gradientColor = color.withAlphaComponent(0.8)
        }
        if !gradientFill {
            gradientColor = color
        }
        let gradient = gradientFill ? NSGradient(colors: [
            gradientColor.withAlphaComponent(0.5),
            gradientColor.withAlphaComponent(1.0)
        ]) : nil
        
        let offset: CGFloat = 1 / (NSScreen.main?.backingScaleFactor ?? 1)
        let xLegendHeight: CGFloat = xLegend ? 14 : 0
        let yLegendWidth: CGFloat = yLegend ? 30 : 0
        let height: CGFloat = plotHeight - offset - xLegendHeight
        let chartWidth: CGFloat = self.frame.width - yLegendWidth
        let xRatio: CGFloat = chartWidth / CGFloat(max(1, points.count-1))
        let zero: CGFloat = flipY ? plotHeight : xLegendHeight
        let tempRange: (floor: Double, ceiling: Double)? = temperatureComponent.flatMap { component in
            guard scale == .linear else { return nil }
            let defaultFloor: Double
            switch component {
            case .battery, .ambient: defaultFloor = 0.15
            case .processor, .storage, .other: defaultFloor = 0.20
            }
            let floor = minValue.map { max(0, min(defaultFloor, $0 - 0.02)) } ?? defaultFloor
            let ceiling = max(maxValue, floor + 0.10)
            return (floor, ceiling)
        }
        let mapY: (Double, Bool) -> CGFloat = { value, clamp in
            var y: CGFloat
            if let tempRange {
                let raw = (value - tempRange.floor) / (tempRange.ceiling - tempRange.floor)
                let fraction = clamp ? min(1, max(0, raw)) : raw
                y = CGFloat(fraction) * height
            } else {
                y = scaleValue(scale: scale, value: value, maxValue: maxValue, zeroValue: zeroValue, maxHeight: height, limit: fixedScale)
            }
            if flipY { y = height - y }
            return y + xLegendHeight
        }
        let temperatureGradient = temperatureComponent.flatMap { component in
            ChartTemperatureGradient(component: component, x: yLegendWidth, darkMode: self.isDarkMode) { celsius in
                // Temperature charts store canonical Celsius divided by100;
                // suffix and localized tooltip formatting never change this.
                mapY(celsius / 100, false)
            }
        }
        
        var lines: [[CGPoint]] = []
        var line: [CGPoint] = []
        var list: [(value: DoubleValue, point: CGPoint)] = []
        let needList = xLegend || (isTooltipEnabled && self.cursor != nil)
        
        for (index, sample) in points.enumerated() {
            guard let sample else {
                if !line.isEmpty {
                    lines.append(line)
                    line = []
                }
                continue
            }
            var plottedValue = sample.value
            // A missing neighbor marks a run boundary. Keep those endpoints
            // and the samples on either side of a real step exact.
            if let threshold = displaySmoothingThreshold, index > 0, index + 1 < points.count,
               let previous = points[index - 1]?.value, let next = points[index + 1]?.value,
               abs(sample.value - previous) <= threshold, abs(next - sample.value) <= threshold {
                plottedValue = 0.25 * previous + 0.5 * sample.value + 0.25 * next
            }
            let x: CGFloat
            if let timeWindow {
                x = yLegendWidth + CGFloat(min(1, max(0, (sample.ts.timeIntervalSince1970 - timeWindow.start) / (timeWindow.end - timeWindow.start)))) * chartWidth
            } else {
                x = yLegendWidth + CGFloat(index) * xRatio
            }
            let point = CGPoint(x: x, y: mapY(plottedValue, true))
            line.append(point)
            if needList {
                list.append((value: sample, point: point))
            }
        }
        if !line.isEmpty {
            lines.append(line)
        }
        
        for linePoints in lines {
            if linePoints.count == 1 {
                let point = linePoints[0]
                if timeWindow != nil {
                    // An isolated archived reading is a narrow value column,
                    // not a floating dot suggesting an unfilled second series.
                    let column = NSBezierPath()
                    column.move(to: CGPoint(x: point.x, y: zero))
                    column.line(to: point)
                    if let temperatureGradient {
                        temperatureGradient.draw(in: column, context: context, opacity: 0.42, strokeWidth: max(offset, 0.75))
                    } else {
                        lineColor.withAlphaComponent(0.42).setStroke()
                        column.lineWidth = max(offset, 0.75)
                        column.stroke()
                    }
                } else {
                    let dot = NSBezierPath(ovalIn: CGRect(x: point.x-offset, y: point.y-offset, width: 1, height: 1))
                    lineColor.setStroke(); dot.stroke()
                    gradientColor.setFill(); dot.fill()
                }
                continue
            }

            let curve = NSBezierPath()
            curve.move(to: linePoints[0])
            if timeWindow != nil {
                for segment in ChartHistoryCurve.segments(linePoints) {
                    curve.curve(to: segment.end, controlPoint1: segment.control1, controlPoint2: segment.control2)
                }
            } else {
                for point in linePoints.dropFirst() { curve.line(to: point) }
            }
            let fill = curve.copy() as! NSBezierPath
            fill.line(to: CGPoint(x: linePoints[linePoints.count-1].x, y: zero))
            fill.line(to: CGPoint(x: linePoints[0].x, y: zero))
            fill.close()
            let strokeWidth = timeWindow != nil ? max(offset, 1) : offset
            if let temperatureGradient {
                temperatureGradient.draw(in: fill, context: context, opacity: transparent ? 0.24 : 0.38)
                temperatureGradient.draw(in: curve, context: context, opacity: 1, strokeWidth: strokeWidth)
            } else {
                if let gradient { gradient.draw(in: fill, angle: 90) }
                else { gradientColor.setFill(); fill.fill() }
                // Stroke the exact same curve after filling so the edge stays crisp.
                lineColor.setStroke()
                curve.lineWidth = strokeWidth
                curve.lineJoinStyle = .round
                curve.stroke()
            }
        }

        self.minMaxLabel.isHidden = !minMax || minValue == nil
        if !self.minMaxLabel.isHidden {
            self.minMaxLabel.stringValue = toolTipFunc?(DoubleValue(maxValue)) ?? "\(Int(maxValue.rounded(toPlaces: 2) * 100))\(suffix)"
            self.minMaxLabel.textColor = self.isDarkMode ? .white : .textColor
            self.minMaxLabel.sizeToFit()
            let y = flipY ? xLegendHeight : height + xLegendHeight - self.minMaxLabel.frame.height
            self.minMaxLabel.setFrameOrigin(NSPoint(x: 0, y: y))
        }
        
        if xLegend, timeWindow != nil || list.count >= 2 {
            let legendFont = LineChartView.xLegendFont
            let legendAttributes: [NSAttributedString.Key: Any] = [
                .font: legendFont,
                .foregroundColor: (self.isDarkMode ? NSColor.white : NSColor.textColor).withAlphaComponent(0.5)
            ]
            
            if let timeWindow {
                self.legendDateFormatter.dateFormat = ChartHistoryAxis.dateFormat(range: historyRange, span: timeWindow.end - timeWindow.start)
                let times = [timeWindow.start, timeWindow.start + (timeWindow.end - timeWindow.start)/2, timeWindow.end]
                let widths = times.map { self.legendDateFormatter.string(from: Date(timeIntervalSince1970: $0)).widthOfString(usingFont: legendFont) }
                let inset: CGFloat = 3
                let labels = ChartHistoryAxis.labels(start: timeWindow.start, end: timeWindow.end, plotWidth: Double(chartWidth - 2 * inset), textWidths: widths.map(Double.init))
                for label in labels {
                    let text = self.legendDateFormatter.string(from: Date(timeIntervalSince1970: label.time))
                    NSAttributedString(string: text, attributes: legendAttributes).draw(with: CGRect(x: yLegendWidth + inset + CGFloat(label.x), y: 2, width: CGFloat(label.width), height: 12))
                }
            } else {
                // Sample-count charts retain their existing observation labels.
                self.legendDateFormatter.dateFormat = "HH:mm:ss"
                let sampleWidth = LineChartView.xLegendSampleWidth
                let spacing: CGFloat = 8
                let maxLabels = max(2, Int(self.frame.width / (sampleWidth + spacing)))
                let count = min(maxLabels, 5)
                let step = max(1, (list.count - 1) / (count - 1))
                var indices: [Int] = []
                for i in stride(from: 0, to: list.count - 1, by: step) { indices.append(i) }
                if indices.last != list.count - 1 { indices.append(list.count - 1) }
                var lastMaxX: CGFloat = -.greatestFiniteMagnitude
                for idx in indices {
                    let item = list[idx]
                    let str = self.legendDateFormatter.string(from: item.value.ts)
                    let textWidth = str.widthOfString(usingFont: legendFont)
                    var x = item.point.x - textWidth / 2
                    x = max(0, min(x, self.frame.width - textWidth))
                    guard x >= lastMaxX else { continue }
                    NSAttributedString(string: str, attributes: legendAttributes).draw(with: CGRect(x: x, y: 0, width: textWidth, height: 12))
                    lastMaxX = x + textWidth + spacing
                }
            }
        }
        
        if yLegend {
            let legendFont = NSFont.systemFont(ofSize: 9, weight: .light)
            let legendAttributes: [NSAttributedString.Key: Any] = [
                .font: legendFont,
                .foregroundColor: (self.isDarkMode ? NSColor.white : NSColor.textColor).withAlphaComponent(0.5)
            ]
            
            let textHeight = legendFont.ascender - legendFont.descender
            let steps = [0, 25, 50, 75, 100]
            let spacing = (height - textHeight) / CGFloat(steps.count - 1)
            for (i, step) in steps.enumerated() {
                let textY = xLegendHeight + CGFloat(i) * spacing
                let lineY = xLegendHeight + height * CGFloat(step) / 100
                
                if xLegend {
                    let gridColor = (self.isDarkMode ? NSColor.white : NSColor.black).withAlphaComponent(0.06)
                    gridColor.setStroke()
                    let line = NSBezierPath()
                    line.move(to: CGPoint(x: yLegendWidth, y: lineY))
                    line.line(to: CGPoint(x: self.frame.width, y: lineY))
                    line.lineWidth = 1 / (NSScreen.main?.backingScaleFactor ?? 1)
                    line.stroke()
                }
                
                let label = "\(step)\(suffix)"
                let attrStr = NSAttributedString(string: label, attributes: legendAttributes)
                attrStr.draw(at: CGPoint(x: 0, y: textY))
            }
        }
        
        if isTooltipEnabled, let p = self.cursor, !list.isEmpty {
            let plotRect = CGRect(x: yLegendWidth, y: xLegendHeight, width: chartWidth, height: height)
            guard plotRect.contains(p) else { return }
            
            var over: (value: DoubleValue, point: CGPoint)?
            var overDist: CGFloat = .greatestFiniteMagnitude
            var under: (value: DoubleValue, point: CGPoint)?
            var underDist: CGFloat = .greatestFiniteMagnitude
            for item in list {
                let d = item.point.x - p.x
                if d >= 0, d < overDist { over = item; overDist = d }
                if d <= 0, -d < underDist { under = item; underDist = -d }
            }
            
            let candidate: (value: DoubleValue, point: CGPoint)?
            switch (over, under) {
            case let (o?, u?): candidate = (overDist < underDist) ? o : u
            case let (o?, nil): candidate = overDist <= 12 ? o : nil
            case let (nil, u?): candidate = underDist <= 12 ? u : nil
            case (nil, nil): candidate = nil
            }
            if let nearest = candidate {
                let vLine = NSBezierPath()
                vLine.move(to: CGPoint(x: nearest.point.x, y: xLegendHeight))
                vLine.line(to: CGPoint(x: nearest.point.x, y: height + xLegendHeight))
                
                NSColor.tertiaryLabelColor.setStroke()
                vLine.lineWidth = offset
                vLine.stroke()
                
                let dotSize: CGFloat = 6
                let path = NSBezierPath(ovalIn: CGRect(
                    x: nearest.point.x-(dotSize/2),
                    y: nearest.point.y-(dotSize/2),
                    width: dotSize,
                    height: dotSize
                ))
                NSColor.windowBackgroundColor.setFill()
                path.fill()
                let markerColor = temperatureComponent.flatMap { component -> NSColor? in
                    ChartTemperatureAppearance.evaluate(celsius: nearest.value.value * 100, baseline: nil, component: component)?.displayColor(darkMode: self.isDarkMode)
                } ?? lineColor
                markerColor.setStroke()
                path.lineWidth = 2
                path.stroke()
                
                let date = self.dateFormatter.string(from: nearest.value.ts)
                let roundedValue = Int(nearest.value.value.rounded(toPlaces: 2) * 100)
                let strValue = "\(roundedValue)\(suffix)"
                let value = toolTipFunc != nil ? toolTipFunc!(nearest.value) : strValue
                drawToolTip(plotRect, nearest.point, value: value, subtitle: date)
            }
        }
    }
    
    public override func updateTrackingAreas() {
        self.trackingAreas.forEach({ self.removeTrackingArea($0) })
        if self.tooltipEnabledSnapshot {
            self.addTrackingArea(NSTrackingArea(
                rect: .zero,
                options: [
                    .activeAlways,
                    .mouseEnteredAndExited,
                    .mouseMoved,
                    .inVisibleRect
                ],
                owner: self, userInfo: nil
            ))
        }
        super.updateTrackingAreas()
    }
    
    public override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        // Route the plot to the chart, but keep the range picker clickable.
        if let control = self.historyControl, hit === control || hit.isDescendant(of: control) { return hit }
        return self.tooltipEnabledSnapshot ? self : nil
    }
    
    public func addValue(_ value: DoubleValue) {
        if let key = self.read({ self.historyKey }) {
            ChartHistoryStore.shared.append(key: key, value: value.value, date: value.ts)
        } else {
            self.history.append(value)
        }
        self.historyUpdated()
    }
    
    private func slideTransition(_ dx: CGFloat, duration: CFTimeInterval) {
        guard dx != 0 else { return }
        let animation = CABasicAnimation(keyPath: "transform.translation.x")
        animation.fromValue = dx
        animation.toValue = 0
        animation.duration = duration
        animation.timingFunction = CAMediaTimingFunction(name: .linear)
        self.plot.layer?.add(animation, forKey: "slide")
    }
    
    public func historyUpdated() {
        self.onMain { [weak self] in
            guard let self, self.window?.isVisible ?? false else { return }
            let state = self.read { (n: self.history.capacity, canSlide: !self.xLegend && !self.yLegend && self.historyKey == nil) }
            let dx = state.n > 1 ? self.bounds.width / CGFloat(state.n - 1) : 0
            guard dx >= 1, state.canSlide, !self.stop, self.animationsAllowed else {
                self.plot.layer?.removeAnimation(forKey: "slide")
                self.lastSlideAt = 0
                self.needsDisplay = true
                return
            }
            let now = CACurrentMediaTime()
            let dt = self.lastSlideAt == 0 ? self.animationDuration : now - self.lastSlideAt
            self.lastSlideAt = now
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.slideTransition(dx, duration: min(max(dt, 0.1), 1.0))
            self.plot.display()
            CATransaction.commit()
        }
    }
    
    public func addValue(_ value: Double) {
        self.addValue(DoubleValue(value))
    }

    /// Opt in to actual-time history. Existing charts retain their sample-count
    /// behavior until a module supplies a stable metric identity.
    public func enableHistory(key: String, showsControl: Bool = true) {
        let range = ChartHistoryRange(rawValue: Store.shared.string(key: "ChartHistoryRange_\(key)", defaultValue: ChartHistoryRange.recent.rawValue)) ?? .recent
        let changedKey = self.stateQueue.sync(flags: .barrier) {
            let changed = self.historyKey != key
            if changed { self.shadowPoints.removeAll() }
            self.historyKey = key
            self.historyRange = range
            self.historyHeaderHeight = showsControl ? 24 : 0
            self.xLegend = true
            return changed
        }
        self.onMain { [weak self] in
            guard let self else { return }
            if changedKey {
                self.stop = false
                self.shadowTimeWindow = nil
                self.minMaxLabel.isHidden = true
            }
            self.historyControl?.removeFromSuperview()
            self.historyControl = nil
            guard showsControl else { self.displayIfVisible(); return }
            let control = ChartHistoryRangeControl(range: range)
            control.onSelect = { [weak self] range in
                Store.shared.set(key: "ChartHistoryRange_\(key)", value: range.rawValue)
                self?.setHistoryRange(range)
            }
            self.historyControl = control
            self.addSubview(control)
            self.layoutHistoryControl()
            self.displayIfVisible()
        }
    }

    public func setHistoryRange(_ range: ChartHistoryRange) {
        self.write { self.historyRange = range }
        self.onMain { [weak self] in
            self?.stop = false
            self?.historyControl?.select(range)
            self?.displayIfVisible()
        }
    }

    private func layoutHistoryControl() {
        let width = ChartHistoryRangeControl.preferredWidth
        self.historyControl?.frame = NSRect(x: max(4, (self.bounds.width - width)/2), y: max(0, self.bounds.height - 22), width: width, height: 19)
    }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        self.layoutHistoryControl()
    }
    
    public func reinit(_ num: Int = 60) {
        self.history.resize(num)
        self.onMain { [weak self] in
            self?.plot.layer?.removeAnimation(forKey: "slide")
            self?.displayIfVisible()
        }
    }
    
    public func setScale(_ newScale: Scale, fixedScale: Double = 1) {
        guard self.read({ self.scale != newScale || self.fixedScale != fixedScale }) else { return }
        self.write {
            self.scale = newScale
            self.fixedScale = fixedScale
        }
        self.displayIfVisible()
    }
    
    public func setPoints(_ newPoints: [DoubleValue]) {
        self.history.setPoints(newPoints)
        self.onMain { [weak self] in
            self?.plot.layer?.removeAnimation(forKey: "slide")
            self?.displayIfVisible()
        }
    }
    
    /// Temperature history values must be canonical Celsius divided by100.
    /// The gradient uses fixed component display ranges, never window extrema
    /// or the selected Celsius/Fahrenheit presentation unit as a heat baseline.
    public func setTemperatureComponent(_ component: ChartTemperatureAppearance.Component?) {
        self.write { self.temperatureComponent = component }
        self.displayIfVisible()
    }

    /// Smooth small changes in plotted values only, using the chart's stored units.
    public func setDisplaySmoothingThreshold(_ threshold: Double?) {
        self.write { self.displaySmoothingThreshold = threshold }
        self.displayIfVisible()
    }

    public func setColor(_ newColor: NSColor) {
        guard self.read({ self.color }) != newColor else { return }
        self.write { self.color = newColor }
        self.displayIfVisible()
    }
    
    public func setGradientFill(_ newValue: Bool) {
        guard self.read({ self.gradientFill }) != newValue else { return }
        self.write { self.gradientFill = newValue }
        self.displayIfVisible()
    }
    
    public func setSuffix(_ newSuffix: String) {
        guard self.read({ self.suffix }) != newSuffix else { return }
        self.write { self.suffix = newSuffix }
        self.displayIfVisible()
    }
    
    public func setTransparent(_ newValue: Bool) {
        guard self.read({ self.transparent }) != newValue else { return }
        self.write { self.transparent = newValue }
        self.displayIfVisible()
    }
    
    public func setFlipY(_ newValue: Bool) {
        guard self.read({ self.flipY }) != newValue else { return }
        self.write { self.flipY = newValue }
        self.displayIfVisible()
    }
    
    public func setMinMax(_ newValue: Bool) {
        guard self.read({ self.minMax }) != newValue else { return }
        self.write { self.minMax = newValue }
        self.displayIfVisible()
    }
    
    public func setToolTipFunc(_ newValue: ((DoubleValue) -> String)?) {
        self.write { self.toolTipFunc = newValue }
    }
    
    public func setTooltipEnabled(_ newValue: Bool) {
        self.write { self.isTooltipEnabled = newValue }
        self.updateTrackingAreas()
    }
    
    public func setLegend(x: Bool, y: Bool) {
        self.write {
            self.xLegend = x
            self.yLegend = y
        }
        self.onMain { [weak self] in
            self?.plot.layer?.removeAnimation(forKey: "slide")
            self?.lastSlideAt = 0
            self?.displayIfVisible()
        }
    }
    
    public override func mouseEntered(with event: NSEvent) {
        guard self.tooltipEnabledSnapshot else { return }
        self.cursor = self.convert(event.locationInWindow, from: nil)
        self.needsDisplay = true
    }
    
    public override func mouseMoved(with event: NSEvent) {
        guard self.tooltipEnabledSnapshot else { return }
        self.cursor = self.convert(event.locationInWindow, from: nil)
        self.needsDisplay = true
    }
    
    public override func mouseDragged(with event: NSEvent) {
        guard self.tooltipEnabledSnapshot else { return }
        self.cursor = self.convert(event.locationInWindow, from: nil)
        self.needsDisplay = true
    }
    
    public override func mouseExited(with event: NSEvent) {
        guard self.tooltipEnabledSnapshot else { return }
        self.cursor = nil
        self.needsDisplay = true
    }
    
    public override func mouseDown(with: NSEvent) {
        guard self.tooltipEnabledSnapshot else { return }
        let history = self.read { (key: self.historyKey, range: self.historyRange) }
        if let key = history.key {
            let snapshot = ChartHistoryStore.shared.snapshot(key: key, range: history.range, limit: max(80, Int(self.bounds.width * 3)))
            var frozen: [DoubleValue?] = []
            for sample in snapshot.samples {
                if sample.gapBefore { frozen.append(nil) }
                var value = DoubleValue(sample.value)
                value.ts = Date(timeIntervalSince1970: sample.time)
                frozen.append(value)
            }
            self.stateQueue.sync(flags: .barrier) { self.shadowPoints = frozen }
            self.shadowTimeWindow = (snapshot.start, snapshot.end)
        } else {
            self.stateQueue.sync(flags: .barrier) { self.shadowPoints = self.history.snapshot() }
            self.shadowTimeWindow = nil
        }
        self.stop = true
    }
    
    public override func mouseUp(with: NSEvent) {
        guard self.tooltipEnabledSnapshot else { return }
        self.stop = false
    }
}

public final class NetworkChartData {
    fileprivate let input: LineChartData
    fileprivate let output: LineChartData
    
    public init(capacity: Int) {
        self.input = LineChartData(capacity: capacity)
        self.output = LineChartData(capacity: capacity)
    }
    
    public func append(upload: Double, download: Double, at date: Date = Date()) {
        self.input.append(DoubleValue(download, at: date))
        self.output.append(DoubleValue(upload, at: date))
    }
    
    public func clear() {
        self.input.clear()
        self.output.clear()
    }
    
    public func resize(_ capacity: Int) {
        self.input.resize(capacity)
        self.output.resize(capacity)
    }
}

public class NetworkChartView: ChartView {
    private var base: DataSizeBase = .byte
    private var speedUnit: String = NetworkSpeedUnitAuto
    
    private var reversedOrder: Bool
    
    private var inChart: LineChartView
    private var outChart: LineChartView
    private var historyControl: ChartHistoryRangeControl?
    
    public init(
        frame: NSRect = .zero,
        num: Int,
        minMax: Bool = true,
        reversedOrder: Bool = false,
        outColor: NSColor = .systemRed,
        inColor: NSColor = .systemBlue,
        scale: Scale = .none,
        fixedScale: Double = 1,
        animation: Bool = true,
        history: NetworkChartData? = nil
    ) {
        self.reversedOrder = reversedOrder
        
        let safeHeight = max(frame.height, 2)
        let topFrame = NSRect(x: frame.origin.x, y: safeHeight/2, width: frame.width, height: safeHeight/2)
        let bottomFrame = NSRect(x: frame.origin.x, y: 0, width: frame.width, height: safeHeight/2)
        let inFrame = self.reversedOrder ? topFrame : bottomFrame
        let outFrame = self.reversedOrder ? bottomFrame : topFrame
        self.inChart = LineChartView(frame: inFrame, num: num, color: inColor, scale: scale, fixedScale: fixedScale, zeroValue: 256.0, animation: animation, history: history?.input)
        self.outChart = LineChartView(frame: outFrame, num: num, color: outColor, scale: scale, fixedScale: fixedScale, zeroValue: 256.0, animation: animation, history: history?.output)
        
        super.init(frame: frame, queueLabel: "eu.exelban.Stats.Charts.Network")
        
        self.inChart.setMinMax(minMax)
        self.outChart.setMinMax(minMax)
        
        self.inChart.setFlipY(!self.reversedOrder)
        self.outChart.setFlipY(self.reversedOrder)
        
        let tooltip: (DoubleValue) -> String = { [weak self] v in
            let base: DataSizeBase = self?.read { self?.base ?? .byte } ?? .byte
            let speedUnit: String = self?.read { self?.speedUnit ?? NetworkSpeedUnitAuto } ?? NetworkSpeedUnitAuto
            return Units(bytes: Int64(v.value)).getReadableSpeed(base: base, unit: speedUnit)
        }
        self.inChart.setToolTipFunc(tooltip)
        self.outChart.setToolTipFunc(tooltip)
        
        self.addSubview(self.inChart)
        self.addSubview(self.outChart)
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    public func setBase(_ newBase: DataSizeBase) {
        self.write { self.base = newBase }
    }
    
    public func setSpeedUnit(_ newUnit: String) {
        self.write { self.speedUnit = newUnit }
    }
    
    public func addValue(upload: Double, download: Double, at date: Date = Date()) {
        self.inChart.addValue(DoubleValue(download, at: date))
        self.outChart.addValue(DoubleValue(upload, at: date))
    }
    
    public func historyUpdated() {
        self.inChart.historyUpdated()
        self.outChart.historyUpdated()
    }

    public func enableHistory(key: String) {
        self.inChart.enableHistory(key: "\(key).in", showsControl: false)
        self.outChart.enableHistory(key: "\(key).out", showsControl: false)
        let range = ChartHistoryRange(rawValue: Store.shared.string(key: "ChartHistoryRange_\(key)", defaultValue: ChartHistoryRange.recent.rawValue)) ?? .recent
        self.inChart.setHistoryRange(range); self.outChart.setHistoryRange(range)
        let control = ChartHistoryRangeControl(range: range)
        control.onSelect = { [weak self] range in
            Store.shared.set(key: "ChartHistoryRange_\(key)", value: range.rawValue)
            self?.setHistoryRange(range)
        }
        self.historyControl?.removeFromSuperview()
        self.historyControl = control
        self.addSubview(control)
        self.setFrameSize(self.frame.size)
    }

    public func setHistoryRange(_ range: ChartHistoryRange) {
        self.inChart.setHistoryRange(range); self.outChart.setHistoryRange(range)
        self.historyControl?.select(range)
    }
    
    public func reinit(_ num: Int = 60) {
        self.inChart.reinit(num)
        self.outChart.reinit(num)
    }
    
    public func setScale(_ newScale: Scale, _ fixedScale: Double = 1) {
        self.inChart.setScale(newScale, fixedScale: fixedScale)
        self.outChart.setScale(newScale, fixedScale: fixedScale)
    }
    
    public override func setAnimation(_ enabled: Bool) {
        self.inChart.setAnimation(enabled)
        self.outChart.setAnimation(enabled)
    }
    
    public func setReverseOrder(_ newValue: Bool) {
        guard self.reversedOrder != newValue else { return }
        self.reversedOrder = newValue
        
        self.inChart.setFlipY(!self.reversedOrder)
        self.outChart.setFlipY(self.reversedOrder)
        
        let safeHeight = max(frame.height - (self.historyControl == nil ? 0 : 24), 2)
        let topFrame = CGPoint(x: 0, y: safeHeight/2)
        let bottomFrame = CGPoint(x: 0, y: 0)
        self.inChart.setFrameOrigin(self.reversedOrder ? topFrame : bottomFrame)
        self.outChart.setFrameOrigin(self.reversedOrder ? bottomFrame : topFrame)
        
        self.inChart.display()
        self.outChart.display()
    }
    
    public func setColors(in inColor: NSColor? = nil, out outColor: NSColor? = nil) {
        if let inColor {
            self.inChart.setColor(inColor)
        }
        if let outColor {
            self.outChart.setColor(outColor)
        }
    }
    
    public func setTooltipState(_ newState: Bool) {
        self.inChart.setTooltipEnabled(newState)
        self.outChart.setTooltipEnabled(newState)
    }
    
    public func setLegend(x: Bool, y: Bool) {
        self.inChart.setLegend(x: x, y: y)
    }
    
    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        
        let safeHeight = max(newSize.height - (self.historyControl == nil ? 0 : 24), 2)
        let halfHeight = safeHeight/2
        let topFrame = NSRect(x: 0, y: halfHeight, width: newSize.width, height: halfHeight)
        let bottomFrame = NSRect(x: 0, y: 0, width: newSize.width, height: halfHeight)
        
        self.inChart.frame = self.reversedOrder ? topFrame : bottomFrame
        self.outChart.frame = self.reversedOrder ? bottomFrame : topFrame
        let width = ChartHistoryRangeControl.preferredWidth
        self.historyControl?.frame = NSRect(x: max(4, (newSize.width - width)/2), y: max(0, newSize.height - 22), width: width, height: 19)
    }
}

public class PieChartView: ChartView {
    private var filled: Bool
    private var drawValue: Bool
    private var lineCap: CGLineCap
    private let lineWidth: CGFloat
    private var segments: [ColorValue]
    
    private var nonActiveSegmentColor: NSColor = NSColor.lightGray
    private var value: Double? = nil
    private var maxValue: Double = 1
    private var text: String? = nil
    private var color: NSColor = NSColor.systemBlue
    
    public init(
        frame: NSRect = .zero,
        segments: [ColorValue] = [],
        filled: Bool = false,
        drawValue: Bool = false,
        animation: Bool = true,
        lineCap: CGLineCap = .round,
        lineWidth: CGFloat = 7
    ) {
        self.filled = filled
        self.drawValue = drawValue
        self.segments = segments
        self.lineCap = lineCap
        self.lineWidth = lineWidth
        
        super.init(frame: frame, queueLabel: "eu.exelban.Stats.Charts.Pie")
        self.animationEnabled = animation
        
        self.setAccessibilityElement(true)
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    public override func draw(_ rect: CGRect) {
        var filled: Bool = false
        var drawValue: Bool = false
        var nonActiveSegmentColor: NSColor = NSColor.lightGray
        var value: Double? = nil
        var text: String? = nil
        var segments: [ColorValue] = []
        var color: NSColor = NSColor.systemBlue
        var lineCap: CGLineCap = .butt
        self.read {
            filled = self.filled
            drawValue = self.drawValue
            nonActiveSegmentColor = self.nonActiveSegmentColor
            value = self.value
            text = self.text
            segments = self.segments
            color = self.color
            lineCap = self.lineCap
        }
        
        let maxWidth = min(self.frame.width, self.frame.height) / 2
        let arcWidth = filled ? maxWidth : min(max(self.lineWidth, 0), maxWidth)
        let fullCircle: CGFloat = 2 * CGFloat.pi
        if segments.isEmpty {
            segments = [ColorValue(value ?? 0, color: color)]
        }
        
        let totalAmount = segments.reduce(0) { $0 + $1.value }
        if totalAmount < 1 {
            segments.append(ColorValue(Double(1-totalAmount), color: nonActiveSegmentColor.withAlphaComponent(0.5)))
        }
        
        let centerPoint = CGPoint(x: self.frame.width/2, y: self.frame.height/2)
        let radius = (min(self.frame.width, self.frame.height) - arcWidth) / 2
        
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.setShouldAntialias(true)
        
        context.setLineWidth(arcWidth)
        context.setLineCap(lineCap)
        
        let startAngle: CGFloat = CGFloat.pi/2
        var previousAngle = startAngle
        
        for segment in segments.reversed() {
            let currentAngle: CGFloat = previousAngle + (CGFloat(segment.value) * fullCircle)
            
            if let color = segment.color {
                context.setStrokeColor(color.cgColor)
            }
            context.addArc(center: centerPoint, radius: radius, startAngle: previousAngle, endAngle: currentAngle, clockwise: false)
            context.strokePath()
            
            previousAngle = currentAngle
        }
        
        if let text = text {
            let style = NSMutableParagraphStyle()
            style.alignment = .center
            let stringAttributes = [
                NSAttributedString.Key.font: NSFont.systemFont(ofSize: 10, weight: .regular),
                NSAttributedString.Key.foregroundColor: self.isDarkMode ? NSColor.white : NSColor.textColor,
                NSAttributedString.Key.paragraphStyle: style
            ]
            
            let width: CGFloat = text.widthOfString(usingFont: NSFont.systemFont(ofSize: 10))
            let rect = CGRect(x: ((self.frame.width-width)/2)-0.5, y: (self.frame.height-6)/2, width: width, height: 13)
            let str = NSAttributedString.init(string: text, attributes: stringAttributes)
            str.draw(with: rect)
        } else if let value = value, drawValue {
            let diameter = min(self.bounds.width, self.bounds.height)
            let fontSize = diameter > 60 ? min(18, 15 + (diameter - 60) / 12) : 15 * pow(diameter / 60, 1.7)
            let font = NSFont.systemFont(ofSize: fontSize, weight: diameter >= 80 ? .medium : .regular)
            let stringAttributes = [
                NSAttributedString.Key.font: font,
                NSAttributedString.Key.foregroundColor: self.isDarkMode ? NSColor.white : NSColor.textColor,
                NSAttributedString.Key.paragraphStyle: NSMutableParagraphStyle()
            ]
            
            let percentage = "\(Int(value.rounded(toPlaces: 2) * 100))%"
            let str = NSAttributedString.init(string: percentage, attributes: stringAttributes)
            let size = str.size()
            str.draw(at: CGPoint(x: centerPoint.x - size.width/2, y: centerPoint.y - size.height/2))
        }
    }
    
    public func setValue(_ value: Double) {
        let sanitized = value.isFinite ? value : 0
        self.write {
            if sanitized > 1 {
                if sanitized > self.maxValue {
                    self.maxValue = sanitized
                }
                self.value = sanitized / self.maxValue
            } else {
                self.value = sanitized
            }
        }
        self.fadeOrDisplay()
    }
    
    public func setText(_ value: String) {
        self.write { self.text = value }
        self.displayIfVisible()
    }
    
    public func setSegments(_ segments: [ColorValue]) {
        self.write { self.segments = segments }
        self.fadeOrDisplay()
    }
    
    public func setNonActiveSegmentColor(_ newColor: NSColor) {
        self.write {
            guard self.nonActiveSegmentColor != newColor else { return }
            self.nonActiveSegmentColor = newColor
        }
        self.displayIfVisible()
    }
}

public class TachometerGraphView: ChartView {
    private var filled: Bool
    private var segments: [ColorValue]
    
    public init(frame: NSRect = .zero, segments: [ColorValue], filled: Bool = true, animation: Bool = true) {
        self.filled = filled
        self.segments = segments
        
        super.init(frame: frame, queueLabel: "eu.exelban.Stats.Charts.Tachometer")
        self.animationEnabled = animation
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    public override func draw(_ rect: CGRect) {
        var filled: Bool = false
        var segments: [ColorValue] = []
        self.read {
            filled = self.filled
            segments = self.segments
        }
        
        let arcWidth: CGFloat = filled ? min(self.frame.width, self.frame.height) / 2 : 7
        let totalAmount = segments.reduce(0) { $0 + $1.value }
        if totalAmount < 1 {
            segments.append(ColorValue(Double(1-totalAmount), color: NSColor.lightGray.withAlphaComponent(0.5)))
        }
        
        let centerPoint = CGPoint(x: self.frame.width/2, y: self.frame.height/2)
        let radius = (min(self.frame.width, self.frame.height) - arcWidth) / 2
        
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.setShouldAntialias(true)
        context.setLineWidth(arcWidth)
        context.setLineCap(.butt)
        
        context.translateBy(x: self.frame.width, y: -4)
        context.scaleBy(x: -1, y: 1)
        
        let startAngle: CGFloat = 0
        let endCircle: CGFloat = CGFloat.pi
        var previousAngle = startAngle
        
        for segment in segments {
            let currentAngle: CGFloat = previousAngle + (CGFloat(segment.value) * endCircle)
            
            if let color = segment.color {
                context.setStrokeColor(color.cgColor)
            }
            context.addArc(center: centerPoint, radius: radius, startAngle: previousAngle, endAngle: currentAngle, clockwise: false)
            context.strokePath()
            
            previousAngle = currentAngle
        }
    }
    
    internal func setSegments(_ segments: [ColorValue]) {
        self.write { self.segments = segments }
        self.fadeOrDisplay()
    }
}

public class GaugeChartView: ChartView {
    private var segments: [ColorValue]
    private var activeSegment: Int? = nil
    private var title: String? = nil
    
    public init(frame: NSRect = .zero, segments: [ColorValue], title: String? = nil, animation: Bool = true) {
        self.segments = segments
        self.title = title
        
        super.init(frame: frame, queueLabel: "eu.exelban.Stats.Charts.Gauge")
        self.animationEnabled = animation
        
        self.setAccessibilityElement(true)
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    public override func draw(_ rect: CGRect) {
        var segments: [ColorValue] = []
        var activeSegment: Int? = nil
        var title: String? = nil
        self.read {
            segments = self.segments
            activeSegment = self.activeSegment
            title = self.title
        }
        guard let context = NSGraphicsContext.current?.cgContext, !segments.isEmpty else { return }
        context.setShouldAntialias(true)
        
        let labelHeight: CGFloat = title != nil ? 13 : 0
        let arcWidth: CGFloat = 6
        let bottomPadding: CGFloat = labelHeight + 1
        let centerPoint = CGPoint(x: self.frame.width/2, y: bottomPadding)
        let availableHeight = self.frame.height - bottomPadding
        let radius = min(self.frame.width/2, availableHeight) - arcWidth/2 - 1
        
        let total = segments.reduce(0) { $0 + $1.value }
        let count = segments.count
        let gap: CGFloat = count > 1 ? 0.025 * CGFloat.pi : 0
        let drawSpan = CGFloat.pi - gap * CGFloat(count - 1)
        
        var ranges: [(start: CGFloat, end: CGFloat)] = []
        var previousAngle = CGFloat.pi
        for segment in segments {
            let frac: CGFloat = total > 0 ? CGFloat(segment.value)/CGFloat(total) : 0
            let currentAngle = previousAngle - frac * drawSpan
            ranges.append((previousAngle, currentAngle))
            previousAngle = currentAngle - gap
        }
        
        context.setLineWidth(arcWidth)
        context.setLineCap(.round)
        
        for i in 0..<segments.count {
            if let color = segments[i].color {
                context.setStrokeColor(color.cgColor)
            }
            context.addArc(center: centerPoint, radius: radius, startAngle: ranges[i].start, endAngle: ranges[i].end, clockwise: true)
            context.strokePath()
        }
        
        if let activeSegment, activeSegment >= 0, activeSegment < ranges.count {
            let range = ranges[activeSegment]
            let needleAngle = (range.start + range.end) / 2
            let needleEndSize: CGFloat = 2
            let needleLength = radius - arcWidth/2 - 1
            
            let tip = CGPoint(
                x: centerPoint.x + needleLength * cos(needleAngle),
                y: centerPoint.y + needleLength * sin(needleAngle)
            )
            let perpAngle = needleAngle + CGFloat.pi/2
            let base1 = CGPoint(
                x: centerPoint.x + needleEndSize * cos(perpAngle),
                y: centerPoint.y + needleEndSize * sin(perpAngle)
            )
            let base2 = CGPoint(
                x: centerPoint.x - needleEndSize * cos(perpAngle),
                y: centerPoint.y - needleEndSize * sin(perpAngle)
            )
            
            let needlePath = NSBezierPath()
            needlePath.move(to: tip)
            needlePath.line(to: base1)
            needlePath.line(to: base2)
            needlePath.close()
            
            let needleCirclePath = NSBezierPath(
                roundedRect: NSRect(
                    x: centerPoint.x - needleEndSize,
                    y: centerPoint.y - needleEndSize,
                    width: needleEndSize * 2,
                    height: needleEndSize * 2
                ),
                xRadius: needleEndSize * 2,
                yRadius: needleEndSize * 2
            )
            needleCirclePath.close()
            
            NSColor.systemBlue.setFill()
            needlePath.fill()
            needleCirclePath.fill()
        }
        
        if let title {
            let style = NSMutableParagraphStyle()
            style.alignment = .center
            let stringAttributes = [
                NSAttributedString.Key.font: NSFont.systemFont(ofSize: 10, weight: .medium),
                NSAttributedString.Key.foregroundColor: self.isDarkMode ? NSColor.white : NSColor.textColor,
                NSAttributedString.Key.paragraphStyle: style
            ]
            let str = NSAttributedString(string: title, attributes: stringAttributes)
            let size = str.size()
            str.draw(with: CGRect(x: 0, y: 0, width: self.frame.width, height: size.height))
        }
    }
    
    public func setActiveSegment(_ index: Int) {
        self.write { self.activeSegment = index }
        self.fadeOrDisplay()
    }
    
    public func setTitle(_ value: String) {
        self.write {
            guard self.title != value else { return }
            self.title = value
        }
        self.displayIfVisible()
    }
    
    public func setSegments(_ segments: [ColorValue]) {
        self.write { self.segments = segments }
        self.fadeOrDisplay()
    }
}

public class ColumnChartView: ChartView {
    private var values: [ColorValue] = []
    private var cursor: CGPoint? = nil
    
    public init(frame: NSRect = NSRect.zero, num: Int, animation: Bool = true) {
        super.init(frame: frame, queueLabel: "eu.exelban.Stats.Charts.Column")
        self.animationEnabled = animation
        self.values = Array(repeating: ColorValue(0, color: .controlAccentColor), count: num)
        
        self.addTrackingArea(NSTrackingArea(
            rect: CGRect(x: 0, y: 0, width: self.frame.width, height: self.frame.height),
            options: [
                .activeAlways,
                .mouseEnteredAndExited,
                .mouseMoved,
                .inVisibleRect
            ],
            owner: self, userInfo: nil
        ))
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    public override func draw(_ dirtyRect: NSRect) {
        var values: [ColorValue] = []
        self.read {
            values = self.values
        }
        
        guard !values.isEmpty else { return }
        
        let spacing: CGFloat = 2
        let count: CGFloat = CGFloat(values.count)
        guard count > 0, self.frame.width > 0, self.frame.height > 0 else { return }
        
        let partitionSize: CGSize = CGSize(width: (self.frame.width - (count*spacing)) / count, height: self.frame.height)
        let radius: CGFloat = min(3, partitionSize.width/2)
        
        var list: [(value: Double, path: NSBezierPath)] = []
        var x: CGFloat = 0
        for i in 0..<values.count {
            let track = NSBezierPath(
                roundedRect: NSRect(x: x, y: 0, width: partitionSize.width, height: partitionSize.height),
                xRadius: radius, yRadius: radius
            )
            NSColor.underPageBackgroundColor.withAlphaComponent(0.75).setFill()
            track.fill()
            track.close()
            
            let value = values[i]
            let color = value.color ?? .controlAccentColor
            let h = min(max(0, CGFloat(value.value) * partitionSize.height), partitionSize.height)
            
            if h > 0 {
                let fill = NSBezierPath(
                    roundedRect: NSRect(x: x, y: 0, width: partitionSize.width, height: h),
                    xRadius: radius, yRadius: radius
                )
                if let gradient = NSGradient(colors: [
                    color.withAlphaComponent(0.5),
                    color.withAlphaComponent(1.0)
                ]) {
                    gradient.draw(in: fill, angle: 90)
                } else {
                    color.setFill()
                    fill.fill()
                }
                fill.close()
            }
            
            x += partitionSize.width + spacing
            list.append((value: value.value, path: track))
        }
        
        if let p = self.cursor {
            let matchingBlock = list.first(where: { $0.path.contains(p) })
            if let block = matchingBlock {
                let value = "\(Int(block.value.rounded(toPlaces: 2) * 100))%"
                drawToolTip(self.bounds, p, value: value)
            }
        }
    }
    
    public func setValues(_ values: [ColorValue]) {
        self.write { self.values = sanitized(values) }
        self.fadeOrDisplay()
    }
    
    public override func mouseEntered(with event: NSEvent) {
        self.cursor = self.convert(event.locationInWindow, from: nil)
        self.needsDisplay = true
    }
    public override func mouseMoved(with event: NSEvent) {
        self.cursor = self.convert(event.locationInWindow, from: nil)
        self.needsDisplay = true
    }
    public override func mouseDragged(with event: NSEvent) {
        self.cursor = self.convert(event.locationInWindow, from: nil)
        self.needsDisplay = true
    }
    public override func mouseExited(with event: NSEvent) {
        self.cursor = nil
        self.needsDisplay = true
    }
    
    public override func updateTrackingAreas() {
        self.trackingAreas.forEach({ self.removeTrackingArea($0) })
        self.addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [
                .activeAlways,
                .mouseEnteredAndExited,
                .mouseMoved,
                .inVisibleRect
            ],
            owner: self, userInfo: nil
        ))
        super.updateTrackingAreas()
    }
}

public final class BatteryChartData {
    private let lock = NSLock()
    fileprivate struct Sample {
        let ts: Date
        let value: Double
        let charging: Bool
        let connected: Bool
    }
    
    fileprivate let duration: TimeInterval = 10*60
    private let sampleLifetime: TimeInterval = 10
    private var points: [Sample] = []
    
    public init() {}
    
    public func append(_ value: Double, charging: Bool, connected: Bool, at date: Date = Date()) {
        guard value.isFinite, date.timeIntervalSince1970.isFinite else { return }
        let sample = Sample(ts: date, value: min(max(value, 0), 1), charging: connected && charging, connected: connected)
        self.lock.lock()
        defer { self.lock.unlock() }
        let cutoff = date.addingTimeInterval(-self.duration-self.sampleLifetime)
        self.points.removeAll{ $0.ts < cutoff || $0.ts.timeIntervalSinceReferenceDate >= date.timeIntervalSinceReferenceDate }
        self.points.append(sample)
    }
    
    fileprivate func history(at date: Date) -> [(sample: Sample, end: Date)] {
        self.lock.lock()
        defer { self.lock.unlock() }
        let points = self.points.filter{ $0.ts.timeIntervalSinceReferenceDate <= date.timeIntervalSinceReferenceDate }
        let cutoff = date.addingTimeInterval(-self.duration)
        return points.enumerated().compactMap { (index, sample) in
            let next = index+1 < points.count ? points[index+1].ts : date
            let end = min(next, sample.ts.addingTimeInterval(self.sampleLifetime))
            guard end.timeIntervalSinceReferenceDate >= cutoff.timeIntervalSinceReferenceDate else { return nil }
            return (sample, end)
        }
    }
    
}

public class BatteryChartView: ChartView {
    private let history: BatteryChartData
    private var cursor: CGPoint? = nil
    private let dateFormatter = DateFormatter()
    
    public init(frame: NSRect = .zero, history: BatteryChartData = BatteryChartData()) {
        self.history = history
        super.init(frame: frame, queueLabel: "eu.exelban.Stats.Charts.Battery")
        self.dateFormatter.dateFormat = "HH:mm:ss"
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    public func historyUpdated() {
        self.displayIfVisible()
    }
    
    public func addValue(_ value: Double, charging: Bool, connected: Bool, at date: Date = Date()) {
        self.history.append(value, charging: charging, connected: connected, at: date)
        self.displayIfVisible()
    }
    
    public override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        
        let plot = NSRect(x: 6, y: 6, width: self.bounds.width-12, height: self.bounds.height-12)
        guard plot.width > 0, plot.height > 0 else { return }
        let now = Date()
        let start = now.addingTimeInterval(-self.history.duration)
        let history = self.history.history(at: now)
        
        func x(_ date: Date) -> CGFloat {
            plot.minX + CGFloat(max(0, min(date.timeIntervalSince(start)/self.history.duration, 1))) * plot.width
        }
        
        var periods: [(start: Date, end: Date)] = []
        for (sample, end) in history where sample.charging && end > sample.ts {
            if let last = periods.last, last.end == sample.ts {
                periods[periods.count-1].end = end
            } else {
                periods.append((sample.ts, end))
            }
        }
        for period in periods {
            let width = x(period.end)-x(period.start)
            NSColor.systemGreen.withAlphaComponent(0.15).setFill()
            NSBezierPath(rect: NSRect(x: x(period.start), y: plot.minY, width: width, height: plot.height)).fill()
        }
        
        let count = 60
        let step = plot.width / CGFloat(count)
        NSColor.systemGray.withAlphaComponent(0.1).setFill()
        for index in 0..<count {
            let rect = NSRect(x: plot.minX + CGFloat(index)*step + 0.5, y: plot.minY, width: max(0.5, step-1), height: plot.height)
            NSBezierPath(roundedRect: rect, xRadius: rect.width/2, yRadius: rect.width/2).fill()
        }
        
        var columns: [BatteryChartData.Sample?] = Array(repeating: nil, count: count)
        for (sample, _) in history where sample.ts.timeIntervalSinceReferenceDate >= start.timeIntervalSinceReferenceDate {
            let index = min(count-1, Int(sample.ts.timeIntervalSince(start)/self.history.duration * Double(count)))
            columns[index] = sample
        }
        NSColor.systemGreen.setFill()
        for (index, sample) in columns.enumerated() {
            guard let sample, sample.value > 0 else { continue }
            let rect = NSRect(x: plot.minX + CGFloat(index)*step + 0.5, y: plot.minY, width: max(0.5, step-1), height: plot.height*sample.value)
            NSBezierPath(roundedRect: rect, xRadius: rect.width/2, yRadius: min(rect.width/2, rect.height/2)).fill()
        }
        
        if let cursor = self.cursor, cursor.x >= plot.minX, cursor.x < plot.maxX {
            let index = Int((cursor.x-plot.minX)/step)
            if let sample = columns[index] {
                let status = sample.charging ? "Charging" : (sample.connected ? "Plugged in" : "On battery")
                drawToolTip(self.bounds, cursor, value: "\(Int((sample.value*100).rounded()))% · \(localizedString(status))", subtitle: self.dateFormatter.string(from: sample.ts))
            }
        }
    }
    
    public override func mouseEntered(with event: NSEvent) {
        self.cursor = self.convert(event.locationInWindow, from: nil)
        self.needsDisplay = true
    }
    public override func mouseMoved(with event: NSEvent) {
        self.cursor = self.convert(event.locationInWindow, from: nil)
        self.needsDisplay = true
    }
    public override func mouseExited(with event: NSEvent) {
        self.cursor = nil
        self.needsDisplay = true
    }
    
    public override func updateTrackingAreas() {
        self.trackingAreas.forEach({ self.removeTrackingArea($0) })
        self.addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.activeAlways, .mouseEnteredAndExited, .mouseMoved, .inVisibleRect],
            owner: self, userInfo: nil
        ))
        super.updateTrackingAreas()
    }
}

public final class GridChartData {
    private let lock = NSLock()
    private var values: [DoubleValue?]
    
    public init(capacity: Int) {
        self.values = Array(repeating: nil, count: max(capacity, 1))
    }
    
    public func snapshot() -> [DoubleValue?] {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.values
    }
    
    public func append(_ value: Bool, at date: Date = Date()) {
        self.lock.lock()
        defer { self.lock.unlock() }
        self.values.removeFirst()
        self.values.append(DoubleValue(value ? 1 : 0, at: date))
    }
}

public class GridChartView: ChartView {
    private let okColor: NSColor = .systemGreen
    private let notOkColor: NSColor = .systemRed
    private let inactiveColor: NSColor = .underPageBackgroundColor.withAlphaComponent(0.4)
    
    private let history: GridChartData
    private let grid: (rows: Int, columns: Int)
    
    private let dateFormatter = DateFormatter()
    private var cursor: NSPoint? = nil
    
    public init(frame: NSRect = .zero, grid: (rows: Int, columns: Int), history: GridChartData? = nil) {
        self.history = history ?? GridChartData(capacity: grid.rows * grid.columns)
        self.grid = grid
        super.init(frame: frame, queueLabel: "eu.exelban.Stats.Charts.Grid")
        
        self.dateFormatter.dateFormat = "HH:mm:ss"
        
        self.addTrackingArea(NSTrackingArea(
            rect: CGRect(x: 0, y: 0, width: self.frame.width, height: self.frame.height),
            options: [.activeAlways, .mouseEnteredAndExited, .mouseMoved, .inVisibleRect],
            owner: self, userInfo: nil
        ))
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    public override func draw(_ dirtyRect: NSRect) {
        var grid: (rows: Int, columns: Int) = (0, 0)
        var values: [DoubleValue?] = []
        self.read {
            grid = self.grid
            values = self.history.snapshot()
        }
        
        let spacing: CGFloat = 2
        let size: CGSize = CGSize(
            width: (self.frame.width - ((CGFloat(grid.rows)-1) * spacing)) / CGFloat(grid.rows),
            height: (self.frame.height - ((CGFloat(grid.columns)-1) * spacing)) / CGFloat(grid.columns)
        )
        var origin: CGPoint = CGPoint(x: 0, y: (size.height + spacing) * CGFloat(grid.columns - 1))
        
        let cursor = self.cursor
        var hovered: DoubleValue? = nil
        
        var i: Int = 0
        for _ in 0..<grid.columns {
            for _ in 0..<grid.rows {
                let rect = NSRect(origin: origin, size: size)
                let box = NSBezierPath(roundedRect: rect, xRadius: 1, yRadius: 1)
                (values[i].map { $0.value > 0 ? self.okColor : self.notOkColor } ?? self.inactiveColor).setFill()
                box.fill()
                box.close()
                if let c = cursor, rect.contains(c), let v = values[i] {
                    hovered = v
                }
                i += 1
                origin.x += size.width + spacing
            }
            origin.x = 0
            origin.y -= size.height + spacing
        }
        
        if let v = hovered, let c = cursor {
            let text = self.dateFormatter.string(from: v.ts)
            drawToolTip(self.bounds, c, value: text)
        }
    }
    
    public func historyUpdated() {
        self.displayIfVisible()
    }
    
    public func addValue(_ value: Bool, at date: Date = Date()) {
        self.history.append(value, at: date)
        self.displayIfVisible()
    }
    
    public override func mouseEntered(with event: NSEvent) {
        self.cursor = self.convert(event.locationInWindow, from: nil)
        self.needsDisplay = true
    }
    
    public override func mouseMoved(with event: NSEvent) {
        self.cursor = self.convert(event.locationInWindow, from: nil)
        self.needsDisplay = true
    }
    
    public override func mouseExited(with event: NSEvent) {
        self.cursor = nil
        self.needsDisplay = true
    }
    
    public override func updateTrackingAreas() {
        self.trackingAreas.forEach({ self.removeTrackingArea($0) })
        self.addTrackingArea(NSTrackingArea(
            rect: CGRect(x: 0, y: 0, width: self.frame.width, height: self.frame.height),
            options: [.activeAlways, .mouseEnteredAndExited, .mouseMoved, .inVisibleRect],
            owner: self, userInfo: nil
        ))
        super.updateTrackingAreas()
    }
}

public class BarChartView: ChartView {
    private var values: [ColorValue] = []
    
    private var size: CGFloat?
    private var horizontal: Bool
    
    public init(frame: NSRect = NSRect.zero, size: CGFloat? = nil, horizontal: Bool = false, animation: Bool = true) {
        self.size = size
        self.horizontal = horizontal
        
        super.init(frame: frame, queueLabel: "eu.exelban.Stats.Charts.Bar")
        self.animationEnabled = animation
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    public override func draw(_ dirtyRect: NSRect) {
        var widthHeight: CGFloat? = nil
        var isHorizontal: Bool = false
        var values: [ColorValue] = []
        self.read {
            widthHeight = self.size
            isHorizontal = self.horizontal
            values = self.values
        }
        
        let totalValue = values.reduce(0) { $0 + $1.value }
        if totalValue < 1 {
            values.append(ColorValue(1 - totalValue, color: NSColor.lightGray.withAlphaComponent(0.25)))
        }
        
        let barSize = widthHeight ?? (isHorizontal ? self.frame.height : self.frame.width)
        let adjustedTotal = values.reduce(0) { $0 + $1.value }
        guard adjustedTotal > 0 else { return }
        
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        
        let barRect: NSRect = isHorizontal
            ? NSRect(x: 0, y: (self.frame.height - barSize) / 2, width: self.frame.width, height: barSize)
            : NSRect(x: (self.frame.width - barSize) / 2, y: 0, width: barSize, height: self.frame.height)
        let clipPath = NSBezierPath(roundedRect: barRect, xRadius: 3, yRadius: 3)
        
        context.saveGState()
        clipPath.addClip()
        
        var list: [(value: Double, path: NSBezierPath)] = []
        var offset: CGFloat = 0
        
        for value in values {
            let color = value.color ?? .controlAccentColor
            let segmentLength = CGFloat(value.value / adjustedTotal) * (isHorizontal ? self.frame.width : self.frame.height)
            
            let rect: NSRect = isHorizontal
                ? NSRect(x: offset, y: (self.frame.height - barSize) / 2, width: segmentLength, height: barSize)
                : NSRect(x: (self.frame.width - barSize) / 2, y: offset, width: barSize, height: segmentLength)
                
            let path = NSBezierPath(rect: rect)
            color.setFill()
            path.fill()
            
            list.append((value: value.value, path: path))
            offset += segmentLength
        }
        
        context.restoreGState()
    }
    
    public func setValue(_ values: ColorValue) {
        self.write { self.values = [values] }
        self.fadeOrDisplay()
    }
    
    public func setValues(_ values: [ColorValue]) {
        self.write { self.values = sanitized(values) }
        self.fadeOrDisplay()
    }
}
