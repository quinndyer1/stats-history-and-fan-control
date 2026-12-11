public protocol KeyValue_p {}

final class Store {
    static let shared = Store()
    private var values: [String: String] = [:]

    func string(key: String, defaultValue: String) -> String { values[key] ?? defaultValue }
    func set(key: String, value: String) { values[key] = value }
}

final class ChartHistoryStore {
    static let shared = ChartHistoryStore()
    static let now: TimeInterval = 1_735_740_000
    private var series = ChartHistorySeries()

    func append(key: String, value: Double, date: Date) {
        series.append(value: value, time: date.timeIntervalSince1970, bootTime: Self.now - 3600)
    }

    func snapshot(key: String, range: ChartHistoryRange, limit: Int) ->
        (samples: [ChartHistorySample], start: TimeInterval, end: TimeInterval) {
        let start = Self.now - (range.seconds ?? 3600)
        return (series.query(start: start, end: Self.now, limit: limit), start, Self.now)
    }
}

var checks = 0
func check(_ value: @autoclosure () -> Bool, _ message: String) {
    checks += 1
    precondition(value(), message)
}

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
NSTimeZone.default = TimeZone(secondsFromGMT: 0)!
let frame = NSRect(x: 0, y: 0, width: 264, height: 130)
let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
let chart = LineChartView(frame: frame, num: 120, scale: .linear)
window.contentView = chart
chart.enableHistory(key: "sensor.test")
chart.setTemperatureComponent(.processor)
chart.setSuffix("°C")

let control = chart.subviews.compactMap { $0 as? NSSegmentedControl }.first!
check(control.segmentCount == ChartHistoryRange.allCases.count, "A segment for each range")
let picker = NSPoint(x: control.frame.midX, y: control.frame.midY)
let plot = NSPoint(x: frame.midX, y: 42)
check(chart.hitTest(picker) === control, "Plot overlay must let the range picker receive clicks")
check(chart.hitTest(plot) === chart, "The chart receives plot clicks and drag events")
chart.setTooltipEnabled(false)
check(chart.hitTest(picker) === control, "Disabling tooltips preserves range selection")
check(chart.hitTest(plot) == nil, "Disabling tooltips passes plot clicks through")
chart.setTooltipEnabled(true)
control.selectedSegment = 1
check(control.sendAction(control.action, to: control.target), "Range action reaches the chart")
check(Store.shared.string(key: "ChartHistoryRange_sensor.test", defaultValue: "") == "fifteenMinutes",
      "The picker saves the selected time range")

// Draw two real runs with a quiet baseline, two warmer peaks and a gap.
for second in stride(from: 0, through: 900, by: 3) where !(420..<498).contains(second) {
    let x = Double(second)
    func peak(_ center: Double, _ width: Double) -> Double {
        exp(-pow((x - center) / width, 2))
    }
    let base = 38 + 3 * sin(x / 43) + 0.8 * sin(x / 4) + 1.1 * sin(x / 13)
    let celsius = base + 36 * peak(220, 68) + 13 * peak(320, 52) + 40 * peak(670, 100) + 7 * peak(640, 18)
    let date = Date(timeIntervalSince1970: ChartHistoryStore.now - 900 + x)
    chart.addValue(DoubleValue(celsius / 100, at: date))
}

for (style, name) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
    let appearance = NSAppearance(named: style)!
    window.appearance = appearance
    chart.appearance = appearance
    appearance.performAsCurrentDrawingAppearance {
        window.backgroundColor = .windowBackgroundColor
        chart.layoutSubtreeIfNeeded()
        chart.display()
        let pixels = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 528, pixelsHigh: 260,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        pixels.size = frame.size
        let context = NSGraphicsContext(bitmapImageRep: pixels)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        NSColor.windowBackgroundColor.setFill()
        frame.fill()
        chart.displayIgnoringOpacity(frame, in: context)
        NSGraphicsContext.restoreGraphicsState()
        let background = pixels.colorAt(x: 0, y: 0)!
        let gap = pixels.colorAt(x: 264, y: 202)!
        check(abs(gap.blueComponent - background.blueComponent) < 0.02 &&
              abs(gap.redComponent - background.redComponent) < 0.02,
              "The gap between recording runs stays blank in \(name) mode")
        for x in [132, 393] {
            let cool = pixels.colorAt(x: x, y: 202)!
            let warm = pixels.colorAt(x: x, y: 102)!
            check(cool.blueComponent > cool.redComponent && warm.redComponent > warm.blueComponent,
                  "Each peak in \(name) mode has the expected temperature gradient")
        }
        let url = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("temperature-\(name).png")
        try! pixels.representation(using: .png, properties: [:])!.write(to: url)
    }
}
print("PASS: \(checks) AppKit range picker and temperature chart checks")
