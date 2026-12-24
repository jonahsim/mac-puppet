import Foundation
import UIKit
import os
import RoyalVNCKit

/// Receives framebuffer and cursor changes on the main thread.
@MainActor
protocol RemoteDisplay: AnyObject {
    func framebufferDidChange(_ framebuffer: VNCFramebuffer?)
    func cursorDidChange(_ cursor: VNCCursor)
}

/// Owns the VNC connection. RoyalVNCKit calls its delegate on background
/// threads, so the delegate methods are `nonisolated` and hop to the main
/// actor before touching any state.
@MainActor
final class VNCSession: NSObject, ObservableObject {
    enum Phase: Equatable {
        case idle
        case connecting
        case connected
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle

    private(set) var connection: VNCConnection?
    private(set) var framebuffer: VNCFramebuffer?
    private(set) var cursor: VNCCursor?
    weak var display: RemoteDisplay?

    private var host: HostSettings?
    private var password: String = ""
    /// Set when we drop the connection because the app went to the background.
    private var resumeWhenActive = false
    /// While set and in the future, a dropped session is retried.
    private var reconnectUntil: Date?
    /// Finger movement not yet turned into wheel steps.
    private var scrollRemainder: CGPoint = .zero

    /// Read by the credential callback on the network thread.
    private nonisolated let credentials = OSAllocatedUnfairLock(initialState: (username: "", password: ""))

    /// Set from the network thread on every framebuffer update and consumed
    /// once per display refresh, so bursts of updates cost one redraw.
    private nonisolated let dirty = OSAllocatedUnfairLock(initialState: false)

    // MARK: Connecting

    func connect(to host: HostSettings, password: String) {
        reconnectUntil = nil
        open(host, password: password)
    }

    private func open(_ host: HostSettings, password: String) {
        teardown()

        self.host = host
        self.password = password
        credentials.withLock { $0 = (host.username, password) }

        let settings = VNCConnection.Settings(
            isDebugLoggingEnabled: false,
            hostname: host.hostname.trimmingCharacters(in: .whitespaces),
            port: host.port,
            isShared: true,
            isScalingEnabled: false,
            useDisplayLink: false,
            inputMode: .forwardKeyboardShortcutsEvenIfInUseLocally,
            isClipboardRedirectionEnabled: false,
            colorDepth: .depth24Bit,
            // macOS Screen Sharing picks Zlib with the library's default
            // order. Ask for ZRLE first, which should compress better.
            frameEncodings: [.zrle, .zlib, .hextile, .coRRE, .rre]
        )

        let connection = VNCConnection(settings: settings)
        connection.delegate = self
        self.connection = connection
        phase = .connecting
        connection.connect()
    }

    func disconnect() {
        resumeWhenActive = false
        reconnectUntil = nil
        teardown()
        phase = .idle
    }

    /// Called when the app goes to the background: iOS kills sockets of
    /// suspended apps, so close cleanly and reconnect on return.
    func suspend() {
        guard phase == .connected || phase == .connecting else { return }
        resumeWhenActive = true
        teardown()
    }

    func resumeIfNeeded() {
        guard resumeWhenActive, let host else { return }
        resumeWhenActive = false
        reconnectUntil = Date() + VideoProtocol.reconnectWindow
        open(host, password: password)
    }

    private func teardown() {
        if let connection {
            connection.delegate = nil
            connection.disconnect()
        }
        connection = nil
        framebuffer = nil
        cursor = nil
        UIApplication.shared.isIdleTimerDisabled = false
    }

    // MARK: Rendering

    nonisolated func consumeDirty() -> Bool {
        dirty.withLock { value in
            let wasDirty = value
            value = false
            return wasDirty
        }
    }

    private nonisolated func markDirty() {
        dirty.withLock { $0 = true }
    }

    // MARK: Main-actor handlers

    private func handleState(_ status: VNCConnection.Status, errorText: String?, from connection: VNCConnection) {
        guard connection === self.connection else { return }

        switch status {
        case .connecting:
            phase = .connecting
        case .connected:
            reconnectUntil = nil
            phase = .connected
            UIApplication.shared.isIdleTimerDisabled = true
        case .disconnecting:
            break
        case .disconnected:
            self.connection = nil
            framebuffer = nil
            cursor = nil
            UIApplication.shared.isIdleTimerDisabled = false
            // Only drops we didn't ask for get here: teardown detaches first.
            if phase == .connected { reconnectUntil = Date() + VideoProtocol.reconnectWindow }
            if let deadline = reconnectUntil, Date() < deadline {
                retryLater()
            } else {
                phase = errorText.map { .failed($0) } ?? .idle
            }
        }
    }

    private func retryLater() {
        phase = .connecting
        Task {
            try? await Task.sleep(for: .seconds(3))
            // Skip if the user cancelled, left, or something else reconnected.
            if phase == .connecting, connection == nil, reconnectUntil != nil, !resumeWhenActive, let host {
                open(host, password: password)
            }
        }
    }

    private func handleFramebuffer(_ framebuffer: VNCFramebuffer, from connection: VNCConnection) {
        guard connection === self.connection else { return }
        self.framebuffer = framebuffer
        display?.framebufferDidChange(framebuffer)
    }

    private func handleCursor(_ cursor: VNCCursor, from connection: VNCConnection) {
        guard connection === self.connection else { return }
        self.cursor = cursor
        display?.cursorDidChange(cursor)
    }
}

// MARK: - RemoteInput

extension VNCSession: RemoteInput {
    func mouseMove(x: UInt16, y: UInt16) {
        connection?.mouseMove(x: x, y: y)
    }

    func mouseButtonDown(_ button: VNCMouseButton, x: UInt16, y: UInt16) {
        connection?.mouseButtonDown(button, x: x, y: y)
    }

    func mouseButtonUp(_ button: VNCMouseButton, x: UInt16, y: UInt16) {
        connection?.mouseButtonUp(button, x: x, y: y)
    }

    func beginScroll() {
        scrollRemainder = .zero
    }

    func scroll(by delta: CGPoint, x: UInt16, y: UInt16) {
        guard let connection else { return }
        scrollRemainder.x += delta.x
        scrollRemainder.y += delta.y

        let stepSize: CGFloat = 8
        let stepsY = Int(scrollRemainder.y / stepSize)
        if stepsY != 0 {
            // Finger moving down drags the content down, i.e. scrolls up.
            connection.mouseWheel(stepsY > 0 ? .up : .down, x: x, y: y, steps: UInt32(abs(stepsY)))
            scrollRemainder.y -= CGFloat(stepsY) * stepSize
        }
        let stepsX = Int(scrollRemainder.x / stepSize)
        if stepsX != 0 {
            connection.mouseWheel(stepsX > 0 ? .left : .right, x: x, y: y, steps: UInt32(abs(stepsX)))
            scrollRemainder.x -= CGFloat(stepsX) * stepSize
        }
    }

    func keyDown(_ key: VNCKeyCode) {
        connection?.keyDown(key)
    }

    func keyUp(_ key: VNCKeyCode) {
        connection?.keyUp(key)
    }
}

// MARK: - VNCConnectionDelegate (called on background threads)

extension VNCSession: VNCConnectionDelegate {
    nonisolated func connection(_ connection: VNCConnection,
                                stateDidChange connectionState: VNCConnection.ConnectionState) {
        let status = connectionState.status
        let errorText: String? = connectionState.error.flatMap { error in
            if let vncError = error as? VNCError, !vncError.shouldDisplayToUser { return nil }
            return Self.describe(error)
        }

        Task { @MainActor [weak self] in
            self?.handleState(status, errorText: errorText, from: connection)
        }
    }

    nonisolated func connection(_ connection: VNCConnection,
                                credentialFor authenticationType: VNCAuthenticationType,
                                completion: @escaping (VNCCredential?) -> Void) {
        let (username, password) = credentials.withLock { ($0.username, $0.password) }

        if authenticationType.requiresUsername {
            // Apple Remote Desktop auth: your Mac account name + password.
            completion(VNCUsernamePasswordCredential(username: username, password: password))
        } else if authenticationType.requiresPassword {
            // Classic VNC password (only if you set one in Screen Sharing options).
            completion(VNCPasswordCredential(password: password))
        } else {
            completion(nil)
        }
    }

    nonisolated func connection(_ connection: VNCConnection,
                                didCreateFramebuffer framebuffer: VNCFramebuffer) {
        markDirty()
        Task { @MainActor [weak self] in
            self?.handleFramebuffer(framebuffer, from: connection)
        }
    }

    nonisolated func connection(_ connection: VNCConnection,
                                didResizeFramebuffer framebuffer: VNCFramebuffer) {
        markDirty()
        Task { @MainActor [weak self] in
            self?.handleFramebuffer(framebuffer, from: connection)
        }
    }

    nonisolated func connection(_ connection: VNCConnection,
                                didUpdateFramebuffer framebuffer: VNCFramebuffer,
                                x: UInt16, y: UInt16,
                                width: UInt16, height: UInt16) {
        markDirty()
    }

    nonisolated func connection(_ connection: VNCConnection,
                                didUpdateCursor cursor: VNCCursor) {
        Task { @MainActor [weak self] in
            self?.handleCursor(cursor, from: connection)
        }
    }

    private nonisolated static func describe(_ error: Error) -> String {
        if let localized = (error as? LocalizedError)?.errorDescription {
            return localized
        }
        return String(describing: error)
    }
}
