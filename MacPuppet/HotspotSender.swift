import CoreBluetooth
import Foundation
import UIKit

/// Asks Mac Puppet Helper over Bluetooth to join this phone's Personal Hotspot
/// (see `HotspotProtocol`), for a Mac that is awake and nearby but offline.
final class HotspotSender: NSObject, ObservableObject {
    enum State: Equatable {
        case idle
        case sending(String)
        /// With the Mac's address on the hotspot, if it gave one.
        case joined(String?)
        case failed(String)
    }

    @Published private(set) var state: State = .idle
    var isSending: Bool { if case .sending = state { true } else { false } }

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var request: CBCharacteristic?
    private var address: CBCharacteristic?
    private var credentials: (name: String, password: String, key: String)?
    private var timeout: DispatchWorkItem?

    /// The user's shortcut that turns Personal Hotspot off and on.
    static let resetShortcut = "Reset Hotspot"
    /// Set while the shortcut runs; Bluetooth starts once it hands back.
    private var waitingForShortcut = false

    func send(name: String, password: String, key: String?) {
        guard let key else {
            return finish(.failed("No access key yet. In Mac Puppet Helper on your Mac, choose Set Up & Pair iPhone and scan the code with the Camera app."))
        }
        finish(.sending("Looking for the Mac…"))
        credentials = (name, password, key)
        // An iPhone hides its hotspot while nothing is on it; switching it off
        // and on shows it again. With something on it, it's already visible
        // (and the Mac may be what's on it).
        if !Self.hotspotHasClients(), runResetShortcut() { return }  // continues in shortcutFinished
        startBluetooth()
    }

    /// Whether this phone's Personal Hotspot has anyone on it: iOS then has a
    /// bridge interface at 172.20.10.1.
    static func hotspotHasClients() -> Bool {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return false }
        defer { freeifaddrs(list) }
        for item in sequence(first: list, next: { $0?.pointee.ifa_next }) {
            guard let entry = item?.pointee, let socket = entry.ifa_addr,
                  socket.pointee.sa_family == UInt8(AF_INET),
                  String(cString: entry.ifa_name).hasPrefix("bridge") else { continue }
            var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(socket, socklen_t(socket.pointee.sa_len), &name, socklen_t(name.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            if String(cString: name) == "172.20.10.1" { return true }
        }
        return false
    }

    /// Runs the shortcut through x-callback-url, which reopens this app with
    /// `macpuppet://hotspot-reset`. Returns false if Shortcuts can't be opened.
    private func runResetShortcut() -> Bool {
        var components = URLComponents(string: "shortcuts://x-callback-url/run-shortcut")!
        let back = "macpuppet://hotspot-reset"
        components.queryItems = [
            URLQueryItem(name: "name", value: Self.resetShortcut),
            URLQueryItem(name: "x-success", value: back),
            URLQueryItem(name: "x-cancel", value: back + "?failed=cancelled"),
            URLQueryItem(name: "x-error", value: back + "?failed=error"),
        ]
        guard let url = components.url, UIApplication.shared.canOpenURL(url) else { return false }
        waitingForShortcut = true
        state = .sending("Waking your hotspot…")
        expire(after: 30, "The \(Self.resetShortcut) shortcut didn't hand back. Toggle Personal Hotspot in Settings and try again.")
        UIApplication.shared.open(url)
        return true
    }

    /// Handles `macpuppet://hotspot-reset` from Shortcuts.
    func shortcutFinished(_ url: URL) {
        guard waitingForShortcut, credentials != nil else { return }
        waitingForShortcut = false
        let failed = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "failed" }) != nil
        // Try anyway: the hotspot may be visible regardless.
        startBluetooth(note: failed ? "The \(Self.resetShortcut) shortcut didn't finish. " : "")
    }

    private func startBluetooth(note: String = "") {
        state = .sending(note + "Looking for the Mac…")
        expire(after: 15, "Couldn't find the Mac over Bluetooth. Is it awake and nearby, with Mac Puppet Helper running?")
        if let central {
            centralManagerDidUpdateState(central)
        } else {
            central = CBCentralManager(delegate: self, queue: .main)  // asks for Bluetooth the first time
        }
    }

    private func expire(after seconds: TimeInterval, _ message: String) {
        timeout?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.finish(.failed(message)) }
        timeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func finish(_ state: State) {
        timeout?.cancel()
        timeout = nil
        if central?.isScanning == true { central?.stopScan() }
        if let peripheral { central?.cancelPeripheralConnection(peripheral) }
        peripheral = nil
        request = nil
        address = nil
        credentials = nil
        waitingForShortcut = false
        self.state = state
    }
}

extension HotspotSender: CBCentralManagerDelegate, CBPeripheralDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard credentials != nil, peripheral == nil, !waitingForShortcut else { return }
        switch central.state {
        case .poweredOn:
            if !central.isScanning { central.scanForPeripherals(withServices: [HotspotProtocol.service]) }
        case .unauthorized:
            finish(.failed("Mac Puppet isn't allowed to use Bluetooth. Allow it in Settings › Mac Puppet."))
        case .poweredOff:
            finish(.failed("Bluetooth is off."))
        case .unsupported:
            finish(.failed("This phone can't use Bluetooth LE."))
        default:
            break  // Still starting up.
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard self.peripheral == nil else { return }
        central.stopScan()
        self.peripheral = peripheral
        peripheral.delegate = self
        state = .sending("Connecting to the Mac…")
        central.connect(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.discoverServices([HotspotProtocol.service])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        finish(.failed("Couldn't connect to the Mac over Bluetooth."))
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        guard peripheral === self.peripheral, isSending else { return }
        finish(.failed("Lost the Bluetooth connection to the Mac."))
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let service = peripheral.services?.first(where: { $0.uuid == HotspotProtocol.service }) else {
            return finish(.failed("The Mac's helper doesn't offer the hotspot service."))
        }
        peripheral.discoverCharacteristics([HotspotProtocol.challenge, HotspotProtocol.request,
                                            HotspotProtocol.address], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let characteristics = service.characteristics ?? []
        guard let challenge = characteristics.first(where: { $0.uuid == HotspotProtocol.challenge }),
              let request = characteristics.first(where: { $0.uuid == HotspotProtocol.request }) else {
            return finish(.failed("The Mac's helper doesn't offer the hotspot service."))
        }
        self.request = request
        address = characteristics.first(where: { $0.uuid == HotspotProtocol.address })
        peripheral.readValue(for: challenge)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if characteristic.uuid == HotspotProtocol.address {
            let text = characteristic.value.map { String(decoding: $0, as: UTF8.self) } ?? ""
            return finish(.joined(VideoProtocol.isHotspotAddress(text) ? text : nil))
        }
        guard characteristic.uuid == HotspotProtocol.challenge, let request, let credentials else { return }
        guard let challenge = characteristic.value, error == nil,
              let sealed = try? HotspotProtocol.seal(name: credentials.name, password: credentials.password,
                                                     key: credentials.key, challenge: challenge) else {
            return finish(.failed("Couldn't read the Mac's challenge."))
        }
        state = .sending("The Mac is joining your hotspot…")
        // The Mac answers once it has joined, which takes some seconds.
        expire(after: HotspotProtocol.joinTime + 8, "The Mac didn't say whether it joined. It may still be joining.")
        peripheral.writeValue(sealed, for: request, type: .withResponse)
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let error else {
            // An older helper has no address to give.
            guard let address else { return finish(.joined(nil)) }
            state = .sending("Joined. Getting the Mac's address…")
            return peripheral.readValue(for: address)
        }
        switch (error as? CBATTError)?.code {
        case .insufficientAuthentication:
            finish(.failed("The Mac didn't accept this phone's access key."))
        case .unlikelyError:
            finish(.failed("The Mac couldn't join. Check the hotspot name and password. If it still fails, toggle Personal Hotspot in Settings and try again."))
        default:
            finish(.failed("Sending failed: \(error.localizedDescription)"))
        }
    }
}
