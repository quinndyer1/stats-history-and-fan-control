//
//  main.swift
//  Sensors
//
//  Created by Serhiy Mytrovtsiy on 17/06/2020.
//  Using Swift 5.0.
//  Running on macOS 10.15.
//
//  Copyright © 2020 Serhiy Mytrovtsiy. All rights reserved.
//

import Cocoa
import Kit

public class Sensors: Module {
    private var sensorsReader: SensorsReader?
    private let popupView: Popup
    private let settingsView: Settings
    private let portalView: Portal
    private let notificationsView: Notifications
    #if !STATS_HISTORY_ONLY
    private var earlyCooling: EarlyCoolingController?
    private var thermalGuard: NativeThermalGuard?
    private var voiceboxCooling: VoiceboxCoolingMonitor?
    #endif

    private var fanValueState: FanValue {
        FanValue(rawValue: Store.shared.string(key: "\(self.config.name)_fanValue", defaultValue: "percentage")) ?? .percentage
    }
    
    private var selectedSensor: String
    
    public init() {
        self.settingsView = Settings(.sensors)
        self.popupView = Popup()
        self.portalView = Portal(.sensors)
        self.notificationsView = Notifications(.sensors)
        self.selectedSensor = Store.shared.string(key: "\(ModuleType.sensors.stringValue)_sensor", defaultValue: "Average System Total")
        
        super.init(
            moduleType: .sensors,
            popup: self.popupView,
            settings: self.settingsView,
            portal: self.portalView,
            notifications: self.notificationsView
        )
        guard self.available else { return }
        
        self.sensorsReader = SensorsReader { [weak self] value in
            self?.usageCallback(value)
        }
        
        #if !STATS_HISTORY_ONLY
        EarlyCoolingController.recoverAudioRenderingBeforeSetup(sensors: self.sensorsReader?.list.sensors ?? [])
        #endif

        self.settingsView.setList(self.sensorsReader?.list.sensors)
        self.popupView.setup(self.sensorsReader?.list.sensors)
        self.portalView.setup(self.sensorsReader?.list.sensors)
        self.notificationsView.setup(self.sensorsReader?.list.sensors)
        
        self.settingsView.callback = { [weak self] in
            self?.sensorsReader?.read()
        }
        self.settingsView.setInterval = { [weak self] value in
            self?.sensorsReader?.setInterval(value)
        }
        self.settingsView.HIDcallback = { [weak self] in
            DispatchQueue.global(qos: .background).async {
                self?.sensorsReader?.HIDCallback()
                DispatchQueue.main.async {
                    self?.popupView.setup(self?.sensorsReader?.list.sensors)
                    self?.portalView.setup(self?.sensorsReader?.list.sensors)
                    self?.settingsView.setList(self?.sensorsReader?.list.sensors)
                    self?.notificationsView.setup(self?.sensorsReader?.list.sensors)
                }
            }
        }
        self.settingsView.unknownCallback = { [weak self] in
            DispatchQueue.global(qos: .background).async {
                self?.sensorsReader?.unknownCallback()
                DispatchQueue.main.async {
                    self?.popupView.setup(self?.sensorsReader?.list.sensors)
                    self?.portalView.setup(self?.sensorsReader?.list.sensors)
                    self?.settingsView.setList(self?.sensorsReader?.list.sensors)
                    self?.notificationsView.setup(self?.sensorsReader?.list.sensors)
                }
            }
        }
        self.selectedSensor = Store.shared.string(key: "\(ModuleType.sensors.stringValue)_sensor", defaultValue: self.selectedSensor)
        self.settingsView.selectedHandler = { [weak self] value in
            self?.selectedSensor = value
            self?.sensorsReader?.read()
        }
        
        self.setReaders([self.sensorsReader])
        #if !STATS_HISTORY_ONLY
        self.earlyCooling = EarlyCoolingController(
            sensors: { [weak self] in self?.sensorsReader?.list.sensors ?? [] },
            moduleEnabled: { [weak self] in self?.enabled == true }
        )
        self.voiceboxCooling = VoiceboxCoolingMonitor { [weak self] active, restoreFixed in
            self?.earlyCooling?.setAudioRendering(active, restoreFixed: restoreFixed)
        }
        self.earlyCooling?.audioActivityPoll = { [weak self] in self?.voiceboxCooling?.tick() }
        self.settingsView.voiceboxSettingsChanged = { [weak self] in self?.voiceboxCooling?.settingsDidChange() }
        self.thermalGuard = NativeThermalGuard(sensors: { [weak self] in
            guard let snapshot = self?.sensorsReader?.list.observedSnapshot else { return [] }
            let now = Date()
            let freshnessLimit = TimeInterval(max(15, Store.shared.int(key: "Sensors_updateInterval", defaultValue: 3) * 3))
            return snapshot.sensors
                .compactMap { sensor -> (name: String, celsius: Double)? in
                    guard sensor.type == .temperature, !sensor.isComputed, sensor.value.isFinite,
                          let observedAt = snapshot.observations[sensor.key],
                          (0...freshnessLimit).contains(now.timeIntervalSince(observedAt)) else { return nil }
                    return (sensor.name, sensor.value)
                }
                .sorted { $0.celsius > $1.celsius }
        })
        self.settingsView.heatSettingsChanged = { [weak self] in self?.thermalGuard?.settingsDidChange() }
        self.settingsView.configureHeatProtection = { [weak self] in
            self?.thermalGuard?.preparePermissions(includeMail: Store.shared.bool(key: NativeThermalGuard.emailEnabledKey, defaultValue: false)) { [weak self] message in
                self?.settingsView.showHeatStatus(message)
            }
        }
        self.settingsView.sendHeatTestEmail = { [weak self] in
            self?.thermalGuard?.sendTestEmail { [weak self] message in self?.settingsView.showHeatStatus(message) }
        }
        #endif
    }
    
    #if !STATS_HISTORY_ONLY
    public override func willTerminate() {
        self.voiceboxCooling?.shutdown()
        self.thermalGuard?.shutdown()
        self.earlyCooling?.shutdown()
        guard let reader = self.sensorsReader else { return }
        
        reader.list.sensors.filter({ $0 is Fan }).forEach { (s: Sensor_p) in
            if var f = s as? Fan, !f.isComputed {
                if !(f.customMode ?? f.mode).isAutomatic {
                    NotificationCenter.default.post(name: Notification.Name("StatsFixedFanReset"), object: nil,
                                                    userInfo: ["id": f.id])
                    f.customMode = .automatic
                    SMCHelper.shared.stopEarlyCooling(f.id, restoreAutomatic: true)
                }
            }
        }
    }
    #endif

    private func usageCallback(_ raw: Sensors_List?) {
        guard let value = raw, self.enabled else { return }
        
        let observation = value.observedSnapshot
        self.popupView.usageCallback(observation.sensors, observations: observation.observations)
        self.portalView.usageCallback(observation.sensors, observations: observation.observations)
        self.notificationsView.usageCallback(observation.sensors)
        
        let activeWidgets = self.menuBar.widgets.filter{ $0.isActive }
        self.sensorsReader?.sleepMode(state: activeWidgets.contains(where: {$0.item is Label}) && activeWidgets.count == 1)
        
        activeWidgets.forEach { (w: SWidget) in
            switch w.item {
            case let widget as Mini:
                if let active = value.sensors.first(where: { $0.key == self.selectedSensor }) {
                    var value: Double = active.localValue/100
                    var unit: String = active.miniUnit
                    if let fan = active as? Fan, self.fanValueState == .percentage {
                        value = Double(fan.percentage)/100
                        unit = "%"
                    }
                    if value > 999 {
                        unit = ""
                    }
                    widget.setValue(value)
                    widget.setSuffix(unit)
                }
            case let widget as StackWidget:
                var list: [Stack_t] = []
                
                value.sensors.forEach { (s: Sensor_p) in
                    if s.state {
                        var value = s.formattedMiniValue
                        if let f = s as? Fan {
                            if self.fanValueState == .percentage {
                                value = "\(f.percentage)%"
                            }
                        }
                        list.append(Stack_t(key: s.key, value: value))
                    }
                }
                
                widget.setValues(list)
            case let widget as BarChart:
                var flatList: [[ColorValue]] = []
                value.sensors.filter{ $0 is Fan }.forEach { (s: Sensor_p) in
                    if s.state, let f = s as? Fan {
                        flatList.append([ColorValue(Double(f.percentage) / 100)])
                    }
                }
                widget.setValue(flatList)
            case let widget as IconWidget:
                widget.setValue(value.sensors.contains(where: { $0 is Fan && !$0.isComputed && $0.value > 0 }))
            default: break
            }
        }
    }
}

