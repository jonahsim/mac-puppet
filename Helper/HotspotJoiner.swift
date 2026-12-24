import CoreBluetooth
import CoreWLAN
import Foundation

/// Answers the phone's Bluetooth request to join its Personal Hotspot (see
/// `HotspotProtocol`), and leaves that hotspot again once no phone has been
/// connected for a while. A hotspot the Mac joined some other way is left alone.
final class HotspotJoiner: NSObject, CBPeripheralManagerDelegate {
    private let queue = DispatchQueue(label: "hotspot")
    private let key: String
    private let hasPhone: () -> Bool
    private var manager: CBPeripheralManager?
    private var challenges: [UUID: (value: Data, issued: Date)] = [:]
    /// While the Mac is on a hotspot this helper joined: when a phone last needed it.
    private var lastNeeded: Date?
    private var idleTimer: DispatchSourceTimer?

    init(key: String, hasPhone: @escaping () -> Bool) {
        self.key = key
        self.hasPhone = hasPhone
    }

    func start() {
        manager = CBPeripheralManager(delegate: self, queue: queue)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 30, repeating: 30)
        timer.setEventHandler { [weak self] in self?.leaveIfIdle() }
        timer.resume()
        idleTimer = timer
    }

    // MARK: Bluetooth

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        switch peripheral.state {
        case .poweredOn:
            let challenge = CBMutableCharacteristic(type: HotspotProtocol.challenge, properties: [.read],
                                                    value: nil, permissions: [.readable])
            let request = CBMutableCharacteristic(type: HotspotProtocol.request, properties: [.write],
                                                  value: nil, permissions: [.writeable])
            let address = CBMutableCharacteristic(type: HotspotProtocol.address, properties: [.read],
                                                  value: nil, permissions: [.readable])
            let service = CBMutableService(type: HotspotProtocol.service, primary: true)
            service.characteristics = [challenge, request, address]
            peripheral.removeAllServices()
            peripheral.add(service)
        case .unauthorized:
            log("No Bluetooth permission: the phone can't send its hotspot. Allow it in System Settings.")
        case .poweredOff:
            log("Bluetooth is off: the phone can't send its hotspot")
        default:
            break
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        if let error { return log("Could not offer the hotspot service: \(error.localizedDescription)") }
        peripheral.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [HotspotProtocol.service]])
    }

    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        log(error.map { "Could not advertise over Bluetooth: \($0.localizedDescription)" }
            ?? "Listening for the phone's hotspot over Bluetooth")
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        if request.characteristic.uuid == HotspotProtocol.address {
            // Empty when not on a hotspot.
            let interface = CWWiFiClient.shared().interface()?.interfaceName
            let value = Data((interface.flatMap(Self.hotspotAddress) ?? "").utf8)
            guard request.offset <= value.count else {
                return peripheral.respond(to: request, withResult: .invalidOffset)
            }
            request.value = value.subdata(in: request.offset..<value.count)
            return peripheral.respond(to: request, withResult: .success)
        }
        guard request.characteristic.uuid == HotspotProtocol.challenge else {
            return peripheral.respond(to: request, withResult: .requestNotSupported)
        }
        let id = request.central.identifier
        if request.offset == 0 { challenges[id] = (VideoProtocol.nonce(), Date()) }
        guard let value = challenges[id]?.value, request.offset <= value.count else {
            return peripheral.respond(to: request, withResult: .invalidOffset)
        }
        request.value = value.subdata(in: request.offset..<value.count)
        peripheral.respond(to: request, withResult: .success)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        guard let first = requests.first else { return }
        guard first.characteristic.uuid == HotspotProtocol.request else {
            return peripheral.respond(to: first, withResult: .requestNotSupported)
        }
        // A long write arrives in pieces.
        var sealed = Data()
        for request in requests.sorted(by: { $0.offset < $1.offset }) where request.offset == sealed.count {
            sealed.append(request.value ?? Data())
        }
        guard let challenge = challenges.removeValue(forKey: first.central.identifier),
              Date().timeIntervalSince(challenge.issued) < HotspotProtocol.challengeLifetime,
              let (name, password) = HotspotProtocol.open(sealed, key: key, challenge: challenge.value) else {
            log("Rejected a hotspot request: wrong key, or too slow")
            return peripheral.respond(to: first, withResult: .insufficientAuthentication)
        }
        // Answered once joined; the phone allows for that.
        peripheral.respond(to: first, withResult: join(name, password) ? .success : .unlikelyError)
    }

    // MARK: Wi-Fi

    private func join(_ name: String, _ password: String) -> Bool {
        guard let interface = CWWiFiClient.shared().interface()?.interfaceName else {
            log("Phone sent its hotspot, but the Mac has no Wi-Fi")
            return false
        }
        if Self.onHotspot(interface) {
            log("Phone sent its hotspot; the Mac is already on one")
            return true
        }
        log("Phone sent its hotspot: joining \(name)")
        // The phone must be answered within Bluetooth's 30 second limit.
        let deadline = Date() + HotspotProtocol.joinTime
        var arguments = ["-setairportnetwork", interface, name]
        if !password.isEmpty { arguments.append(password) }
        while true {
            // Prints nothing when it works.
            let output = Self.run("/usr/sbin/networksetup", arguments)
            if output.isEmpty { break }
            // A hotspot just switched on takes a few seconds to be seen.
            guard output.contains("Could not find network"), Date() + 6 < deadline else {
                log("Could not join \(name): \(output)")
                return false
            }
            log("Can't see \(name) yet; trying again")
            Thread.sleep(forTimeInterval: 2)
        }
        while Date() < deadline {
            if Self.onHotspot(interface) {
                log("Joined the phone's hotspot")
                lastNeeded = Date()
                return true
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        log("Joined \(name), but it gave no hotspot address")
        return false
    }

    private func leaveIfIdle() {
        guard let since = lastNeeded else { return }
        guard let interface = CWWiFiClient.shared().interface()?.interfaceName, Self.onHotspot(interface) else {
            lastNeeded = nil  // Already off it.
            return
        }
        if hasPhone() {
            lastNeeded = Date()
            return
        }
        guard Date().timeIntervalSince(since) > HotspotProtocol.idleLimit else { return }
        log("No phone for \(Int(HotspotProtocol.idleLimit / 60)) minutes: leaving the hotspot")
        lastNeeded = nil
        // Turning Wi-Fi off and on lets macOS pick its usual network, if any.
        _ = Self.run("/usr/sbin/networksetup", ["-setairportpower", interface, "off"])
        _ = Self.run("/usr/sbin/networksetup", ["-setairportpower", interface, "on"])
    }

    private static func onHotspot(_ interface: String) -> Bool { hotspotAddress(interface) != nil }

    /// The Mac's address on an iPhone hotspot, if `interface` is on one.
    private static func hotspotAddress(_ interface: String) -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        for item in sequence(first: list, next: { $0?.pointee.ifa_next }) {
            guard let entry = item?.pointee, let socket = entry.ifa_addr,
                  socket.pointee.sa_family == UInt8(AF_INET),
                  String(cString: entry.ifa_name) == interface else { continue }
            var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(socket, socklen_t(socket.pointee.sa_len), &name, socklen_t(name.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let address = String(cString: name)
            if VideoProtocol.isHotspotAddress(address) { return address }
        }
        return nil
    }

    private static func run(_ path: String, _ arguments: [String]) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            return error.localizedDescription
        }
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
