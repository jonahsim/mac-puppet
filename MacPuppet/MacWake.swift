import BackgroundTasks
import UIKit
import UserNotifications

/// Catch the Mac during a network wake. No persistent schedule on the Mac.
@MainActor
final class MacWake: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    @Published private(set) var running = false
    @Published private(set) var background = false
    @Published private(set) var message: String?
    private var worker: Task<Void, Never>?
    private var probes: [VideoSession] = []
    private var identifier: String?
    private var systemTask: BGTask?
    private var progress: Progress?
    private static let duration = 30 * 60

    func start(host: String) {
        guard !running else { return }
        guard let key = PasswordStore.load(account: "video-key") else {
            message = "No access key yet. Pair with your Mac first."
            return
        }
        running = true
        message = nil
        UIApplication.shared.isIdleTimerDisabled = true
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        if #available(iOS 26, *) { requestBackgroundTime() }
        worker = Task { await self.search(host: host, key: key) }
    }

    // Try both routes even when the phone has internet and the Mac doesn't.
    // Stop the competing attempt once one authenticates. Several helper pings
    // confirm it stayed up and give SleepGuard time to see the assertion.
    private func search(host: String, key: String) async {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(Self.duration)
        var nextAttempt = clock.now
        while !Task.isCancelled, clock.now < deadline {
            if let live = probes.first(where: { $0.phase == .connected }) {
                for other in probes where other !== live { other.disconnect() }
                probes = [live]
                if live.screen != nil, live.wakePings >= 4 {
                    finish("Mac is awake and reachable.", success: true)
                    return
                }
            } else if clock.now >= nextAttempt {
                // Keep nearby discovery open between remote attempts so a
                // brief wake doesn't fall into a gap between Bonjour scans.
                probes.removeAll { probe in
                    if probe.usingDirect && probe.phase == .connecting { return false }
                    probe.disconnect()
                    return true
                }
                let online = PhoneNetwork.hasNetwork && !host.trimmingCharacters(in: .whitespaces).isEmpty
                var routes: [VideoSession.Route] = probes.isEmpty ? [.direct] : []
                if online || HotspotSender.hotspotHasClients() { routes.append(.automatic) }
                for route in routes {
                    let probe = VideoSession(wakeKey: key)
                    probes.append(probe)
                    probe.connect(host: host, trackpadOnly: true, route: route)
                }
                nextAttempt = clock.now + .seconds(15)
            }
            progress?.completedUnitCount = Int64(Self.duration) - clock.now.duration(to: deadline).components.seconds
            try? await Task.sleep(for: .seconds(1))
        }
        if !Task.isCancelled { finish("Couldn’t reach the Mac within 30 minutes.") }
    }

    private func stopProbes() {
        probes.forEach { $0.disconnect() }
        probes.removeAll()
    }

    func cancel() { finish(nil) }

    private func finish(_ result: String?, success: Bool = false) {
        guard running else { return }
        worker?.cancel()
        worker = nil
        stopProbes()
        UIApplication.shared.isIdleTimerDisabled = false
        running = false
        background = false
        if success { progress?.completedUnitCount = Int64(Self.duration) }
        progress = nil
        let completed = systemTask
        systemTask = nil
        if let identifier { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier) }
        identifier = nil
        message = result
        guard let result else {
            completed?.setTaskCompleted(success: false)
            return
        }
        let content = UNMutableNotificationContent()
        content.title = "Mac Puppet"
        content.body = result
        content.sound = .default
        let request = UNNotificationRequest(identifier: "mac-wake", content: content, trigger: nil)
        Task { @MainActor in
            try? await UNUserNotificationCenter.current().add(request)
            completed?.setTaskCompleted(success: success)
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
        willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    @available(iOS 26, *)
    private func requestBackgroundTime() {
        // Info.plist permits "<bundle ID>.wake.*".
        let id = (Bundle.main.bundleIdentifier ?? "") + ".wake." + UUID().uuidString
        let scheduler = BGTaskScheduler.shared
        guard scheduler.register(forTaskWithIdentifier: id, using: .main, launchHandler: { [weak self] task in
            MainActor.assumeIsolated {
                guard let self, self.identifier == id, let continued = task as? BGContinuedProcessingTask else {
                    return task.setTaskCompleted(success: false)
                }
                self.systemTask = continued
                self.progress = continued.progress
                continued.progress.totalUnitCount = Int64(Self.duration)
                continued.expirationHandler = { [weak self] in
                    Task { @MainActor in
                        guard let self, self.identifier == id else { return }
                        self.finish("Wake check stopped before the Mac responded.")
                    }
                }
                self.background = true
                UIApplication.shared.isIdleTimerDisabled = false
            }
        }) else { return }
        identifier = id
        let request = BGContinuedProcessingTaskRequest(identifier: id, title: "Waking Mac",
                                                       subtitle: "Checking nearby and over Tailscale")
        request.strategy = .fail
        do { try scheduler.submit(request) } catch { identifier = nil }
    }
}
