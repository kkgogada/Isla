import AppKit

/// Developer aid. When a file named `.isla-diagnostics` sits next to Isla.app, the app writes
/// `isla-status.txt` and `isla-snapshot.png` beside it once a second. Otherwise this does nothing.
enum Diagnostics {
    static let directory: URL? = {
        // Set ISLA_DIAGNOSTICS_DIR in Config/Local.xcconfig (or the environment) to turn this on for Xcode runs.
        let configured = (Bundle.main.object(forInfoDictionaryKey: "ISLADiagnosticsDirectory") as? String) ?? ""
        let override = ProcessInfo.processInfo.environment["ISLA_DIAGNOSTICS_DIR"] ?? configured
        if !override.isEmpty, !override.hasPrefix("$(") {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        let folder = Bundle.main.bundleURL.deletingLastPathComponent()
        let marker = folder.appendingPathComponent(".isla-diagnostics")
        return FileManager.default.fileExists(atPath: marker.path) ? folder : nil
    }()

    static var isEnabled: Bool { directory != nil }

    private static var notes: [String] = []
    private static var timer: Timer?

    static func note(_ text: String) {
        guard isEnabled else { return }
        DispatchQueue.main.async {
            notes.append("\(Date().formatted(date: .omitted, time: .standard))  \(text)")
            if notes.count > 40 { notes.removeFirst(notes.count - 40) }
        }
    }

    static func start(status: @escaping () -> [String], snapshot: @escaping () -> Data?, command: @escaping (String) -> Void) {
        guard let directory else { return }
        let t = Timer(timeInterval: 1, repeats: true) { _ in
            // Test hook: one command per line in `isla-command.txt`, consumed once.
            let commandFile = directory.appendingPathComponent("isla-command.txt")
            if let text = try? String(contentsOf: commandFile, encoding: .utf8), !text.isEmpty {
                try? "".write(to: commandFile, atomically: false, encoding: .utf8)
                for line in text.split(separator: "\n") {
                    note("command: \(line)")
                    command(String(line))
                }
            }
            var lines = ["written \(Date().formatted(date: .omitted, time: .standard))"]
            lines += status()
            lines.append("--- notes")
            lines += notes
            try? lines.joined(separator: "\n").write(
                to: directory.appendingPathComponent("isla-status.txt"), atomically: false, encoding: .utf8)
            if let png = snapshot() {
                try? png.write(to: directory.appendingPathComponent("isla-snapshot.png"))
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }
}
