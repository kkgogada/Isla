import AppKit
import Combine
import CoreBluetooth
import IOBluetooth

struct ConnectedDevice: Equatable {
    enum Kind: Equatable {
        case airpods
        case airpodsPro
        case airpodsMax
        case beats
        case headphones
        case speaker
        case keyboard
        case mouse
        case trackpad
        case gamepad
        case other
    }

    var address: String
    var name: String
    var kind: Kind
    var left: Int?
    var right: Int?
    var caseLevel: Int?
    var single: Int?

    /// Earbuds get a separate left and right bud in the banner.
    var hasSeparateBuds: Bool { kind == .airpods || kind == .airpodsPro || (left != nil && right != nil) }

    private static func firstAvailable(_ names: [String]) -> String {
        names.first { NSImage(systemSymbolName: $0, accessibilityDescription: nil) != nil } ?? "dot.radiowaves.left.and.right"
    }

    var symbol: String {
        switch kind {
        case .airpods: return Self.firstAvailable(["airpods"])
        case .airpodsPro: return Self.firstAvailable(["airpodspro", "airpods"])
        case .airpodsMax: return Self.firstAvailable(["airpodsmax", "headphones"])
        case .beats: return Self.firstAvailable(["beats.headphones", "headphones"])
        case .headphones: return "headphones"
        case .speaker: return Self.firstAvailable(["hifispeaker.fill", "speaker.wave.2.fill"])
        case .keyboard: return "keyboard"
        case .mouse: return Self.firstAvailable(["magicmouse.fill", "computermouse.fill", "cursorarrow"])
        case .trackpad: return Self.firstAvailable(["rectangle.and.hand.point.up.left.fill", "hand.point.up.left.fill"])
        case .gamepad: return Self.firstAvailable(["gamecontroller.fill"])
        case .other: return "dot.radiowaves.left.and.right"
        }
    }

    var leftSymbol: String {
        Self.firstAvailable(kind == .airpodsPro ? ["airpodpro.left", "airpod.left", "earbuds"] : ["airpod.left", "earbuds"])
    }

    var rightSymbol: String {
        Self.firstAvailable(kind == .airpodsPro ? ["airpodpro.right", "airpod.right", "earbuds"] : ["airpod.right", "earbuds"])
    }

    var caseSymbol: String {
        Self.firstAvailable(kind == .airpodsPro
            ? ["airpodspro.chargingcase.wireless.fill", "airpods.chargingcase.fill", "earbuds.case.fill", "battery.100"]
            : ["airpods.chargingcase.fill", "earbuds.case.fill", "battery.100"])
    }
}

/// Watches Bluetooth devices connecting to and leaving this Mac.
final class BluetoothService: NSObject, CBCentralManagerDelegate {
    let connected = PassthroughSubject<ConnectedDevice, Never>()
    let updated = PassthroughSubject<ConnectedDevice, Never>()
    let disconnected = PassthroughSubject<ConnectedDevice, Never>()

    private var connectToken: IOBluetoothUserNotification?
    private var disconnectTokens: [String: IOBluetoothUserNotification] = [:]
    private var known: [String: ConnectedDevice] = [:]
    private var startedAt = Date()

    private var central: CBCentralManager?
    private var registered = false

    /// Asks for Bluetooth permission without ever blocking the app: the device watcher is only
    /// installed once macOS reports that access is allowed.
    func start() {
        switch CBCentralManager.authorization {
        case .allowedAlways:
            register()
        case .notDetermined:
            central = CBCentralManager(
                delegate: self, queue: nil, options: [CBCentralManagerOptionShowPowerAlertKey: false])
        default:
            Diagnostics.note("bluetooth: access is off for Isla")
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        Diagnostics.note("bluetooth: authorization \(CBCentralManager.authorization.rawValue) state \(central.state.rawValue)")
        if CBCentralManager.authorization == .allowedAlways { register() }
    }

    private func register() {
        guard !registered else { return }
        registered = true
        startedAt = Date()
        Diagnostics.note("bluetooth: watching for devices")
        connectToken = IOBluetoothDevice.register(
            forConnectNotifications: self, selector: #selector(deviceConnected(_:device:)))
    }

    @objc private func deviceConnected(_ notification: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        let address = device.addressString ?? UUID().uuidString
        var info = describe(device, address: address)
        let alreadyKnown = known[address] != nil
        known[address] = info
        if disconnectTokens[address] == nil {
            disconnectTokens[address] = device.register(
                forDisconnectNotification: self, selector: #selector(deviceDisconnected(_:device:)))
        }
        // Registering replays every device that is already connected; those are not news.
        guard Date().timeIntervalSince(startedAt) > 3, !alreadyKnown else { return }
        Diagnostics.note("bluetooth: connected \(info.name) kind \(info.kind) L \(String(describing: info.left)) R \(String(describing: info.right))")
        connected.send(info)

        // Battery levels usually arrive a moment after the link comes up.
        for delay in [1.5, 4.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.known[address] != nil else { return }
                var refreshed = self.describe(device, address: address)
                if refreshed.left == nil && refreshed.right == nil && refreshed.single == nil {
                    self.readSystemProfile(for: refreshed) { [weak self] detailed in
                        guard let self, self.known[address] != nil, detailed != info else { return }
                        info = detailed
                        self.known[address] = detailed
                        self.updated.send(detailed)
                    }
                } else if refreshed != info {
                    if refreshed.caseLevel == nil { refreshed.caseLevel = info.caseLevel }
                    info = refreshed
                    self.known[address] = refreshed
                    self.updated.send(refreshed)
                }
            }
        }
    }

    @objc private func deviceDisconnected(_ notification: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        let address = device.addressString ?? ""
        disconnectTokens[address]?.unregister()
        disconnectTokens[address] = nil
        guard let info = known.removeValue(forKey: address) else { return }
        guard Date().timeIntervalSince(startedAt) > 3 else { return }
        Diagnostics.note("bluetooth: disconnected \(info.name)")
        disconnected.send(info)
    }

    // MARK: Describing a device

    private func describe(_ device: IOBluetoothDevice, address: String) -> ConnectedDevice {
        let name = device.name ?? "Bluetooth device"
        return ConnectedDevice(
            address: address,
            name: name,
            kind: kind(name: name, major: Int(device.deviceClassMajor), minor: Int(device.deviceClassMinor)),
            left: level(device, "batteryPercentLeft"),
            right: level(device, "batteryPercentRight"),
            caseLevel: level(device, "batteryPercentCase"),
            single: level(device, "batteryPercentSingle"))
    }

    /// Apple's own accessories report per-bud battery through these properties when available.
    private func level(_ device: IOBluetoothDevice, _ key: String) -> Int? {
        guard device.responds(to: NSSelectorFromString(key)),
              let value = (device.value(forKey: key) as? NSNumber)?.intValue,
              value > 0, value <= 100 else { return nil }
        return value
    }

    private func kind(name: String, major: Int, minor: Int) -> ConnectedDevice.Kind {
        let lower = name.lowercased()
        if lower.contains("airpods max") { return .airpodsMax }
        if lower.contains("airpods pro") { return .airpodsPro }
        if lower.contains("airpods") { return .airpods }
        if lower.contains("beats") || lower.contains("powerbeats") { return .beats }
        if lower.contains("keyboard") { return .keyboard }
        if lower.contains("trackpad") { return .trackpad }
        if lower.contains("mouse") { return .mouse }
        if lower.contains("controller") || lower.contains("gamepad") { return .gamepad }
        if lower.contains("buds") { return .headphones }
        if major == 4 {
            return (minor == 5 || minor == 7 || minor == 10) ? .speaker : .headphones
        }
        if major == 5 {
            switch minor & 0x30 {
            case 0x10, 0x30: return .keyboard
            case 0x20: return .mouse
            default: return (minor & 0x0F) == 1 || (minor & 0x0F) == 2 ? .gamepad : .other
            }
        }
        return .other
    }

    /// Fallback for battery levels: the same data System Information shows.
    private func readSystemProfile(for device: ConnectedDevice, completion: @escaping (ConnectedDevice) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
            process.arguments = ["SPBluetoothDataType", "-json"]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()

            guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let sections = root["SPBluetoothDataType"] as? [[String: Any]] else { return }
            func percent(_ value: Any?) -> Int? {
                guard let text = value as? String else { return nil }
                return Int(text.replacingOccurrences(of: "%", with: "").trimmingCharacters(in: .whitespaces))
            }
            for section in sections {
                for entry in (section["device_connected"] as? [[String: Any]]) ?? [] {
                    guard let details = entry[device.name] as? [String: Any] else { continue }
                    var result = device
                    result.left = percent(details["device_batteryLevelLeft"])
                    result.right = percent(details["device_batteryLevelRight"])
                    result.caseLevel = percent(details["device_batteryLevelCase"])
                    result.single = percent(details["device_batteryLevelMain"])
                    DispatchQueue.main.async { completion(result) }
                    return
                }
            }
        }
    }
}
