import AppKit

/// Menu bar switch for the keep-awake job (SleepGuard). It writes the job's
/// mode file and reads its status file, so it needs no extra rights.
final class KeepAwakeMenu: NSObject, NSMenuDelegate {
    private static let modeFile = "/var/db/macpocket-sleep/mode"
    private static let statusFile = "/var/db/macpocket-sleep/status"
    private static let modes = [("auto", "Auto"), ("on", "Always Awake"), ("off", "Normal Sleep")]

    let item = NSMenuItem(title: "Keep Awake", action: nil, keyEquivalent: "")
    private let status = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private var choices: [NSMenuItem] = []

    override init() {
        super.init()
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        for (mode, title) in Self.modes {
            let choice = NSMenuItem(title: title, action: #selector(choose), keyEquivalent: "")
            choice.target = self
            choice.representedObject = mode
            menu.addItem(choice)
            choices.append(choice)
        }
        menu.addItem(.separator())
        status.isEnabled = false
        menu.addItem(status)
        item.submenu = menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        let mode = Self.read(Self.modeFile)
        for choice in choices {
            choice.isEnabled = mode != nil
            choice.state = choice.representedObject as? String == mode ? .on : .off
        }
        status.title = Self.describeStatus()
    }

    @objc private func choose(_ sender: NSMenuItem) {
        guard let mode = sender.representedObject as? String else { return }
        do {
            // In place: the folder belongs to root, only the file is ours.
            try "\(mode)\n".write(toFile: Self.modeFile, atomically: false, encoding: .utf8)
            log("Keep Awake mode: \(mode)")
        } catch {
            log("Could not change Keep Awake mode: \(error.localizedDescription)")
        }
    }

    private static func read(_ path: String) -> String? {
        (try? String(contentsOfFile: path, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The job writes "time|mode|awake|reason" after each check.
    private static func describeStatus() -> String {
        let fields = read(statusFile)?.split(separator: "|").map(String.init) ?? []
        guard fields.count == 4, let checked = TimeInterval(fields[0]) else { return "SleepGuard not installed" }
        guard Date().timeIntervalSince1970 - checked < 60 else { return "SleepGuard is not running" }
        return (fields[2] == "1" ? "Staying awake: " : "May sleep: ") + fields[3]
    }
}
