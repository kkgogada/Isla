import AppKit

/// Developer aid. When a file named `.isla-diagnostics` sits next to Isla.app, the app writes
/// `isla-status.txt` and `isla-snapshot.png` beside it once a second. Otherwise this does nothing.
enum Diagnostics {
    static let directory: URL? = {
        // Set ISLA_DIAGNOSTICS_DIR in Config/Local.xcconfig (or the environment) to turn this on for Xcode runs.
        let configured = (Bundle.main.object(forInfoDictionaryKey: "ISLADiagnosticsDirectory") as? String) ?? ""
        let override = ProcessInfo.processInfo.environment["ISLA_DIAGNOSTICS_DIR"] ?? configured
        // The installed copy never runs diagnostics, whatever the build was configured with.
        let installed = Bundle.main.bundlePath.hasPrefix("/Applications/")
        if !override.isEmpty, !override.hasPrefix("$("), !installed {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        let folder = Bundle.main.bundleURL.deletingLastPathComponent()
        let marker = folder.appendingPathComponent(".isla-diagnostics")
        return FileManager.default.fileExists(atPath: marker.path) ? folder : nil
    }()

    static var isEnabled: Bool { directory != nil }

    /// A plain event log (what started, paused, was pressed), kept even by the installed copy when
    /// the build was configured with a diagnostics folder. It's only ever written to that local
    /// folder, and is what makes "it did something odd last night" answerable afterwards.
    private static let eventLog: URL? = {
        let configured = (Bundle.main.object(forInfoDictionaryKey: "ISLADiagnosticsDirectory") as? String) ?? ""
        let folder = ProcessInfo.processInfo.environment["ISLA_DIAGNOSTICS_DIR"] ?? configured
        guard !folder.isEmpty, !folder.hasPrefix("$(") else { return nil }
        let url = URL(fileURLWithPath: folder, isDirectory: true).appendingPathComponent("isla-events.log")
        // Keep it small: past 1 MB, drop the older half.
        if let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int, size > 1_000_000,
           let data = try? Data(contentsOf: url) {
            try? data.suffix(500_000).write(to: url)
        }
        return url
    }()
    private static let logQueue = DispatchQueue(label: "isla.event-log", qos: .utility)
    private static let logStamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        return f
    }()

    private static func appendToLog(_ text: String) {
        guard let eventLog else { return }
        let line = "\(logStamp.string(from: Date()))  \(text)\n"
        logQueue.async {
            guard let data = line.data(using: .utf8) else { return }
            if let handle = try? FileHandle(forWritingTo: eventLog) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: eventLog)
            }
        }
    }

    /// Set by the "snapshot" command: write isla-snapshot.png on the next tick.
    static var snapshotRequested = false
    private static var notes: [String] = []
    private static var timer: Timer?

    static func note(_ text: String) {
        appendToLog(text)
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
            // Drawing the island into a picture is slow, so it happens only when asked for.
            if snapshotRequested {
                snapshotRequested = false
                if let png = snapshot() {
                    try? png.write(to: directory.appendingPathComponent("isla-snapshot.png"))
                }
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }
}

/// Diagnostics: the longest time the main thread went without running, over a short window.
enum HitchProbe {
    static func measure(_ label: String, for duration: TimeInterval = 0.8) {
        guard Diagnostics.isEnabled else { return }
        let start = CACurrentMediaTime()
        var last = start
        var worst = 0.0
        var over = 0
        let t = Timer(timeInterval: 1.0 / 120, repeats: true) { timer in
            let now = CACurrentMediaTime()
            worst = max(worst, now - last)
            if now - last > 0.034 { over += 1 }
            last = now
            if now - start > duration {
                timer.invalidate()
                Diagnostics.note("\(label): longest stall \(Int(worst * 1000)) ms, \(over) stalls over 2 frames")
            }
        }
        RunLoop.main.add(t, forMode: .common)
    }
}

