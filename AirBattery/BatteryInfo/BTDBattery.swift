//
//  BTDBattery.swift
//  AirBattery
//
//  Created by apple on 2024/6/23.
//

import SwiftUI
import Foundation
import IOBluetooth

class BTDBattery {
    enum LogScanTrigger {
        case bootstrap
        case wake
        case connect
        case periodic
    }

    var scanTimer: Timer?
    private static let devicesLock = NSLock()
    private static var storedDevices = [String]()
    private static let logScanLock = NSLock()
    private static var isLogScanning = false
    private static var logScanQueued = false

    private struct ConnectedDeviceSnapshot {
        let name: String?
        let address: String?
    }

    private struct ParsedLogBattery {
        var device: Device
        let fromPowerSource: Bool
    }

    // Touched by the detached scan threads and read by the periodic timer.
    static var allDevices: [String] {
        get {
            devicesLock.lock()
            defer { devicesLock.unlock() }
            return storedDevices
        }
        set {
            devicesLock.lock()
            defer { devicesLock.unlock() }
            storedDevices = newValue
        }
    }

    static func rememberDevice(_ name: String) {
        devicesLock.lock()
        defer { devicesLock.unlock() }
        if let index = storedDevices.firstIndex(of: name) {
            storedDevices[index] = name
        } else {
            storedDevices.append(name)
        }
    }

    @AppStorage("readBTHID") var readBTHID = true

    func startScan() {
        let interval = TimeInterval(59 * updateInterval)
        scanTimer = Timer.scheduledTimer(timeInterval: interval, target: self, selector: #selector(scanDevices), userInfo: nil, repeats: true)
        print("ℹ️ Start scanning Bluetooth HID devices...")
        scanDevices(longScan: true)
    }

    @objc func scanDevices(longScan: Bool = false) {
        Thread.detachNewThread {
            if self.readBTHID {
                let trigger: LogScanTrigger = longScan ? .bootstrap : .periodic
                let updated = BTDBattery.scanBluetoothLogs(trigger: trigger)
                let connects = BTDBattery.getConnected()
                let names = BTDBattery.allDevices.filter({ connects.contains($0) })
                for name in names {
                    AirBatteryModel.touchDevice(name: name)
                }
                if updated {
                    AirBatteryModel.writeData()
                }
            }
        }
    }

    // IOBluetoothDevice is not thread-safe. Read it on the main thread and
    // return only value snapshots to the detached scan thread.
    private static func connectedDeviceSnapshots() -> [ConnectedDeviceSnapshot] {
        let readDevices: () -> [ConnectedDeviceSnapshot] = {
            guard let devices = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] else { return [] }
            return devices.filter({ $0.isConnected() }).map { device in
                ConnectedDeviceSnapshot(name: device.name, address: device.addressString)
            }
        }
        if Thread.isMainThread { return readDevices() }
        return DispatchQueue.main.sync { readDevices() }
    }

    static func getConnected(mac: Bool = false) -> [String] {
        let bluetoothDevices = connectedDeviceSnapshots()
        if mac {
            let devices = bluetoothDevices.map({ ($0.address ?? "").uppercased().replacingOccurrences(of: "-", with: ":") })
            return devices.filter({ $0 != "" })
        }
        return bluetoothDevices.map({ $0.name ?? "" }).filter({ $0 != "" })
    }

    @discardableResult
    static func scanBluetoothLogs(trigger: LogScanTrigger) -> Bool {
        let enabled = (ud.object(forKey: "readBTHID") as? Bool) ?? true
        guard enabled else { return false }

        logScanLock.lock()
        if isLogScanning {
            logScanQueued = true
            logScanLock.unlock()
            return false
        }
        isLogScanning = true
        logScanLock.unlock()

        var anyUpdated = false
        while true {
            if performBluetoothLogScan(trigger: trigger) {
                anyUpdated = true
            }
            logScanLock.lock()
            if logScanQueued {
                logScanQueued = false
                logScanLock.unlock()
                continue
            }
            isLogScanning = false
            logScanLock.unlock()
            break
        }
        return anyUpdated
    }

    private static func performBluetoothLogScan(trigger: LogScanTrigger) -> Bool {
        let classicConnected = MagicBattery.shared.connectedNonAppleClassicDevices()
        if trigger == .periodic && classicConnected.isEmpty {
            return false
        }

        let window: String
        switch trigger {
        case .bootstrap: window = "5m"
        case .wake: window = "3m"
        case .connect, .periodic: window = "2m"
        }

        let predicate = "subsystem == \"com.apple.bluetooth\" AND ((category == \"CBPowerSource\" AND eventMessage CONTAINS \"Battery \") OR (category == \"Server.Core\" AND eventMessage CONTAINS \"Battery changed:\") OR (category == \"CBStackDeviceMonitor\" AND eventMessage CONTAINS \"Battery \"))"
        guard let output = process(
            path: "/usr/bin/nice",
            arguments: ["-n", "19", "/usr/bin/log", "show", "--style", "compact", "--last", window, "--predicate", predicate],
            timeout: 10
        ), !output.isEmpty else {
            return false
        }

        var classicByName = [String: MagicBattery.PairedDeviceSnapshot]()
        var classicByMAC = [String: MagicBattery.PairedDeviceSnapshot]()
        for snapshot in classicConnected {
            if let name = snapshot.name, !name.isEmpty {
                classicByName[name] = snapshot
            }
            if let address = snapshot.address, !address.isEmpty {
                classicByMAC[MagicBattery.normalizedMAC(address)] = snapshot
            }
        }

        let spConnected = spConnectedDevices()
        let parsed = parseBluetoothLogOutput(
            output,
            classicByName: classicByName,
            classicByMAC: classicByMAC,
            spConnectedByName: spConnected.byName,
            spConnectedByMAC: spConnected.byMAC
        )

        guard !parsed.isEmpty else { return false }
        for device in parsed {
            AirBatteryModel.updateDevice(device)
            BTDBattery.rememberDevice(device.deviceName)
        }
        return true
    }

    private static func spConnectedDevices() -> (byName: [String: (mac: String, minorType: String)], byMAC: [String: (name: String, minorType: String)]) {
        var byName = [String: (mac: String, minorType: String)]()
        var byMAC = [String: (name: String, minorType: String)]()
        guard let json = try? JSONSerialization.jsonObject(with: Data(SPBluetoothDataModel.shared.data.utf8), options: []) as? [String: Any],
              let spArray = json["SPBluetoothDataType"] as? [Any],
              let root = spArray.first as? [String: Any],
              let connected = root["device_connected"] as? [Any] else {
            return (byName, byMAC)
        }
        for item in connected {
            guard let dict = item as? [String: Any],
                  let name = dict.keys.first,
                  let info = dict[name] as? [String: Any] else { continue }
            if (info["device_vendorID"] as? String) == "0x004C" { continue }
            let mac = MagicBattery.normalizedMAC(info["device_address"] as? String ?? "")
            let minorType = info["device_minorType"] as? String ?? ""
            byName[name] = (mac: mac, minorType: minorType)
            if !mac.isEmpty {
                byMAC[mac] = (name: name, minorType: minorType)
            }
        }
        return (byName, byMAC)
    }

    private static func parseBluetoothLogOutput(
        _ output: String,
        classicByName: [String: MagicBattery.PairedDeviceSnapshot],
        classicByMAC: [String: MagicBattery.PairedDeviceSnapshot],
        spConnectedByName: [String: (mac: String, minorType: String)],
        spConnectedByMAC: [String: (name: String, minorType: String)]
    ) -> [Device] {
        var parsedByName = [String: ParsedLogBattery]()
        let now = Date().timeIntervalSince1970

        for rawLine in output.split(separator: "\n") {
            let line = String(rawLine)

            if line.contains("[com.apple.bluetooth:CBPowerSource]") {
                if line.contains("VID 0x004C") || line.contains("Releasing power source") || line.contains("CF 0x10 < Removed >") {
                    continue
                }
                guard let baseName = firstCapture("Nm '([^']+)'", in: line),
                      let battMatch = twoCaptures("Battery ([+-]?)([0-9]+)%", in: line),
                      let level = Int(battMatch.second),
                      (0...100).contains(level) else {
                    continue
                }
                let rawType = firstCapture("AcCa ([A-Za-z0-9_]+)", in: line) ?? ""
                let acID = firstCapture("AcID ([A-Za-z0-9-]+)", in: line)
                let partID = firstCapture("PaID ([A-Za-z0-9_]+)", in: line)
                let transport = firstCapture("TPT (Bluetooth LE|Bluetooth)", in: line)

                var deviceType = normalizePowerSourceType(rawType)
                let displayName: String
                switch partID {
                case "Left": displayName = baseName + " 🄻"
                case "Right": displayName = baseName + " 🅁"
                case "Case": displayName = baseName + " (Case)".local
                default: displayName = baseName
                }

                if AirBatteryModel.checkIfBlocked(name: baseName) || AirBatteryModel.checkIfBlocked(name: displayName) {
                    continue
                }

                let deviceID: String
                if transport == "Bluetooth LE" {
                    if bleBattery.isManagingBLEDevice(baseName) { continue }
                    guard let spInfo = spConnectedByName[baseName] else { continue }
                    deviceID = !spInfo.mac.isEmpty ? spInfo.mac : (acID ?? baseName)
                    if deviceType == "general_bt" && !spInfo.minorType.isEmpty {
                        deviceType = spInfo.minorType
                    }
                } else {
                    guard let snapshot = classicByName[baseName] else { continue }
                    deviceID = snapshot.address.map { MagicBattery.normalizedMAC($0) } ?? (acID ?? baseName)
                    if deviceType == "general_bt" {
                        let spType = MagicBattery.shared.getDeviceType(deviceID, "")
                        deviceType = spType.isEmpty
                            ? MagicBattery.fallbackDeviceType(major: snapshot.deviceClassMajor, minor: snapshot.deviceClassMinor)
                            : spType
                    }
                }

                let isCharging = (battMatch.first == "+") ? 1 : 0
                let device = Device(
                    deviceID: deviceID,
                    deviceType: deviceType,
                    deviceName: displayName,
                    batteryLevel: level,
                    isCharging: isCharging,
                    parentName: "",
                    lastUpdate: now
                )
                parsedByName[displayName] = ParsedLogBattery(device: device, fromPowerSource: true)
            } else if line.contains("[com.apple.bluetooth:Server.Core]") && line.contains("Battery changed:") {
                guard let rawMAC = firstCapture("device ([0-9A-Fa-f]{2}(?::[0-9A-Fa-f]{2}){5})", in: line) else {
                    continue
                }
                let mac = MagicBattery.normalizedMAC(rawMAC)
                guard let snapshot = classicByMAC[mac],
                      let name = snapshot.name,
                      !name.isEmpty else {
                    continue
                }
                if AirBatteryModel.checkIfBlocked(name: name) { continue }

                let sVal = firstCapture("S ([0-9]+)%", in: line).flatMap(Int.init) ?? 0
                let iVal = firstCapture("I ([0-9]+)%", in: line).flatMap(Int.init) ?? 0
                let cmVal = firstCapture("Cm ([0-9]+)%", in: line).flatMap(Int.init) ?? 0
                guard let level = [sVal, iVal, cmVal].first(where: { (1...100).contains($0) }) else {
                    parsedByName.removeValue(forKey: name)
                    parsedByName.removeValue(forKey: name + " 🄻")
                    parsedByName.removeValue(forKey: name + " 🅁")
                    parsedByName.removeValue(forKey: name + " (Case)".local)
                    continue
                }

                let spType = MagicBattery.shared.getDeviceType(mac, "")
                let deviceType = spType.isEmpty
                    ? MagicBattery.fallbackDeviceType(major: snapshot.deviceClassMajor, minor: snapshot.deviceClassMinor)
                    : spType
                let existing = parsedByName[name]
                let isCharging = (existing?.fromPowerSource == true && existing?.device.batteryLevel == level)
                    ? (existing?.device.isCharging ?? 0)
                    : 0
                let device = Device(
                    deviceID: mac,
                    deviceType: deviceType,
                    deviceName: name,
                    batteryLevel: level,
                    isCharging: isCharging,
                    parentName: "",
                    lastUpdate: now
                )
                parsedByName[name] = ParsedLogBattery(device: device, fromPowerSource: existing?.fromPowerSource ?? false)
            } else if line.contains("[com.apple.bluetooth:CBStackDeviceMonitor]") {
                if line.contains("VID 0x004C") || line.contains("Nm <private>") || line.contains("BDA <private>") {
                    continue
                }
                guard let name = firstCapture("Nm '([^']+)'", in: line),
                      let rawMAC = firstCapture("BDA ([0-9A-Fa-f:]+)", in: line),
                      let battMatch = twoCaptures("Battery M ([+-]?)([0-9]+)%", in: line),
                      let level = Int(battMatch.second),
                      (1...100).contains(level) else {
                    continue
                }
                let mac = MagicBattery.normalizedMAC(rawMAC)
                if AirBatteryModel.checkIfBlocked(name: name) { continue }

                var deviceType = firstCapture("DvT ([A-Za-z]+)", in: line) ?? ""
                if let snapshot = classicByMAC[mac] ?? classicByName[name] {
                    if deviceType.isEmpty {
                        let spType = MagicBattery.shared.getDeviceType(mac, "")
                        deviceType = spType.isEmpty
                            ? MagicBattery.fallbackDeviceType(major: snapshot.deviceClassMajor, minor: snapshot.deviceClassMinor)
                            : spType
                    }
                } else if let spMinorType = spConnectedByMAC[mac]?.minorType ?? spConnectedByName[name]?.minorType {
                    if bleBattery.isManagingBLEDevice(name) { continue }
                    if deviceType.isEmpty && !spMinorType.isEmpty {
                        deviceType = spMinorType
                    }
                } else {
                    continue
                }

                if deviceType.isEmpty { deviceType = "general_bt" }
                let isCharging = (battMatch.first == "+") ? 1 : 0
                let device = Device(
                    deviceID: mac,
                    deviceType: deviceType,
                    deviceName: name,
                    batteryLevel: level,
                    isCharging: isCharging,
                    parentName: "",
                    lastUpdate: now
                )
                parsedByName[name] = ParsedLogBattery(device: device, fromPowerSource: false)
            }
        }

        return parsedByName.values.map { $0.device }
    }

    private static func normalizePowerSourceType(_ raw: String) -> String {
        switch raw {
        case "Headphone", "Headphones": return "Headphones"
        case "Headset": return "Headset"
        case "Keyboard": return "Keyboard"
        case "Mouse": return "Mouse"
        case "Gamepad": return "Gamepad"
        case "Speaker": return "Speaker"
        case "Trackpad": return "Trackpad"
        case "AudioBatteryCase": return "AudioBatteryCase"
        default: return "general_bt"
        }
    }

    private static func firstCapture(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              match.numberOfRanges >= 2,
              let captureRange = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[captureRange])
    }

    private static func twoCaptures(_ pattern: String, in text: String) -> (first: String, second: String)? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              match.numberOfRanges >= 3,
              let r1 = Range(match.range(at: 1), in: text),
              let r2 = Range(match.range(at: 2), in: text) else {
            return nil
        }
        return (String(text[r1]), String(text[r2]))
    }
}
