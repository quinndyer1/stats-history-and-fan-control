//
//  popup.swift
//  Sensors
//
//  Created by Serhiy Mytrovtsiy on 22/06/2020.
//  Using Swift 5.0.
//  Running on macOS 10.15.
//
//  Copyright © 2020 Serhiy Mytrovtsiy. All rights reserved.
//

import Cocoa
import Kit

internal class Popup: PopupWrapper {
    // Fan views retain pending mode changes and cached readings between openings.
    override var retainsContentWhenHidden: Bool { true }

    private var list: [String: NSView] = [:]
    
    private var unknownSensorsState: Bool { Store.shared.bool(key: "Sensors_unknown", defaultValue: false) }
    #if STATS_HISTORY_ONLY
    private var fanValueState: FanValue = .rpm
    #else
    private var fanValueState: FanValue = .percentage
    #endif
    
    private var sensors: [Sensor_p] = []
    private let settingsView: NSStackView = NSStackView()
    private let sensorsCache = PopupCache<[Sensor_p]>()
    
    #if !STATS_HISTORY_ONLY
    private var fanControlState: Bool {
        get { Store.shared.bool(key: "Sensors_fanControl", defaultValue: true) }
        set { Store.shared.set(key: "Sensors_fanControl", value: newValue) }
    }
    #endif

    public init() {
        super.init(ModuleType.sensors, frame: NSRect( x: 0, y: 0, width: Constants.Popup.width, height: 0))
        
        self.fanValueState = FanValue(rawValue: Store.shared.string(key: "Sensors_popup_fanValue", defaultValue: self.fanValueState.rawValue)) ?? .percentage
        
        self.orientation = .vertical
        self.spacing = 0
        self.translatesAutoresizingMaskIntoConstraints = false
        self.widthAnchor.constraint(equalToConstant: Constants.Popup.width).isActive = true
        
        self.settingsView.orientation = .vertical
        self.settingsView.spacing = Constants.Settings.margin
        
        self.settingsView.addArrangedSubview(PreferencesSection([
            PreferencesRow(localizedString("Keyboard shortcut"), component: KeyboardShartcutView(
                callback: self.setKeyboardShortcut,
                value: self.keyboardShortcut
            ))
        ]))
        
        self.settingsView.addArrangedSubview(PreferencesSection([
            PreferencesRow(localizedString("Fan value"), component: selectView(
                action: #selector(self.toggleFanValue),
                items: FanValues,
                selected: self.fanValueState.rawValue
            ))
        ]))
        #if arch(arm64) && !STATS_HISTORY_ONLY
        NotificationCenter.default.addObserver(self, selector: #selector(self.checkFanModesAndResetFtst), name: .checkFanModes, object: nil)
        #endif
    }
    
    deinit {
        NotificationCenter.default.removeObserver(self)
    }
    
    #if arch(arm64) && !STATS_HISTORY_ONLY
    @objc private func checkFanModesAndResetFtst() {
        let fanViews = self.list.values.compactMap { $0 as? FanView }
        // A row hidden before launch may never have created a FanView.
        guard !fanViews.isEmpty, fanViews.count == self.sensors.filter({ $0.type == .fan && !$0.isComputed }).count else { return }
        guard fanViews.allSatisfy({ $0.fan.mode.isAutomatic && !$0.earlyCoolingEnabled }) else { return }
        SMCHelper.shared.resetFanControl()
    }
    #endif
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    internal func setup(_ values: [Sensor_p]? = nil, reload: Bool = false) {
        guard let values = reload ? self.sensors : values else { return }
        var fans = values.filter({ $0.type == .fan && $0.popupState })
        let physicalFanCount = values.filter({ $0.type == .fan && !$0.isComputed }).count
        let visiblePhysicalFanCount = fans.filter({ !$0.isComputed }).count
        if physicalFanCount > 0 && visiblePhysicalFanCount == physicalFanCount {
            fans.removeAll(where: { $0.key == "Fastest fan" && $0.isComputed })
        }
        #if STATS_HISTORY_ONLY
        self.list.removeAll()
        #else
        // Keep physical fan state and queued changes when a row is hidden or rebuilt.
        // Removed sensors and old chart views must not stay subscribed.
        let physicalKeys = Set(values.filter { $0.type == .fan && !$0.isComputed }.map { $0.key })
        self.list = self.list.filter { physicalKeys.contains($0.key) && $0.value is FanView }
        #endif
        var sensors = values
        if !self.unknownSensorsState {
            sensors = sensors.filter({ $0.group != .unknown })
        }
        
        self.subviews.forEach({ $0.removeFromSuperview() })
        if !reload {
            self.settingsView.subviews.filter({ $0.identifier == NSUserInterfaceItemIdentifier("sensor") }).forEach { v in
                v.removeFromSuperview()
            }
        }
        
        if !fans.isEmpty {
            #if STATS_HISTORY_ONLY
            let separator = SeparatorView(label: localizedString("Fans"))
            #else
            let separator = SeparatorView(
                label: localizedString("Fans"),
                button: PopupButton(toolTip: localizedString("Control"), state: self.fanControlState) { [weak self] in
                    self?.toggleFanControl()
                }
            )
            #endif
            separator.widthAnchor.constraint(equalToConstant: Constants.Popup.width).isActive = true
            self.addArrangedSubview(separator)
            
            let container = NSStackView()
            container.orientation = .vertical
            container.spacing = Constants.Popup.spacing
            
            fans.forEach { (f: Sensor_p) in
                if let fan = f as? Fan {
                    if f.isComputed {
                        let sensor = FanSpeedView(fan, width: Constants.Popup.width, format: self.fanValueState)
                        self.list[fan.key] = sensor
                        container.addArrangedSubview(sensor)
                    } else {
                        #if STATS_HISTORY_ONLY
                        let view = SensorView(fan, width: Constants.Popup.width) { [weak self] in
                            self?.resizeToFitContent()
                        }
                        #else
                        let view = (self.list[fan.key] as? FanView) ?? FanView(fan, width: Constants.Popup.width) {}
                        if !reload { view.fan = fan }
                        view.sizeCallback = { [weak self] in self?.resizeToFitContent() }
                        #endif
                        self.list[fan.key] = view
                        container.addArrangedSubview(view)
                    }
                }
            }
            
            self.addArrangedSubview(container)
        }
        
        var types: [SensorType] = []
        sensors.forEach { (s: Sensor_p) in
            if !types.contains(s.type) {
                types.append(s.type)
            }
        }
        
        types.forEach { (typ: SensorType) in
            var filtered = sensors.filter{ $0.type == typ }
            var groups: [SensorGroup] = []
            filtered.forEach { (s: Sensor_p) in
                if !groups.contains(s.group) {
                    groups.append(s.group)
                }
            }
            
            if !reload {
                let section = PreferencesSection(title: localizedString(typ.rawValue))
                section.identifier = NSUserInterfaceItemIdentifier("sensor")
                groups.forEach { (group: SensorGroup) in
                    filtered.filter{ $0.group == group }.forEach { (s: Sensor_p) in
                        let btn = switchView(
                            action: #selector(self.toggleSensor),
                            state: s.popupState
                        )
                        btn.identifier = NSUserInterfaceItemIdentifier(rawValue: s.key)
                        section.add(PreferencesRow(localizedString(s.name), component: btn))
                    }
                }
                self.settingsView.addArrangedSubview(section)
            }
            
            if typ == .fan { return }
            filtered = filtered.filter{ $0.popupState }
            if filtered.isEmpty { return }
            
            self.addArrangedSubview(separatorView(localizedString(typ.rawValue), width: Constants.Popup.width))
            groups.forEach { (group: SensorGroup) in
                filtered.filter{ $0.group == group }.forEach { (s: Sensor_p) in
                    let sensor = SensorView(s, width: Constants.Popup.width) { [weak self] in
                        self?.resizeToFitContent()
                    }
                    self.addArrangedSubview(sensor)
                    self.list[s.key] = sensor
                }
            }
        }
        
        if !reload {
            self.sensors = values
        }
        self.resizeToFitContent()
    }
    
    private var observationDates: [String: Date] = [:]

    internal func usageCallback(_ values: [Sensor_p], observations: [String: Date] = [:]) {
        DispatchQueue.main.async(execute: {
            self.observationDates = observations
            // Recording measured RPM is read-only and independent of the fan's
            // selected control mode or whether its graph is currently expanded.
            values.compactMap { $0 as? Fan }.filter { !$0.isComputed && $0.value.isFinite && $0.value >= 0 && $0.value <= 30000 && $0.value != 1 }.forEach { fan in
                guard let acquired = observations[fan.key] else { return }
                ChartHistoryStore.shared.append(key: "fan.\(fan.id).rpm", value: fan.value / 100, date: acquired)
                #if STATS_HISTORY_ONLY
                (self.list[fan.key] as? SensorView)?.refreshHistory()
                #else
                (self.list[fan.key] as? FanView)?.refreshHistory()
                #endif
            }
            values.filter({ $0 is Sensor }).forEach { (s: Sensor_p) in
                if let sensor = self.list[s.key] as? SensorView {
                    sensor.addHistoryPoint(s, date: observations[s.key])
                }
            }
            
            self.sensorsCache.apply(values, visible: self.window?.isVisible ?? false, render: self.renderSensors)
        })
    }
    
    private func renderSensors(_ values: [Sensor_p]) {
        let now = Date()
        let freshnessLimit = TimeInterval(max(15, Store.shared.int(key: "Sensors_updateInterval", defaultValue: 3) * 3))
        values.forEach { (s: Sensor_p) in
            switch self.list[s.key] {
            #if !STATS_HISTORY_ONLY
            case let fan as FanView:
                if let f = s as? Fan {
                    fan.update(f)
                }
            #endif
            case let row as FanSpeedView:
                if let fan = s as? Fan {
                    row.update(fan, format: self.fanValueState)
                }
            case let sensor as SensorView:
                let fresh = self.observationDates[s.key].map { now.timeIntervalSince($0) >= 0 && now.timeIntervalSince($0) <= freshnessLimit } ?? false
                sensor.update(s, isFresh: fresh)
            case .none, .some:
                break
            }
        }
    }
    
    public override func appear() {
        self.replay(self.sensorsCache, render: self.renderSensors)
    }
    
    // MARK: - Settings
    
    public override func settings() -> NSView? {
        self.settingsView
    }
    
    @objc private func toggleFanValue(_ sender: NSMenuItem) {
        if let key = sender.representedObject as? String, let value = FanValue(rawValue: key) {
            self.fanValueState = value
            Store.shared.set(key: "Sensors_popup_fanValue", value: self.fanValueState.rawValue)
        }
    }
    
    // MARK: helpers
    
    @objc private func toggleSensor(_ sender: NSControl) {
        guard let id = sender.identifier else { return }
        Store.shared.set(key: "sensor_\(id.rawValue)_popup", value: controlState(sender))
        self.setup(reload: true)
    }
    
    #if !STATS_HISTORY_ONLY
    @objc private func toggleFanControl() {
        self.fanControlState = !self.fanControlState
        NotificationCenter.default.post(name: .toggleFanControl, object: nil, userInfo: ["state": self.fanControlState])
    }
    #endif
}

// MARK: - Sensor view

internal class SensorView: NSStackView {
    public var sizeCallback: (() -> Void)
    
    private var valueView: ValueSensorView!
    private var chartView: ChartSensorView!
    
    private var openned: Bool = false
    
    private var fanValueState: FanValue {
        #if STATS_HISTORY_ONLY
        let fallback: FanValue = .rpm
        #else
        let fallback: FanValue = .percentage
        #endif
        return FanValue(rawValue: Store.shared.string(key: "Sensors_popup_fanValue", defaultValue: fallback.rawValue)) ?? fallback
    }
    
    public init(_ sensor: Sensor_p, width: CGFloat, toggleable: Bool = true, callback: @escaping (() -> Void)) {
        self.sizeCallback = callback
        
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 22))
        
        self.orientation = .vertical
        self.distribution = .fillProportionally
        self.spacing = 0
        
        self.valueView = ValueSensorView(sensor, width: width, toggleable: toggleable, callback: { [weak self] in
            self?.open()
        })
        var historyKey = "sensor.\(sensor.type.rawValue).\(sensor.key)"
        #if STATS_HISTORY_ONLY
        // The RPM series is collected once in usageCallback, including
        // when this row is hidden or its chart is collapsed.
        if let fan = sensor as? Fan { historyKey = "fan.\(fan.id).rpm" }
        #endif
        self.chartView = ChartSensorView(width: width, suffix: sensor.unit, key: historyKey, temperatureComponent: sensor.type == .temperature ? ValueSensorView.temperatureComponent(sensor) : nil)
        
        self.addArrangedSubview(self.valueView)
        
        NSLayoutConstraint.activate([
            self.valueView.widthAnchor.constraint(equalTo: self.widthAnchor),
            self.widthAnchor.constraint(equalToConstant: self.bounds.width)
        ])
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    public func update(_ sensor: Sensor_p, isFresh: Bool = true) {
        var value = sensor.formattedPopupValue
        if let fan = sensor as? Fan {
            value = self.fanValueState == .percentage ? "\(fan.percentage)%" : fan.formattedValue
        }
        self.valueView.update(value, sensor: sensor, isFresh: isFresh)
    }
    
    public func addHistoryPoint(_ sensor: Sensor_p, date: Date?) {
        // Store canonical units so changing Celsius/Fahrenheit cannot splice two
        // different scales into the same historical temperature series.
        guard let date else { return }
        self.chartView.update(sensor.value, sensor.unit, date: date)
    }
    
    #if STATS_HISTORY_ONLY
    func refreshHistory() {
        guard self.openned else { return }
        self.chartView.subviews.forEach { $0.needsDisplay = true }
    }
    #endif

    private func open() {
        if self.openned {
            self.chartView.removeFromSuperview()
        } else {
            self.addArrangedSubview(self.chartView)
        }
        self.openned = !self.openned
        
        let h = self.arrangedSubviews.map({ $0.bounds.height }).reduce(0, +)
        self.setFrameSize(NSSize(width: self.frame.width, height: h))
        self.sizeCallback()
    }
}

internal class ValueSensorView: NSStackView {
    public var callback: (() -> Void)
    
    private var labelView: LabelField = {
        let view = LabelField(frame: NSRect.zero)
        view.cell?.truncatesLastVisibleLine = true
        return view
    }()
    private var valueView: ValueField = ValueField(frame: NSRect.zero)
    
    private let isToggleable: Bool
    
    public init(_ sensor: Sensor_p, width: CGFloat, toggleable: Bool = true, callback: @escaping (() -> Void)) {
        self.callback = callback
        self.isToggleable = toggleable
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 22))
        
        self.wantsLayer = true
        self.orientation = .horizontal
        self.distribution = .fillProportionally
        self.spacing = 0
        self.layer?.cornerRadius = 3
        
        self.labelView.stringValue = sensor.name
        self.labelView.toolTip = sensor.key
        self.valueView.stringValue = sensor.type == .fan ? "—" : sensor.formattedValue
        
        self.addArrangedSubview(self.labelView)
        self.addArrangedSubview(self.valueView)
        
        if self.isToggleable {
            self.addTrackingArea(NSTrackingArea(
                rect: NSRect(x: 0, y: 0, width: self.frame.width, height: 22),
                options: [NSTrackingArea.Options.activeAlways, NSTrackingArea.Options.mouseEnteredAndExited, NSTrackingArea.Options.activeInActiveApp],
                owner: self,
                userInfo: nil
            ))
        }
        
        NSLayoutConstraint.activate([
            self.labelView.heightAnchor.constraint(equalToConstant: 16),
            self.heightAnchor.constraint(equalToConstant: self.bounds.height)
        ])
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    public func update(_ value: String, sensor: Sensor_p, isFresh: Bool = true) {
        if sensor.type == .fan {
            // A failed read can carry the same numeric fallback as a stopped fan.
            let unavailable = "Current fan speed unavailable"
            self.valueView.stringValue = isFresh ? value : "—"
            self.valueView.toolTip = isFresh ? nil : unavailable
            self.valueView.setAccessibilityValue(isFresh ? value : unavailable)
            return
        }
        self.valueView.stringValue = value
        guard sensor.type == .temperature else { return }
        guard isFresh else {
            self.valueView.textColor = .secondaryLabelColor
            self.valueView.toolTip = "Current sensor reading unavailable. This value was not added to history."
            self.valueView.setAccessibilityValue("\(value), current reading unavailable")
            return
        }
        let component = Self.temperatureComponent(sensor)
        let baseline = ChartHistoryStore.shared.baseline(key: "sensor.\(sensor.type.rawValue).\(sensor.key)").map { $0 * 100 }
        guard let appearance = ChartTemperatureAppearance.evaluate(celsius: sensor.value, baseline: baseline, component: component) else {
            self.valueView.textColor = .secondaryLabelColor
            return
        }
        self.valueView.textColor = appearance.displayColor(darkMode: isDarkMode)
        let reference = baseline.map { " · Recent usual \(Kit.temperature($0))" } ?? ""
        self.valueView.toolTip = "\(appearance.description)\(reference). Color uses this component's display range; recent readings adjust its shade. Recent usual uses the last 30 minutes, after five minutes of observed readings. It is not a hardware safety limit."
        self.valueView.setAccessibilityValue("\(value), \(appearance.description)")
    }

    internal static func temperatureComponent(_ sensor: Sensor_p) -> ChartTemperatureAppearance.Component {
        let name = sensor.name.lowercased()
        let key = sensor.key.lowercased()
        // Match component identity before broad groups: some HID disk sensors
        // inherit a GPU group from the upstream sensor list.
        if key == "th0x" || key.hasPrefix("nand ch") || name.contains("disk") || name.contains("ssd") || name.contains("nand") { return .storage }
        if key == "tb1t" || key == "tb2t" || key == "gas gauge battery" || name.contains("battery") { return .battery }
        // Wireless hardware and exhaust airflow are internal components, not
        // room ambient air. Do not classify them with a generic "air" match.
        if key == "tw0p" || key == "talp" || key == "tarf" || name.contains("airport") || name.contains("airflow") { return .other }
        if name.contains("ambient") { return .ambient }
        if sensor.group == .CPU || sensor.group == .GPU { return .processor }
        return .other
    }
    
    override func mouseDown(with theEvent: NSEvent) {
        guard self.isToggleable else { return }
        self.callback()
    }
    
    public override func mouseEntered(with: NSEvent) {
        guard self.isToggleable else { return }
        self.layer?.backgroundColor = .init(gray: 0.01, alpha: 0.05)
    }
    
    public override func mouseExited(with: NSEvent) {
        guard self.isToggleable else { return }
        self.layer?.backgroundColor = .none
    }
}

internal class ChartSensorView: NSStackView {
    private var chart: LineChartView? = nil
    private var currentSuffix: String
    
    public init(width: CGFloat, suffix: String, key: String, temperatureComponent: ChartTemperatureAppearance.Component? = nil) {
        self.currentSuffix = suffix
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 100))
        
        self.wantsLayer = true
        self.layer?.backgroundColor = NSColor.lightGray.withAlphaComponent(0.1).cgColor
        self.orientation = .horizontal
        self.distribution = .fillProportionally
        self.spacing = 0
        self.layer?.cornerRadius = 3
        
        self.chart = LineChartView(frame: NSRect(x: 0, y: 0, width: self.frame.width, height: self.frame.height), num: 120, scale: .linear)
        self.chart?.setSuffix(suffix)
        self.chart?.enableHistory(key: key)
        self.chart?.setTemperatureComponent(temperatureComponent)
        if suffix == "RPM" {
            self.chart?.setDisplaySmoothingThreshold(1.5)
        }
        self.chart?.setToolTipFunc { point in
            let value = point.value * 100
            if temperatureComponent != nil { return Kit.temperature(value, fractionDigits: 1) }
            if suffix == "RPM" { return "\(Int(value.rounded())) RPM" }
            return "\(NumberFormatter.localizedString(from: NSNumber(value: value), number: .decimal)) \(suffix)"
        }
        
        if let view = self.chart {
            self.addArrangedSubview(view)
        }
        
        NSLayoutConstraint.activate([
            self.widthAnchor.constraint(equalToConstant: self.bounds.width),
            self.heightAnchor.constraint(equalToConstant: self.bounds.height)
        ])
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    override func updateLayer() {
        self.chart?.display()
    }
    
    public func update(_ value: Double, _ suffix: String, date: Date = Date()) {
        guard let chart = self.chart else { return }
        if self.currentSuffix != suffix {
            self.currentSuffix = suffix
            chart.setSuffix(suffix)
        }
        var point = DoubleValue(value / 100)
        point.ts = date
        chart.addValue(point)
    }
}

// MARK: - Fan view

private class FanSpeedView: NSStackView {
    static let verticalInset: CGFloat = 4
    private let valueField = TextView()
    private let barView = BarChartView(size: 6, horizontal: true)
    
    init(_ fan: Fan, width: CGFloat, format: FanValue) {
        let inset = fan.isComputed ? FanSpeedView.verticalInset : 0
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 16 + 2*inset))
        self.widthAnchor.constraint(equalToConstant: self.frame.width).isActive = true
        self.heightAnchor.constraint(equalToConstant: self.frame.height).isActive = true
        self.orientation = .horizontal
        self.alignment = .centerY
        self.edgeInsets = NSEdgeInsets(top: inset, left: 0, bottom: inset, right: 0)
        self.distribution = .fillEqually
        self.spacing = 0
        
        let nameField: NSTextField = TextView()
        nameField.stringValue = fan.name
        nameField.toolTip = fan.key
        nameField.cell?.truncatesLastVisibleLine = true
        
        self.valueField.font = NSFont.systemFont(ofSize: 13, weight: .regular)
        self.valueField.alignment = .trailing
        self.barView.widthAnchor.constraint(equalToConstant: 110).isActive = true
        
        self.addArrangedSubview(nameField)
        self.addArrangedSubview(self.barView)
        self.addArrangedSubview(self.valueField)
        self.update(fan, format: format)
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    func update(_ fan: Fan, format: FanValue) {
        if !fan.value.isFinite || !(0...30000).contains(fan.value) || fan.value == 1 ||
            !fan.maxSpeed.isFinite || fan.maxSpeed <= 1 || fan.maxSpeed > 30000 {
            self.valueField.stringValue = fan.formattedValue
        } else {
            self.valueField.stringValue = format == .percentage ? "\(fan.percentage)%" : fan.formattedValue
        }
        self.valueField.toolTip = fan.formattedValue
        self.barView.setValue(ColorValue(Double(max(0, fan.percentage)) / 100))
    }
}

#if !STATS_HISTORY_ONLY
internal class FanView: NSStackView {
    public var sizeCallback: (() -> Void)
    
    internal var fan: Fan
    private var ready: Bool = false
    
    private var helperView: NSView? = nil
    private var controlView: NSView? = nil
    private var buttonsView: NSView? = nil
    
    private var valueField: NSTextField? = nil
    private var percentageField: NSTextField? = nil
    private var audioBadge: NSTextField? = nil
    private var sliderValueField: NSTextField? = nil
    
    private var slider: NSSlider? = nil
    private var modeButtons: ModeButtons? = nil
    private var actionsButton: NSButton? = nil
    private var debouncer: DispatchWorkItem? = nil
    private var wakeRestore: DispatchWorkItem? = nil
    
    private var minBtn: NSButton? = nil
    private var maxBtn: NSButton? = nil
    
    private var speedState: Bool { Store.shared.bool(key: "Sensors_speed", defaultValue: false) }
    private var syncState: Bool { Store.shared.bool(key: "Sensors_fansSync", defaultValue: false) }
    private var earlyCooling: Bool { Store.shared.bool(key: "fan_\(self.fan.id)_earlyCooling", defaultValue: false) }
    private var audioCoolingActive: Bool { EarlyCoolingController.audioCoolingIDs.contains(self.fan.id) }
    private var effectiveCooling: Bool { self.earlyCooling || self.audioCoolingActive }
    internal var earlyCoolingEnabled: Bool { self.effectiveCooling }
    private var speed: Double {
        get {
            let value: Double
            if let v = self.fan.customSpeed, self.speedState {
                value = Double(v)
            } else {
                value = self.fan.value
            }
            return min(max(value, self.fan.minSpeed), self.fan.maxSpeed)
        }
    }
    private var manualDisplaySpeed: Double {
        guard self.fan.mode == .forced, !self.earlyCooling, let target = self.fan.customSpeed else { return self.speed }
        return min(max(Double(target), self.fan.minSpeed), self.fan.maxSpeed)
    }
    private var resetModeAfterSleep: Bool = false
    private var controlState: Bool
    private var helperInstalled: Bool = false
    private var helperButton: NSButton? = nil
    private var approvalPollTimer: Timer? = nil
    private var historyView: ChartSensorView?
    private var historyVisible: Bool = false
    
    private var horizontalMargin: CGFloat {
        self.edgeInsets.top + self.edgeInsets.bottom + (self.spacing*CGFloat(self.arrangedSubviews.count))
    }
    
    private var willSleepMode: FanMode? = nil // fan mode before sleep
    private var willSleepSpeed: Int? = nil // fan speed before sleep
    
    public init(_ fan: Fan, width: CGFloat, callback: @escaping (() -> Void)) {
        self.fan = fan
        self.sizeCallback = callback
        self.controlState = Store.shared.bool(key: "Sensors_fanControl", defaultValue: true)
        
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 0))
        
        self.helperView = self.noHelper()
        self.controlView = self.control()
        self.buttonsView = self.mode()
        
        self.orientation = .vertical
        self.alignment = .centerX
        self.distribution = .fillProportionally
        self.spacing = 1
        self.edgeInsets = NSEdgeInsets(top: FanSpeedView.verticalInset, left: 0, bottom: FanSpeedView.verticalInset, right: 0)
        self.wantsLayer = true
        self.layer?.cornerRadius = Constants.Popup.radius
        
        self.nameAndSpeed()
        self.setupControls()
        
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(self.wakeListener), name: NSWorkspace.didWakeNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(self.sleepListener), name: NSWorkspace.willSleepNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(self.syncFanSpeed), name: .syncFansControl, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(self.changeHelperState), name: .fanHelperState, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(self.controlCallback), name: .toggleFanControl, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(self.recheckHelperState), name: NSApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(self.earlyCoolingStopped), name: Notification.Name("StatsEarlyCoolingStopped"), object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(self.earlyCoolingStatusChanged), name: Notification.Name("StatsEarlyCoolingStatusChanged"), object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(self.fixedFanReset), name: Notification.Name("StatsFixedFanReset"), object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(self.audioCoolingChanged), name: Notification.Name("StatsAudioCoolingChanged"), object: nil)
        
        if let fanMode = self.fan.customMode, self.speedState, !fanMode.isAutomatic, self.controlState, self.helperInstalled, !self.effectiveCooling {
            let speed = self.fan.customSpeed == 0 ? 0 : Int(self.speed)
            SMCHelper.shared.setFanMode(fan.id, mode: fanMode.rawValue)
            self.modeButtons?.setMode(FanMode(rawValue: fanMode.rawValue) ?? .automatic)
            
            self.setSpeed(value: speed, then: { [weak self] in
                self?.sliderValueField?.textColor = .systemBlue
            })
        }
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    deinit {
        self.cancelPendingFanChanges()
        self.approvalPollTimer?.invalidate()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self, name: .syncFansControl, object: nil)
        NotificationCenter.default.removeObserver(self, name: .fanHelperState, object: nil)
        NotificationCenter.default.removeObserver(self, name: .toggleFanControl, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: Notification.Name("StatsEarlyCoolingStopped"), object: nil)
        NotificationCenter.default.removeObserver(self, name: Notification.Name("StatsEarlyCoolingStatusChanged"), object: nil)
        NotificationCenter.default.removeObserver(self, name: Notification.Name("StatsFixedFanReset"), object: nil)
        NotificationCenter.default.removeObserver(self, name: Notification.Name("StatsAudioCoolingChanged"), object: nil)
    }
    
    private func nameAndSpeed() {
        let row: NSStackView = NSStackView(frame: NSRect(x: 0, y: 0, width: self.frame.width, height: 22))
        row.widthAnchor.constraint(equalToConstant: self.frame.width).isActive = true
        row.heightAnchor.constraint(equalToConstant: row.bounds.height).isActive = true
        row.orientation = .horizontal
        row.distribution = .fill
        row.alignment = .centerY
        row.spacing = 7
        
        let nameField: NSTextField = TextView()
        nameField.stringValue = self.fan.name
        nameField.toolTip = self.fan.key
        nameField.cell?.truncatesLastVisibleLine = true
        nameField.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        nameField.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let audioBadge = TextView()
        audioBadge.stringValue = "Voicebox"
        audioBadge.font = NSFont.systemFont(ofSize: 9, weight: .medium)
        audioBadge.textColor = .secondaryLabelColor
        audioBadge.toolTip = localizedString("Cooler is active while Voicebox renders audio. Changing this fan takes priority.")
        audioBadge.setContentHuggingPriority(.required, for: .horizontal)
        audioBadge.isHidden = !self.audioCoolingActive
        self.audioBadge = audioBadge
        
        let valueField: NSTextField = TextView()
        valueField.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        valueField.alignment = .trailing
        valueField.stringValue = self.formattedRPM(self.fan.value)
        valueField.toolTip = localizedString("Current measured fan speed")
        valueField.setContentHuggingPriority(.required, for: .horizontal)

        let percentageField = TextView()
        percentageField.font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        percentageField.textColor = .secondaryLabelColor
        percentageField.alignment = .trailing
        percentageField.stringValue = self.formattedPercentage(self.fan)
        percentageField.toolTip = localizedString("Percentage of maximum fan speed")
        percentageField.setContentHuggingPriority(.required, for: .horizontal)

        let actions = NSButton(image: iconFromSymbol(name: "ellipsis", scale: .medium), target: self, action: #selector(self.showFanActions))
        actions.isBordered = false
        actions.contentTintColor = .secondaryLabelColor
        actions.toolTip = localizedString("More fan actions")
        actions.setAccessibilityLabel(localizedString("More fan actions"))
        actions.widthAnchor.constraint(equalToConstant: 18).isActive = true
        actions.heightAnchor.constraint(equalToConstant: 20).isActive = true
        self.actionsButton = actions
        
        row.addArrangedSubview(nameField)
        row.addArrangedSubview(audioBadge)
        row.addArrangedSubview(valueField)
        row.addArrangedSubview(percentageField)
        row.addArrangedSubview(actions)
        
        self.valueField = valueField
        self.percentageField = percentageField
        
        self.addArrangedSubview(row)
    }

    private func updateCoolingBadge() {
        let paused = self.effectiveCooling &&
            (EarlyCoolingController.pausedCoolingIDs.contains(self.fan.id) || !self.helperInstalled)
        self.audioBadge?.stringValue = paused ? localizedString("Paused") : "Voicebox"
        self.audioBadge?.isHidden = !paused && !self.audioCoolingActive
        self.audioBadge?.toolTip = paused
            ? localizedString("Cooler is waiting for fresh temperature readings or fan control to reconnect. Your selection is saved and will resume automatically.")
            : localizedString("Cooler is active while Voicebox renders audio. Changing this fan takes priority.")
    }

    @objc private func showFanActions(_ sender: NSButton) {
        self.modeButtons?.showActions(from: sender)
    }

    private func formattedRPM(_ value: Double) -> String {
        guard value.isFinite, value >= 0, value <= 30000, value != 1 else { return "—" }
        return "\(NumberFormatter.localizedString(from: NSNumber(value: Int(value)), number: .decimal)) RPM"
    }

    private func formattedPercentage(_ fan: Fan) -> String {
        guard fan.value.isFinite, fan.value >= 0, fan.value <= 30000, fan.value != 1,
              fan.maxSpeed.isFinite, fan.maxSpeed > 1, fan.maxSpeed <= 30000 else { return "" }
        return "\(min(max(fan.percentage, 0), 100))%"
    }
    
    private func noHelper() -> NSView {
        let view: NSView = NSView(frame: NSRect(x: 0, y: 0, width: self.frame.width, height: 30))
        view.heightAnchor.constraint(equalToConstant: view.bounds.height).isActive = true
        
        let container = NSStackView(frame: NSRect(x: 0, y: 4, width: view.frame.width, height: view.frame.height - 8))
        container.wantsLayer = true
        container.layer?.cornerRadius = Constants.Popup.radius
        container.orientation = .horizontal
        container.alignment = .centerY
        container.distribution = .fillProportionally
        container.spacing = 0
        container.wantsLayer = true
        container.layer?.backgroundColor = (isDarkMode ? NSColor(red: 17/255, green: 17/255, blue: 17/255, alpha: 0.25) : NSColor(red: 225/255, green: 225/255, blue: 225/255, alpha: 1)).cgColor
        
        let button: NSButton = NSButton()
        button.isBordered = false
        button.target = self
        button.isBordered = false
        button.wantsLayer = true
        button.layer?.backgroundColor = NSColor.clear.cgColor
        button.attributedTitle = NSAttributedString(string: localizedString("Install fan helper"), attributes: [
            .foregroundColor: NSColor.secondaryLabelColor,
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold)
        ])
        button.action = #selector(self.installHelper)
        self.helperButton = button
        
        container.addArrangedSubview(button)
        view.addSubview(container)
        
        return view
    }
    
    private func mode() -> NSView {
        let view: NSView = NSView(frame: NSRect(x: 0, y: 0, width: self.frame.width, height: 36))
        view.heightAnchor.constraint(equalToConstant: view.bounds.height).isActive = true
        
        let buttons = ModeButtons(frame: NSRect(
            x: 0,
            y: 4,
            width: view.frame.width,
            height: view.frame.height - 8
        ), mode: self.fan.mode)
        buttons.callback = { [weak self] (mode: FanMode) in
            self?.beginUserPolicyChange(mode: mode.isAutomatic ? "automatic" : "forced")
            let wasEarlyCooling = self?.earlyCooling ?? false
            self?.cancelPendingFanChanges()
            self?.stopEarlyCooling(nextMode: mode.isAutomatic ? "automatic" : "forced")
            if let fan = self?.fan, mode == .automatic || fan.mode != mode || wasEarlyCooling {
                self?.fan.mode = mode
                self?.fan.customMode = mode
                SMCHelper.shared.setFanMode(fan.id, mode: mode.rawValue)
            }
            self?.toggleControlView(mode == .forced)
        }
        buttons.off = { [weak self] in
            self?.beginUserPolicyChange(mode: "off")
            let wasEarlyCooling = self?.earlyCooling ?? false
            self?.cancelPendingFanChanges()
            self?.stopEarlyCooling(nextMode: "off")
            if let fan = self?.fan {
                if self?.fan.mode != .forced || wasEarlyCooling {
                    self?.fan.mode = .forced
                    SMCHelper.shared.setFanMode(fan.id, mode: FanMode.forced.rawValue)
                }
                self?.fan.customMode = .forced
                SMCHelper.shared.setFanSpeed(fan.id, speed: 0)
                self?.fan.customSpeed = 0
            }
            self?.toggleControlView(false)
        }
        buttons.turbo = { [weak self] in
            self?.beginUserPolicyChange(mode: "turbo")
            let wasEarlyCooling = self?.earlyCooling ?? false
            self?.cancelPendingFanChanges()
            self?.stopEarlyCooling(nextMode: "turbo")
            if let fan = self?.fan {
                if self?.fan.mode != .forced || wasEarlyCooling {
                    self?.fan.mode = .forced
                    SMCHelper.shared.setFanMode(fan.id, mode: FanMode.forced.rawValue)
                }
                self?.fan.customMode = .forced
                SMCHelper.shared.setFanSpeed(fan.id, speed: Int(fan.maxSpeed))
                self?.fan.customSpeed = Int(fan.maxSpeed)
            }
            self?.toggleControlView(false)
        }
        buttons.earlyCooling = { [weak self] in
            self?.startEarlyCooling()
        }
        buttons.history = { [weak self] in self?.toggleHistory() }
        buttons.historyIsVisible = { [weak self] in self?.historyVisible ?? false }
        if self.effectiveCooling { buttons.setEarlyCooling(notify: false) }
        
        view.addSubview(buttons)
        self.modeButtons = buttons
        
        return view
    }

    private func startEarlyCooling() {
        self.beginUserPolicyChange(mode: "earlyCooling")
        guard !self.earlyCooling else { return }
        self.cancelPendingFanChanges()
        self.willSleepMode = nil
        self.willSleepSpeed = nil
        Store.shared.set(key: "fan_\(self.fan.id)_earlyCooling", value: true)
        // A curve is a separate control policy, never a saved fixed-RPM mode.
        self.fan.customMode = .automatic
        self.modeButtons?.setEarlyCooling(notify: false)
        self.toggleControlView(false)
        NotificationCenter.default.post(name: Notification.Name("StatsEarlyCoolingChanged"), object: nil, userInfo: ["id": self.fan.id, "enabled": true])
        self.updateCoolingBadge()
    }

    private func toggleHistory() {
        if self.historyVisible {
            self.historyView?.removeFromSuperview()
        } else {
            if self.historyView == nil {
                self.historyView = ChartSensorView(width: self.frame.width, suffix: "RPM", key: "fan.\(self.fan.id).rpm")
            }
            if let history = self.historyView { self.addArrangedSubview(history) }
        }
        self.historyVisible.toggle()
        let height = self.arrangedSubviews.map { $0.bounds.height }.reduce(0, +)
        self.setFrameSize(NSSize(width: self.frame.width, height: height + self.horizontalMargin))
        self.sizeCallback()
    }

    private func keepHistoryLast() {
        guard self.historyVisible, let history = self.historyView,
              self.arrangedSubviews.last !== history else { return }
        history.removeFromSuperview()
        self.addArrangedSubview(history)
    }

    public func refreshHistory() {
        guard self.historyVisible else { return }
        self.historyView?.needsDisplay = true
        self.historyView?.subviews.forEach { $0.needsDisplay = true }
    }

    private func stopEarlyCooling(nextMode: String) {
        guard self.earlyCooling else { return }
        Store.shared.set(key: "fan_\(self.fan.id)_earlyCooling", value: false)
        NotificationCenter.default.post(name: Notification.Name("StatsEarlyCoolingChanged"), object: nil, userInfo: ["id": self.fan.id, "enabled": false, "mode": nextMode])
        self.updateCoolingBadge()
    }

    private func beginUserPolicyChange(mode: String) {
        self.cancelPendingFanChanges()
        NotificationCenter.default.post(name: Notification.Name("StatsFanUserPolicyChanged"), object: nil,
                                        userInfo: ["id": self.fan.id, "mode": mode])
    }

    @objc private func audioCoolingChanged(_ notification: Notification) {
        guard notification.userInfo?["id"] as? Int == self.fan.id else { return }
        self.cancelPendingFanChanges()
        self.updateCoolingBadge()
        if self.effectiveCooling {
            self.modeButtons?.setEarlyCooling(notify: false)
            self.toggleControlView(false)
        } else {
            let mode = self.fan.customMode ?? self.fan.mode
            self.modeButtons?.setMode(mode, notify: false)
            // Display the saved target; only the coordinator may restore it.
            self.toggleControlView(!mode.isAutomatic, applySpeed: false)
        }
    }

    @objc private func earlyCoolingStopped(_ notification: Notification) {
        guard notification.userInfo?["id"] as? Int == self.fan.id else { return }
        self.cancelPendingFanChanges()
        Store.shared.set(key: "fan_\(self.fan.id)_earlyCooling", value: false)
        self.fan.mode = .automatic
        self.fan.customMode = .automatic
        self.modeButtons?.setMode(.automatic, notify: false)
        self.toggleControlView(false)
        self.updateCoolingBadge()
    }

    @objc private func earlyCoolingStatusChanged(_ notification: Notification) {
        guard notification.userInfo?["id"] as? Int == self.fan.id else { return }
        self.updateCoolingBadge()
        // A pause changes hardware availability, not the user's selected policy.
        // The coordinator owns every recovery write; this view only presents it.
        if self.effectiveCooling {
            self.modeButtons?.setEarlyCooling(notify: false)
            self.toggleControlView(false)
        }
    }
    
    private func control() -> NSView {
        let view: NSStackView = NSStackView(frame: NSRect(x: 0, y: 0, width: self.frame.width, height: 40))
        view.heightAnchor.constraint(equalToConstant: view.bounds.height).isActive = true
        view.widthAnchor.constraint(equalToConstant: self.frame.width).isActive = true
        view.identifier = NSUserInterfaceItemIdentifier(rawValue: "control")
        
        view.orientation = .vertical
        view.distribution = .fill
        view.edgeInsets = NSEdgeInsets(top: 0, left: Constants.Popup.margins/2, bottom: Constants.Popup.margins/2, right: Constants.Popup.margins/2)
        
        let slider: NSSlider = NSSlider()
        let displayedSpeed = self.manualDisplaySpeed
        slider.minValue = self.fan.minSpeed
        slider.maxValue = self.fan.maxSpeed
        slider.doubleValue = displayedSpeed
        slider.isContinuous = true
        slider.action = #selector(self.sliderCallback)
        slider.target = self
        
        let levels: NSStackView = NSStackView()
        levels.heightAnchor.constraint(equalToConstant: 16).isActive = true
        levels.orientation = .horizontal
        levels.distribution = .fill
        
        let minBtn: NSButtonWithPadding = NSButtonWithPadding()
        minBtn.horizontalPadding = 4
        minBtn.title = self.formattedRPM(self.fan.minSpeed).replacingOccurrences(of: " RPM", with: "")
        minBtn.toolTip = "\(localizedString("Min")): \(self.formattedRPM(self.fan.minSpeed))"
        minBtn.setButtonType(.toggle)
        minBtn.isBordered = false
        minBtn.target = self
        minBtn.state = .off
        minBtn.action = #selector(self.setMin)
        minBtn.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        minBtn.wantsLayer = true
        minBtn.layer?.cornerRadius = Constants.Popup.radius
        minBtn.font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        minBtn.contentTintColor = .secondaryLabelColor
        
        let valueField: NSTextField = TextView()
        valueField.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        valueField.textColor = .secondaryLabelColor
        valueField.alignment = .center
        valueField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        valueField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        valueField.stringValue = "\(localizedString("Target")) \(self.formattedRPM(displayedSpeed))"
        valueField.toolTip = localizedString("Requested speed; current measured speed is shown above")
        
        let maxBtn: NSButtonWithPadding = NSButtonWithPadding()
        maxBtn.horizontalPadding = 4
        maxBtn.title = self.formattedRPM(self.fan.maxSpeed).replacingOccurrences(of: " RPM", with: "")
        maxBtn.toolTip = "\(localizedString("Max")): \(self.formattedRPM(self.fan.maxSpeed))"
        maxBtn.setButtonType(.toggle)
        maxBtn.isBordered = false
        maxBtn.target = self
        maxBtn.state = .off
        maxBtn.wantsLayer = true
        maxBtn.action = #selector(self.setMax)
        maxBtn.layer?.cornerRadius = Constants.Popup.radius
        maxBtn.font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        maxBtn.contentTintColor = .secondaryLabelColor
        maxBtn.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        
        levels.addArrangedSubview(minBtn)
        levels.addArrangedSubview(valueField)
        levels.addArrangedSubview(maxBtn)
        
        view.addArrangedSubview(slider)
        view.addArrangedSubview(levels)
        
        levels.widthAnchor.constraint(equalTo: view.widthAnchor, constant: -Constants.Popup.margins).isActive = true
        
        self.slider = slider
        self.sliderValueField = valueField
        self.minBtn = minBtn
        self.maxBtn = maxBtn
        
        return view
    }
    
    private func toggleControlView(_ state: Bool, applySpeed: Bool = true) {
        guard let view = self.controlView else {
            return
        }
        
        if state {
            let speed = applySpeed ? self.speed : min(max(Double(self.fan.customSpeed ?? Int(self.fan.value)), self.fan.minSpeed), self.fan.maxSpeed)
            self.slider?.doubleValue = speed
            self.sliderValueField?.stringValue = "\(localizedString("Target")) \(self.formattedRPM(speed))"
            if applySpeed {
                self.setSpeed(value: Int(speed), then: { [weak self] in
                    self?.sliderValueField?.textColor = .systemBlue
                })
            }
            self.addArrangedSubview(view)
        } else {
            self.sliderValueField?.stringValue = ""
            self.sliderValueField?.textColor = .secondaryLabelColor
            self.minBtn?.state = .off
            self.maxBtn?.state = .off
            view.removeFromSuperview()
        }
        
        self.keepHistoryLast()
        let h = self.arrangedSubviews.map({ $0.bounds.height }).reduce(0, +)
        self.setFrameSize(NSSize(width: self.frame.width, height: h + self.horizontalMargin))
        self.sizeCallback()
    }
    
    private func cancelPendingFanChanges() {
        self.debouncer?.cancel()
        self.debouncer = nil
        self.wakeRestore?.cancel()
        self.wakeRestore = nil
        self.resetModeAfterSleep = false
    }

    private func setSpeed(value: Int, then: @escaping () -> Void = {}) {
        self.sliderValueField?.stringValue = "\(localizedString("Target")) \(self.formattedRPM(Double(value)))"
        self.sliderValueField?.textColor = .secondaryLabelColor
        self.fan.customSpeed = value
        
        self.debouncer?.cancel()
        
        let task = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.debouncer = nil
            // Submit on the main queue so later mode changes cannot be overtaken.
            SMCHelper.shared.setFanSpeed(self.fan.id, speed: value)
            then()
        }
        
        self.debouncer = task
        DispatchQueue.main.asyncAfter(deadline: DispatchTime.now() + 0.3, execute: task)
    }
    
    @objc private func sliderCallback(_ sender: NSSlider) {
        self.beginUserPolicyChange(mode: "forced")
        self.cancelPendingFanChanges()
        var value = sender.doubleValue
        if value > self.fan.maxSpeed {
            value = self.fan.maxSpeed
        } else if value < self.fan.minSpeed {
            value = self.fan.minSpeed
        }
        
        self.minBtn?.state = .off
        self.maxBtn?.state = .off
        
        self.setSpeed(value: Int(value), then: { [weak self] in
            self?.slider?.intValue = Int32(value)
            self?.sliderValueField?.textColor = .systemBlue
        })
        
        if sender.tag != 4 {
            if self.fan.minSpeed != 0 && self.fan.maxSpeed != 0 && self.fan.maxSpeed != self.fan.minSpeed {
                let percentage = Int((100*(value-self.fan.minSpeed))/(self.fan.maxSpeed - self.fan.minSpeed))
                NotificationCenter.default.post(name: .syncFansControl, object: nil, userInfo: ["percentage": percentage])
            } else {
                NotificationCenter.default.post(name: .syncFansControl, object: nil, userInfo: ["speed": Int(value)])
            }
        }
    }
    
    @objc func setMin() {
        self.beginUserPolicyChange(mode: "forced")
        self.cancelPendingFanChanges()
        self.slider?.doubleValue = self.fan.minSpeed
        self.maxBtn?.state = .off
        self.setSpeed(value: Int(self.fan.minSpeed))
        NotificationCenter.default.post(name: .syncFansControl, object: nil, userInfo: ["speed": Int(self.fan.minSpeed)])
    }
    
    @objc func setMax() {
        self.beginUserPolicyChange(mode: "forced")
        self.cancelPendingFanChanges()
        self.slider?.doubleValue = self.fan.maxSpeed
        self.minBtn?.state = .off
        self.setSpeed(value: Int(self.fan.maxSpeed))
        NotificationCenter.default.post(name: .syncFansControl, object: nil, userInfo: ["speed": Int(self.fan.maxSpeed)])
    }
    
    private func resetFixedFanPolicy() {
        self.cancelPendingFanChanges()
        self.willSleepMode = nil
        self.willSleepSpeed = nil
        self.fan.mode = .automatic
        self.fan.customMode = .automatic
        self.modeButtons?.setMode(.automatic, notify: false)
        self.toggleControlView(false)
        if self.audioCoolingActive { self.modeButtons?.setEarlyCooling(notify: false) }
    }

    @objc private func fixedFanReset(_ notification: Notification) {
        guard notification.userInfo?["id"] as? Int == self.fan.id, !self.earlyCooling else { return }
        // The coordinator sends the hardware request after synchronous delivery.
        self.resetFixedFanPolicy()
    }

    @objc private func wakeListener() {
        self.cancelPendingFanChanges()
        self.willSleepMode = nil
        self.willSleepSpeed = nil
        // Fixed targets never resume automatically. The Cooler coordinator
        // independently resumes its retained selection from fresh readings.
    }

    @objc private func sleepListener() {
        self.cancelPendingFanChanges()
        guard !self.earlyCooling else { return }
        let mode = self.fan.customMode ?? self.fan.mode
        guard !mode.isAutomatic else { return }
        self.resetFixedFanPolicy()
        // Always attempt a fresh helper connection. The tracked restoration
        // releases the global override only when no physical fan needs it.
        SMCHelper.shared.stopEarlyCooling(self.fan.id, restoreAutomatic: true)
    }
    
    @objc private func syncFanSpeed(_ notification: Notification) {
        guard self.syncState, self.controlState, self.helperInstalled, !self.effectiveCooling else { return }
        var speed = notification.userInfo?["speed"] as? Int
        if let percentage = notification.userInfo?["percentage"] as? Int {
            speed = ((Int(self.fan.maxSpeed - self.fan.minSpeed)*percentage)/100) + Int(self.fan.minSpeed)
        }
        
        guard let speed, self.fan.customSpeed != speed else { return }
        
        let slider = NSSlider()
        slider.tag = 4
        slider.maxValue = 30000
        slider.intValue = Int32(speed)
        
        self.sliderCallback(slider)
    }
    
    public func update(_ value: Fan) {
        DispatchQueue.main.async(execute: {
            if (self.window?.isVisible ?? false) || !self.ready {
                self.fan.value = value.value
                
                self.valueField?.stringValue = self.formattedRPM(value.value)
                self.percentageField?.stringValue = self.formattedPercentage(value)
                
                if self.effectiveCooling {
                    self.modeButtons?.setEarlyCooling(notify: false)
                } else if self.resetModeAfterSleep && !value.mode.isAutomatic {
                    self.fan.mode = .forced
                    self.fan.customMode = .forced
                    self.modeButtons?.setMode(.forced, notify: false)
                    self.toggleControlView(true, applySpeed: false)
                    self.resetModeAfterSleep = false
                }
                
                self.ready = true
            }
        })
    }
    
    @objc private func installHelper() {
        SMCHelper.shared.install { [weak self] state in
            DispatchQueue.main.async {
                switch state {
                case .enabled:
                    NotificationCenter.default.post(name: .fanHelperState, object: nil, userInfo: ["state": true])
                case .requiresApproval:
                    self?.showApprovalPending()
                case .failed:
                    self?.showInstallFailed()
                    NotificationCenter.default.post(name: .fanHelperState, object: nil, userInfo: ["state": false])
                }
            }
        }
    }
    
    @objc private func openLoginItems() {
        SMCHelper.shared.openLoginItems()
    }
    
    private func showApprovalPending() {
        self.helperButton?.title = localizedString("Approve in System Settings ▸ Login Items")
        self.helperButton?.action = #selector(self.openLoginItems)
        
        self.startApprovalPolling()
        
        let alert = NSAlert()
        alert.messageText = localizedString("Fan helper needs your approval")
        alert.informativeText = localizedString("To control the fans, enable Stats in System Settings ▸ Login Items.")
        alert.addButton(withTitle: localizedString("Open Login Items"))
        alert.addButton(withTitle: localizedString("Cancel"))
        
        if alert.runModal() == .alertFirstButtonReturn {
            SMCHelper.shared.openLoginItems()
        }
    }
    
    private func showInstallFailed() {
        let alert = NSAlert()
        alert.messageText = localizedString("Could not enable the fan helper")
        #if STATS_LOCAL_ADMIN_HELPER
        alert.informativeText = "Reinstall the local Stats repair package, then reopen Stats. Administrator approval is required to install the fan helper."
        alert.addButton(withTitle: localizedString("OK"))
        alert.runModal()
        return
        #else
        alert.informativeText = localizedString("Open System Settings ▸ Login Items, make sure Stats is allowed in the background, then try again.")
        alert.addButton(withTitle: localizedString("Open Login Items"))
        alert.addButton(withTitle: localizedString("Cancel"))
        
        if alert.runModal() == .alertFirstButtonReturn {
            SMCHelper.shared.openLoginItems()
        }
        #endif
    }
    
    private func startApprovalPolling() {
        self.approvalPollTimer?.invalidate()
        var elapsed: TimeInterval = 0
        self.approvalPollTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] timer in
            elapsed += 2
            if SMCHelper.shared.isInstalled {
                timer.invalidate()
                self?.approvalPollTimer = nil
                DispatchQueue.main.async {
                    self?.helperButton?.title = localizedString("Install fan helper")
                    self?.helperButton?.action = #selector(FanView.installHelper)
                    self?.setupControls(true)
                }
            } else if elapsed >= 60 {
                timer.invalidate()
                self?.approvalPollTimer = nil
            }
        }
    }
    
    private func setupControls(_ isInstalled: Bool? = nil) {
        let helperState = isInstalled ?? SMCHelper.shared.isInstalled
        self.helperInstalled = helperState
        self.actionsButton?.isHidden = !self.controlState || !helperState || self.fan.maxSpeed == self.fan.minSpeed
        if !self.controlState || !helperState {
            self.cancelPendingFanChanges()
            if !self.controlState && self.earlyCooling {
                self.stopEarlyCooling(nextMode: "automatic")
                self.fan.mode = .automatic
                self.fan.customMode = .automatic
                self.modeButtons?.setMode(.automatic, notify: false)
            }
        }
        
        if !self.controlState {
            self.helperView?.removeFromSuperview()
            self.controlView?.removeFromSuperview()
            self.buttonsView?.removeFromSuperview()
        } else {
            if helperState {
                self.helperView?.removeFromSuperview()
                if self.fan.maxSpeed != self.fan.minSpeed, let v = self.buttonsView {
                    self.addArrangedSubview(v)
                }
                if self.effectiveCooling {
                    self.controlView?.removeFromSuperview()
                    self.modeButtons?.setEarlyCooling(notify: false)
                } else if self.fan.mode == .forced, let v = self.controlView {
                    self.addArrangedSubview(v)
                }
            } else {
                self.buttonsView?.removeFromSuperview()
                self.controlView?.removeFromSuperview()
                if let v = self.helperView {
                    self.addArrangedSubview(v)
                }
            }
        }

        self.updateCoolingBadge()
        
        self.keepHistoryLast()
        let h = self.arrangedSubviews.map({ $0.bounds.height }).reduce(0, +)
        self.setFrameSize(NSSize(width: self.frame.width, height: h + self.horizontalMargin))
        self.sizeCallback()
    }
    
    @objc private func changeHelperState(_ notification: Notification) {
        guard let state = notification.userInfo?["state"] as? Bool else { return }
        self.setupControls(state)
    }
    
    @objc private func recheckHelperState() {
        guard SMCHelper.shared.isInstalled != self.helperInstalled else { return }
        self.setupControls()
    }
    
    @objc private func controlCallback(_ notification: Notification) {
        guard let state = notification.userInfo?["state"] as? Bool else { return }
        self.controlState = state
        self.setupControls()
    }
}

private class ModeButtons: NSStackView {
    public var callback: (FanMode) -> Void = {_ in }
    public var turbo: () -> Void = {}
    public var off: () -> Void = {}
    public var earlyCooling: () -> Void = {}
    public var history: () -> Void = {}
    public var historyIsVisible: () -> Bool = { false }
    
    private var fansSyncState: Bool { Store.shared.bool(key: "Sensors_fansSync", defaultValue: false) }
    
    private var modes: ModeSwitch
    
    private var offBtn: NSButton
    private var turboBtn: NSButton
    
    public init(frame: NSRect, mode: FanMode) {
        self.modes = .init(mode)
        
        self.offBtn = NSButton(image: iconFromSymbol(name: "nosign", scale: .medium), target: nil, action: #selector(offMode))
        self.turboBtn = NSButton(image: iconFromSymbol(name: "snowflake", scale: .large), target: nil, action: #selector(turboMode))
        
        super.init(frame: frame)
        
        self.orientation = .horizontal
        self.alignment = .centerY
        self.distribution = .fillProportionally
        self.spacing = 0
        self.wantsLayer = true
        self.layer?.cornerRadius = Constants.Popup.radius
        self.edgeInsets = .init(top: 0, left: 0, bottom: 0, right: 0)
        
        self.modes.autoCallback = { [weak self] in
            if let self {
                self.offBtn.state = .off
                self.turboBtn.state = .off
                self.callback(.automatic)
            }
            NotificationCenter.default.post(name: .syncFansControl, object: nil, userInfo: ["mode": "automatic"])
            NotificationCenter.default.post(name: .checkFanModes, object: nil)
        }
        self.modes.manualCallback = { [weak self] in
            if let self {
                self.offBtn.state = .off
                self.turboBtn.state = .off
                self.callback(.forced)
            }
            NotificationCenter.default.post(name: .syncFansControl, object: nil, userInfo: ["mode": "forced"])
        }
        self.modes.earlyCoolingCallback = { [weak self] in
            self?.setEarlyCooling()
            NotificationCenter.default.post(name: .syncFansControl, object: nil, userInfo: ["mode": "earlyCooling"])
        }
        
        self.offBtn.setButtonType(.toggle)
        self.offBtn.isBordered = false
        self.offBtn.target = self
        
        self.turboBtn.setButtonType(.toggle)
        self.turboBtn.isBordered = false
        self.turboBtn.target = self
        
        self.addArrangedSubview(modes)
        
        NSLayoutConstraint.activate([
            self.modes.heightAnchor.constraint(equalTo: self.heightAnchor)
        ])
        
        NotificationCenter.default.addObserver(self, selector: #selector(syncFanMode), name: .syncFansControl, object: nil)
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    deinit {
        NotificationCenter.default.removeObserver(self)
    }
    
    override func updateLayer() {
        self.layer?.backgroundColor = NSColor.clear.cgColor
    }

    public func showActions(from sender: NSView) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let maximum = NSMenuItem(title: localizedString("Maximum speed"), action: #selector(self.maximumMenuAction), keyEquivalent: "")
        maximum.target = self
        maximum.state = self.turboBtn.state
        menu.addItem(maximum)
        menu.addItem(.separator())
        let off = NSMenuItem(title: localizedString("Turn fan off…"), action: #selector(self.offMenuAction), keyEquivalent: "")
        off.target = self
        off.state = self.offBtn.state
        menu.addItem(off)
        menu.addItem(.separator())
        let history = NSMenuItem(title: self.historyIsVisible() ? "Hide speed history" : "Show speed history", action: #selector(self.historyMenuAction), keyEquivalent: "")
        history.target = self
        menu.addItem(history)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.minY - 4), in: sender)
    }

    @objc private func historyMenuAction(_ sender: NSMenuItem) { self.history() }

    @objc private func maximumMenuAction(_ sender: NSMenuItem) {
        let button = NSButton()
        button.state = .on
        self.turboMode(button)
    }

    @objc private func offMenuAction(_ sender: NSMenuItem) {
        let button = NSButton()
        button.state = .on
        self.offMode(button)
    }
    
    @objc private func offMode(_ sender: NSButton) {
        if sender.state.rawValue == 0 {
            self.offBtn.state = .on
            return
        }
        
        if !Store.shared.bool(key: "Sensors_turnOffFanAlert", defaultValue: false) {
            let alert = NSAlert()
            alert.messageText = localizedString("Turn off fan")
            alert.informativeText = localizedString("You are going to turn off the fan. This is not recommended action that can damage your mac, are you sure you want to do that?")
            alert.showsSuppressionButton = true
            alert.addButton(withTitle: localizedString("Turn off"))
            alert.addButton(withTitle: localizedString("Cancel"))
            
            if alert.runModal() == .alertFirstButtonReturn {
                if let suppressionButton = alert.suppressionButton, suppressionButton.state == .on {
                    Store.shared.set(key: "Sensors_turnOffFanAlert", value: true)
                }
                self.toggleOffMode(sender)
            } else {
                self.offBtn.state = .off
            }
        } else {
            self.toggleOffMode(sender)
        }
    }
    
    private func toggleOffMode(_ sender: NSButton) {
        self.modes.change()
        self.offBtn.state = .on
        self.turboBtn.state = .off
        self.off()
        
        if sender.tag != 4 {
            NotificationCenter.default.post(name: .syncFansControl, object: nil, userInfo: ["mode": "off"])
        }
    }
    
    @objc private func turboMode(_ sender: NSButton) {
        if sender.state.rawValue == 0 {
            self.turboBtn.state = .on
            return
        }
        
        self.modes.change()
        self.offBtn.state = .off
        self.turboBtn.state = .on
        self.turbo()
        
        if sender.tag != 4 {
            NotificationCenter.default.post(name: .syncFansControl, object: nil, userInfo: ["mode": "turbo"])
        }
    }
    
    @objc private func syncFanMode(_ notification: Notification) {
        guard let mode = notification.userInfo?["mode"] as? String, self.fansSyncState else {
            return
        }
        
        if mode == "automatic" {
            self.setMode(.automatic)
        } else if mode == "forced" {
            self.setMode(.forced)
        } else if mode == "earlyCooling" {
            self.setEarlyCooling()
        } else if mode == "off" {
            let btn = NSButton()
            btn.state = .on
            btn.tag = 4
            self.offMode(btn)
        } else if mode == "turbo" {
            let btn = NSButton()
            btn.state = .on
            btn.tag = 4
            self.turboMode(btn)
        }
    }
    
    public func setMode(_ mode: FanMode, notify: Bool = true) {
        if mode.isAutomatic {
            self.modes.change(auto: true)
            self.offBtn.state = .off
            self.turboBtn.state = .off
            if notify { self.callback(.automatic) }
        } else if mode == .forced {
            self.modes.change(manual: true)
            self.offBtn.state = .off
            self.turboBtn.state = .off
            if notify { self.callback(.forced) }
        }
    }

    public func setEarlyCooling(notify: Bool = true) {
        self.modes.change(earlyCooling: true)
        self.offBtn.state = .off
        self.turboBtn.state = .off
        if notify { self.earlyCooling() }
    }
}

// Borderless toggle cells draw their own pressed/selected treatment over a
// layer background. Drawing the complete segment ourselves keeps a saved mode
// equally visible in every fan row, including an inactive menu-bar panel.
private final class FanModeButton: NSButton {
    override var state: NSControl.StateValue {
        didSet { self.needsDisplay = true }
    }

    override func accessibilityValue() -> Any? {
        NSNumber(value: self.state == .on)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        self.needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let dark = self.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let selected = self.state == .on
        let highContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        let rect = self.bounds.insetBy(dx: 0.5, dy: 0.5)
        let background = NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4)
        if selected {
            (dark ? NSColor(white: 0.46, alpha: 1) : NSColor.white).setFill()
            background.fill()
            NSColor(white: dark ? 1 : 0, alpha: highContrast ? 0.65 : (dark ? 0.18 : 0.16)).setStroke()
            background.lineWidth = 1
            background.stroke()
        } else if self.isHighlighted {
            NSColor.labelColor.withAlphaComponent(0.08).setFill()
            background.fill()
        }

        let foreground: NSColor = selected ? (dark ? .white : NSColor(white: 0.12, alpha: 1)) : .secondaryLabelColor
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: selected ? .semibold : .medium),
            .foregroundColor: foreground
        ]
        let title = NSAttributedString(string: self.title, attributes: attributes)
        let titleSize = title.size()
        let checkWidth: CGFloat = selected ? 13 : 0
        let startX = max(4, (self.bounds.width - titleSize.width - checkWidth) / 2)
        if selected {
            let check = NSBezierPath()
            let direction: CGFloat = self.isFlipped ? 1 : -1
            check.move(to: NSPoint(x: startX, y: self.bounds.midY))
            check.line(to: NSPoint(x: startX + 2.5, y: self.bounds.midY + 2.5 * direction))
            check.line(to: NSPoint(x: startX + 7, y: self.bounds.midY - 2.5 * direction))
            check.lineCapStyle = .round
            check.lineJoinStyle = .round
            check.lineWidth = 1.35
            foreground.setStroke()
            check.stroke()
        }
        title.draw(at: NSPoint(x: startX + checkWidth, y: (self.bounds.height - titleSize.height) / 2))
        if self.window?.firstResponder === self {
            NSColor.keyboardFocusIndicatorColor.setStroke()
            let focus = NSBezierPath(roundedRect: self.bounds.insetBy(dx: 1, dy: 1), xRadius: 4, yRadius: 4)
            focus.lineWidth = 2
            focus.stroke()
        }
    }
}

private class ModeSwitch: NSStackView {
    public var autoCallback: (() -> Void)?
    public var manualCallback: (() -> Void)?
    public var earlyCoolingCallback: (() -> Void)?

    private var autoBtn = FanModeButton(title: localizedString("Automatic"), target: nil, action: #selector(autoMode))
    private var manualBtn = FanModeButton(title: localizedString("Manual"), target: nil, action: #selector(manualMode))
    private var earlyCoolingBtn: FanModeButton = {
        let button = FanModeButton(title: localizedString("Cooler"), target: nil, action: #selector(earlyCoolingMode))
        button.toolTip = localizedString("Start cooling sooner as temperatures rise")
        return button
    }()

    init(_ mode: FanMode) {
        super.init(frame: .zero)
        self.orientation = .horizontal
        self.alignment = .centerY
        self.distribution = .fillEqually
        self.wantsLayer = true
        self.spacing = 2
        self.edgeInsets = .init(top: 2, left: 2, bottom: 2, right: 2)

        for button in [self.autoBtn, self.earlyCoolingBtn, self.manualBtn] {
            button.setButtonType(.toggle)
            button.isBordered = false
            button.target = self
            button.setAccessibilityElement(true)
            button.setAccessibilityRole(.radioButton)
            button.setAccessibilityLabel(button.title)
            self.addArrangedSubview(button)
            button.heightAnchor.constraint(equalTo: self.heightAnchor, constant: -4).isActive = true
        }
        self.change(auto: mode.isAutomatic, manual: mode == .forced)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        self.needsDisplay = true
        self.refreshSelectionAppearance()
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.labelColor.withAlphaComponent(0.07).setFill()
        NSBezierPath(roundedRect: self.bounds, xRadius: 6, yRadius: 6).fill()
    }

    private func refreshSelectionAppearance() {
        for button in [self.autoBtn, self.manualBtn, self.earlyCoolingBtn] {
            button.needsDisplay = true
        }
    }

    public func change(auto: Bool = false, manual: Bool = false, earlyCooling: Bool = false) {
        self.autoBtn.state = auto ? .on : .off
        self.manualBtn.state = manual ? .on : .off
        self.earlyCoolingBtn.state = earlyCooling ? .on : .off
        self.refreshSelectionAppearance()
    }

    @objc private func autoMode() {
        self.change(auto: true)
        self.autoCallback?()
    }

    @objc private func manualMode() {
        self.change(manual: true)
        self.manualCallback?()
    }

    @objc private func earlyCoolingMode() {
        self.change(earlyCooling: true)
        self.earlyCoolingCallback?()
    }
}
#endif
