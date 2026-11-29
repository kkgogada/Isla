import AppKit
import Combine
import SwiftUI

// MARK: - Timed reminders

struct IslaReminder: Codable, Identifiable, Equatable {
    var id = UUID()
    var text: String
    var due: Date
}

/// Lines captured with a time in them ("email Dr. Lee at 4pm", "stretch in 20m") become reminders
/// that drop out of the notch when due. They survive restarts and fire late after sleep.
final class ReminderService: ObservableObject {
    @Published private(set) var pending: [IslaReminder] = []
    let fired = PassthroughSubject<IslaReminder, Never>()
    private var timer: Timer?

    init() {
        if let data = UserDefaults.standard.data(forKey: Prefs.reminders),
           let saved = try? JSONDecoder().decode([IslaReminder].self, from: data) {
            pending = saved.sorted { $0.due < $1.due }
        }
    }

    func start() {
        let t = Timer(timeInterval: 10, repeats: true) { [weak self] _ in self?.check() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        check()
    }

    @discardableResult
    func add(_ text: String, due: Date) -> IslaReminder {
        let reminder = IslaReminder(text: text, due: due)
        pending.append(reminder)
        pending.sort { $0.due < $1.due }
        save()
        return reminder
    }

    func remove(_ reminder: IslaReminder) {
        pending.removeAll { $0.id == reminder.id }
        save()
    }

    private func check() {
        let now = Date()
        let due = pending.filter { $0.due <= now }
        guard !due.isEmpty else { return }
        pending.removeAll { $0.due <= now }
        save()
        due.forEach { fired.send($0) }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(pending) {
            UserDefaults.standard.set(data, forKey: Prefs.reminders)
        }
    }

    /// Finds a time in a captured line. Only clear times count (a clock time or "in 20 minutes"),
    /// so a note that merely mentions a day isn't turned into a reminder.
    static func parse(_ line: String, now: Date = Date()) -> (text: String, due: Date)? {
        let ns = line as NSString
        // "in 20m", "in 2 hours", "after 45 min"
        let relative = try? NSRegularExpression(
            pattern: "(?i)\\b(in|after)\\s+(\\d+(?:\\.\\d+)?)\\s*(m|min|mins|minute|minutes|h|hr|hrs|hour|hours)\\b")
        if let match = relative?.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)),
           let amount = Double(ns.substring(with: match.range(at: 2))) {
            let unit = ns.substring(with: match.range(at: 3)).lowercased()
            let seconds = amount * (unit.hasPrefix("h") ? 3600 : 60)
            return (clean(ns.replacingCharacters(in: match.range, with: "")), now.addingTimeInterval(seconds))
        }
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue) else { return nil }
        for match in detector.matches(in: line, range: NSRange(location: 0, length: ns.length)) {
            guard var date = match.date else { continue }
            let phrase = ns.substring(with: match.range).lowercased()
            let hasClock = phrase.range(of: "\\d\\s*(am|pm|a\\.m|p\\.m)|\\d:\\d\\d|noon|midnight", options: .regularExpression) != nil
            guard hasClock else { continue }
            // "at 4pm" said at 5pm means tomorrow.
            if date <= now, !phrase.contains("today") { date = date.addingTimeInterval(86_400) }
            guard date > now, date.timeIntervalSince(now) < 8 * 86_400 else { continue }
            var range = match.range
            // Drop a leading "at" / "on" / "by" along with the time.
            let before = ns.substring(to: range.location).lowercased()
            for word in ["at ", "on ", "by "] where before.hasSuffix(word) {
                range = NSRange(location: range.location - word.count, length: range.length + word.count)
                break
            }
            return (clean(ns.replacingCharacters(in: range, with: "")), date)
        }
        return nil
    }

    private static func clean(_ text: String) -> String {
        text.replacingOccurrences(of: "\\s{2,}", with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ",;-")))
    }
}

// MARK: - Times in captured notes

/// A time or date found in a captured note, for adding it to the calendar. Broader than a reminder:
/// "tomorrow", "Friday" or "Dec 5" become all-day events, "tonight" an evening event, and clock times
/// timed events.
struct CaptureTime {
    var title: String
    var start: Date
    var end: Date
    var allDay: Bool

    /// Words that name part of a day, and the hour Isla uses for them when no time is given.
    private static let partsOfDay: [(pattern: String, hour: Int)] = [
        ("\\btonight\\b|\\btomorrow night\\b|\\bthis night\\b", 20),
        ("\\b(this|tomorrow) evening\\b|\\bevening\\b", 18),
        ("\\b(this|tomorrow) afternoon\\b|\\bafternoon\\b", 15),
        ("\\b(this|tomorrow) morning\\b|\\bmorning\\b", 9),
    ]
    private static let defaultLength: TimeInterval = 3600

    static func parse(_ line: String, now: Date = Date(), calendar cal: Calendar = .current) -> CaptureTime? {
        let ns = line as NSString
        let lower = line.lowercased()

        // "in 20m", "in 2 hours"
        let relative = try? NSRegularExpression(
            pattern: "(?i)\\b(in|after)\\s+(\\d+(?:\\.\\d+)?)\\s*(m|min|mins|minute|minutes|h|hr|hrs|hour|hours)\\b")
        if let match = relative?.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)),
           let amount = Double(ns.substring(with: match.range(at: 2))) {
            let unit = ns.substring(with: match.range(at: 3)).lowercased()
            let start = now.addingTimeInterval(amount * (unit.hasPrefix("h") ? 3600 : 60))
            return CaptureTime(title: title(ns.replacingCharacters(in: match.range, with: ""), fallback: line),
                               start: start, end: start.addingTimeInterval(defaultLength), allDay: false)
        }

        let partOfDay = partsOfDay.first { lower.range(of: $0.pattern, options: .regularExpression) != nil }
        let today = cal.startOfDay(for: now)

        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue) {
            for match in detector.matches(in: line, range: NSRange(location: 0, length: ns.length)) {
                guard var date = match.date else { continue }
                var range = match.range
                var phrase = ns.substring(with: range).lowercased().trimmingCharacters(in: .whitespaces)
                var length = match.duration
                // "now" isn't a plan.
                if ["now", "right now", "just now"].contains(phrase) { continue }
                // "due Dec 5" / "by Friday" come back as a span from now until then: the day meant is the end.
                if let lead = ["due ", "by ", "until ", "before "].first(where: { phrase.hasPrefix($0) }) {
                    if length > 0 {
                        date = date.addingTimeInterval(length)
                        length = 0
                    }
                    // Keep "due" in the title ("essay due"); drop "by" / "until" / "before".
                    if lead == "due " {
                        range = NSRange(location: range.location + lead.count, length: range.length - lead.count)
                        phrase = String(phrase.dropFirst(lead.count))
                    }
                }
                // "lunch on Saturday": the meal sets the time, and stays in the title.
                let meal = ["breakfast", "brunch", "lunch", "dinner", "supper"].first { phrase.contains($0) }
                let hasClock = meal != nil
                    || phrase.range(of: "\\d\\s*(am|pm|a\\.m|p\\.m)|\\d:\\d\\d|noon|midnight", options: .regularExpression) != nil
                var text = removing(range, from: ns)
                if let meal, text.range(of: meal, options: .caseInsensitive) == nil { text = meal.capitalized + " " + text }
                if let partOfDay { text = text.replacingOccurrences(of: partOfDay.pattern, with: " ", options: [.regularExpression, .caseInsensitive]) }

                var result: CaptureTime
                if hasClock {
                    var start = date
                    // "at 4pm" said at 5pm means tomorrow.
                    if start <= now, cal.isDate(start, inSameDayAs: now) { start = start.addingTimeInterval(86_400) }
                    guard start > now else { continue }
                    result = CaptureTime(title: title(text, fallback: line), start: start,
                                         end: start.addingTimeInterval(length > 0 ? length : defaultLength), allDay: false)
                } else {
                    let day = cal.startOfDay(for: date)
                    guard day >= today else { continue }
                    // A meal anywhere in the note ("lunch with Ana on Saturday") sets the hour, and stays in the title.
                    let mealHours = [("breakfast", 8), ("brunch", 11), ("lunch", 12), ("dinner", 19), ("supper", 19)]
                    let mealHour = mealHours.first { lower.range(of: "\\b\($0.0)\\b", options: .regularExpression) != nil }?.1
                    if let hour = partOfDay?.hour ?? mealHour,
                       let start = cal.date(bySettingHour: hour, minute: 0, second: 0, of: day), start > now {
                        result = CaptureTime(title: title(text, fallback: line), start: start,
                                             end: start.addingTimeInterval(defaultLength), allDay: false)
                    } else {
                        result = CaptureTime(title: title(text, fallback: line), start: day,
                                             end: cal.date(byAdding: .day, value: 1, to: day) ?? day.addingTimeInterval(86_400),
                                             allDay: true)
                    }
                }
                guard result.start.timeIntervalSince(now) < 366 * 86_400 else { continue }
                return result
            }
        }

        // "tonight" or "this evening" on its own, when the detector didn't pick it up.
        if let partOfDay,
           let start = cal.date(bySettingHour: partOfDay.hour, minute: 0, second: 0,
                                of: lower.contains("tomorrow") ? (cal.date(byAdding: .day, value: 1, to: today) ?? today) : today),
           start > now {
            let text = line.replacingOccurrences(of: partOfDay.pattern, with: " ", options: [.regularExpression, .caseInsensitive])
            return CaptureTime(title: title(text, fallback: line), start: start, end: start.addingTimeInterval(defaultLength), allDay: false)
        }
        return nil
    }

    /// Takes the time phrase out of the line, along with a leading "at", "on" or "by".
    private static func removing(_ range: NSRange, from ns: NSString) -> String {
        var range = range
        let before = ns.substring(to: range.location).lowercased()
        for word in ["at ", "on ", "by ", "for "] where before == word || before.hasSuffix(" " + word) {
            range = NSRange(location: range.location - word.count, length: range.length + word.count)
            break
        }
        return ns.replacingCharacters(in: range, with: " ")
    }

    private static func title(_ text: String, fallback: String) -> String {
        let cleaned = text.replacingOccurrences(of: "\\s{2,}", with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ",;-")))
        return cleaned.isEmpty ? fallback : cleaned
    }

    /// "Fri 5 PM", "Tonight 8 PM", "Tomorrow", "Dec 5".
    var label: String {
        let cal = Calendar.current
        let day: String
        if cal.isDateInToday(start) { day = allDay ? "Today" : "" }
        else if cal.isDateInTomorrow(start) { day = "Tomorrow" }
        else if start.timeIntervalSinceNow < 6 * 86_400 { day = start.formatted(.dateTime.weekday(.abbreviated)) }
        else { day = start.formatted(.dateTime.month(.abbreviated).day()) }
        if allDay { return day }
        let time = start.formatted(date: .omitted, time: .shortened)
        return day.isEmpty ? time : day + " " + time
    }
}

// MARK: - Obsidian daily note

enum DailyNote {
    /// The note for `date`, following the vault's Daily Notes settings (folder and date format).
    static func url(vault: String, date: Date = Date()) -> URL {
        let root = URL(fileURLWithPath: vault, isDirectory: true)
        var folder = ""
        var format = "YYYY-MM-DD"
        let config = root.appendingPathComponent(".obsidian/daily-notes.json")
        if let data = try? Data(contentsOf: config),
           let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            folder = (json["folder"] as? String ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
            if let custom = json["format"] as? String, !custom.isEmpty { format = custom }
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = swiftFormat(fromMoment: format)
        let name = formatter.string(from: date) + ".md"
        return folder.isEmpty ? root.appendingPathComponent(name) : root.appendingPathComponent(folder).appendingPathComponent(name)
    }

    /// Converts the common Moment.js tokens Obsidian uses into a DateFormatter pattern.
    static func swiftFormat(fromMoment moment: String) -> String {
        let tokens: [(String, String)] = [
            ("YYYY", "yyyy"), ("YY", "yy"), ("MMMM", "MMMM"), ("MMM", "MMM"), ("MM", "MM"), ("M", "M"),
            ("dddd", "EEEE"), ("ddd", "EEE"), ("Do", "d"), ("DD", "dd"), ("D", "d"),
            ("HH", "HH"), ("H", "H"), ("hh", "hh"), ("h", "h"), ("mm", "mm"), ("ss", "ss"), ("A", "a"), ("ww", "ww"),
        ]
        var result = ""
        var index = moment.startIndex
        while index < moment.endIndex {
            if moment[index] == "[" {
                // [literal text]
                let close = moment[index...].firstIndex(of: "]") ?? moment.endIndex
                let literal = moment[moment.index(after: index)..<close]
                result += "'" + literal.replacingOccurrences(of: "'", with: "''") + "'"
                index = close < moment.endIndex ? moment.index(after: close) : close
                continue
            }
            if let (token, swift) = tokens.first(where: { moment[index...].hasPrefix($0.0) }) {
                result += swift
                index = moment.index(index, offsetBy: token.count)
            } else {
                let character = moment[index]
                result += character.isLetter ? "'\(character)'" : String(character)
                index = moment.index(after: index)
            }
        }
        return result
    }

    /// Adds a line at the end of the day's note, creating the note if needed.
    @discardableResult
    static func append(_ line: String, vault: String) -> Bool {
        let file = url(vault: vault)
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try NoteFile.append(line, to: file)
            Diagnostics.note("daily note: wrote to \(file.path)")
            return true
        } catch {
            Diagnostics.note("daily note: failed \(error.localizedDescription)")
            return false
        }
    }
}

/// Appending a line to a Markdown note without disturbing what's already there.
enum NoteFile {
    /// Adds `line` on its own line at the end of `file`, creating the file if needed. If the
    /// existing text doesn't end with a newline, one is added first.
    static func append(_ line: String, to file: URL) throws {
        let entry = line.hasSuffix("\n") ? line : line + "\n"
        guard FileManager.default.fileExists(atPath: file.path) else {
            try Data(entry.utf8).write(to: file)
            return
        }
        // Opened for updating, not just writing: checking the last character needs a read.
        let handle = try FileHandle(forUpdating: file)
        defer { try? handle.close() }
        let end = try handle.seekToEnd()
        var prefix = ""
        if end > 0 {
            try handle.seek(toOffset: end - 1)
            if try handle.read(upToCount: 1) != Data([0x0A]) { prefix = "\n" }
            try handle.seekToEnd()
        }
        try handle.write(contentsOf: Data((prefix + entry).utf8))
    }
}

// MARK: - Distraction guard

/// While a focus session runs, notices when you switch to a listed app or site and asks the
/// island to nudge you. It never blocks anything.
final class DistractionGuard {
    struct Hit {
        let name: String
        let returnTo: NSRunningApplication?
    }

    let hit = PassthroughSubject<Hit, Never>()
    var isFocusing: () -> Bool = { false }

    private var lastAllowed: NSRunningApplication?
    private var lastNudged: [String: Date] = [:]
    private var timer: Timer?
    private let scriptQueue = DispatchQueue(label: "isla.distraction.scripts")
    static let browsers: [String: String] = [
        "com.google.Chrome": "chrome", "com.brave.Browser": "chrome", "com.microsoft.edgemac": "chrome",
        "company.thebrowser.Browser": "chrome", "com.apple.Safari": "safari",
    ]

    static var sites: [String] { list(Prefs.distractingSites) }
    static var apps: [String] { list(Prefs.distractingApps) }

    private static func list(_ key: String) -> [String] {
        (UserDefaults.standard.string(forKey: key) ?? "")
            .split(whereSeparator: { $0 == "," || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { !$0.isEmpty }
    }

    func start() {
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self?.evaluate(app)
        }
        let t = Timer(timeInterval: 3, repeats: true) { [weak self] _ in
            guard let self, let app = NSWorkspace.shared.frontmostApplication else { return }
            self.evaluate(app)
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func evaluate(_ app: NSRunningApplication) {
        guard Prefs.bool(Prefs.distractionGuard), isFocusing() else { return }
        if app.bundleIdentifier == Bundle.main.bundleIdentifier { return }
        let name = (app.localizedName ?? "").lowercased()
        if !name.isEmpty, DistractionGuard.apps.contains(where: { name == $0 || name.contains($0) }) {
            report(app.localizedName ?? name)
            return
        }
        guard let id = app.bundleIdentifier, let kind = DistractionGuard.browsers[id] else {
            lastAllowed = app
            return
        }
        let source = kind == "safari"
            ? "tell application id \"\(id)\" to get URL of front document"
            : "tell application id \"\(id)\" to get URL of active tab of front window"
        scriptQueue.async { [weak self] in
            var error: NSDictionary?
            let url = NSAppleScript(source: source)?.executeAndReturnError(&error).stringValue
            DispatchQueue.main.async {
                guard let self else { return }
                guard let url, let host = URL(string: url)?.host?.lowercased() else {
                    if error != nil { Diagnostics.note("distraction: couldn't read browser tab (\(error?["NSAppleScriptErrorNumber"] ?? "?"))") }
                    return
                }
                if let site = DistractionGuard.sites.first(where: { host == $0 || host.hasSuffix("." + $0) }) {
                    self.report(site)
                } else {
                    self.lastAllowed = app
                }
            }
        }
    }

    private func report(_ name: String) {
        // At most one nudge per site or app every 90 seconds.
        if let last = lastNudged[name], Date().timeIntervalSince(last) < 90 { return }
        lastNudged[name] = Date()
        Diagnostics.note("distraction: \(name)")
        hit.send(Hit(name: name, returnTo: lastAllowed))
    }
}

// MARK: - Screenshots to the shelf

/// Puts each new screenshot on the shelf, and optionally moves it out of the save folder.
///
/// Only captures created after the folder was first read successfully are added. An unreadable
/// folder never becomes a baseline, a folder that changes (or becomes readable again) is
/// re-baselined without importing what's already in it, and a read that finishes after the
/// folder changed is discarded.
final class ScreenshotWatcher {
    let captured = PassthroughSubject<URL, Never>()
    private var timer: Timer?

    private var known: Set<String>?
    private var baselineDate: Date?
    private var watchedPath: String?
    private var generation = 0
    private var unreadableReported = false

    /// Diagnostics only: watch this folder instead of the real screenshot location.
    var overrideFolder: URL? {
        didSet { resetBaseline(reason: "folder override changed") }
    }

    var folder: URL {
        if let overrideFolder { return overrideFolder }
        let defaults = UserDefaults(suiteName: "com.apple.screencapture")
        if let path = defaults?.string(forKey: "location"), !path.isEmpty {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
        }
        return FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0]
    }

    var isBaselined: Bool { known != nil }

    /// Screenshots already sent to the shelf (original and moved paths), so the folder check and
    /// Spotlight never add the same one twice.
    private var imported = Set<String>()
    private var query: NSMetadataQuery?
    private let launched = Date()

    func start() {
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.check() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        check()
        startSpotlight()
    }

    /// Spotlight finds screenshots wherever they're saved (a custom folder, a Screenshots folder
    /// on the Desktop…), which the folder check alone can miss. Only ones made after Isla started count.
    private func startSpotlight() {
        let query = NSMetadataQuery()
        query.predicate = NSPredicate(format: "kMDItemIsScreenCapture == 1 AND kMDItemFSCreationDate >= %@", launched as NSDate)
        query.searchScopes = [NSMetadataQueryUserHomeScope]
        for name in [Notification.Name.NSMetadataQueryDidFinishGathering, .NSMetadataQueryDidUpdate] {
            NotificationCenter.default.addObserver(forName: name, object: query, queue: .main) { [weak self] _ in
                self?.spotlightChanged()
            }
        }
        query.start()
        self.query = query
    }

    private func spotlightChanged() {
        guard let query, Prefs.bool(Prefs.screenshotShelf), overrideFolder == nil else { return }
        query.disableUpdates()
        defer { query.enableUpdates() }
        for case let item as NSMetadataItem in query.results {
            guard let path = item.value(forAttribute: NSMetadataItemPathKey) as? String,
                  !imported.contains(path), FileManager.default.fileExists(atPath: path) else { continue }
            let name = (path as NSString).lastPathComponent
            guard !name.hasPrefix(".") else { continue }
            Diagnostics.note("screenshots: Spotlight found \(name) in \((path as NSString).deletingLastPathComponent)")
            send(URL(fileURLWithPath: path))
        }
    }

    private func send(_ url: URL) {
        imported.insert(url.path)
        let final = relocate(url)
        imported.insert(final.path)
        captured.send(final)
    }

    var summary: String {
        "screenshots: watching \(folder.path); imported \(imported.count); spotlight results \(query?.resultCount ?? -1)"
    }

    /// Diagnostics: where macOS says it saves screenshots, and where recent ones actually are.
    /// Uses no watcher state, so it can run off the main thread.
    static func describeLocation() -> [String] {
        func run(_ path: String, _ args: [String]) -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = args
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            guard (try? process.run()) != nil else { return "" }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(data: data, encoding: .utf8) ?? ""
        }
        var lines: [String] = []
        lines.append("screenshots: macOS setting: " + run("/usr/bin/defaults", ["read", "com.apple.screencapture"])
            .replacingOccurrences(of: "\n", with: " "))
        let found = run("/usr/bin/mdfind", ["-onlyin", NSHomeDirectory(),
                                            "kMDItemIsScreenCapture == 1 && kMDItemFSCreationDate >= $time.today(-3)"])
            .split(separator: "\n").map(String.init)
        let folders = Dictionary(grouping: found) { ($0 as NSString).deletingLastPathComponent }
        lines.append("screenshots: \(found.count) made in the last 3 days, in: " +
                     folders.map { "\($0.key) (\($0.value.count))" }.joined(separator: ", "))
        return lines
    }

    private func resetBaseline(reason: String) {
        generation += 1
        known = nil
        baselineDate = nil
        Diagnostics.note("screenshots: baseline cleared (\(reason))")
    }

    private func check() {
        guard Prefs.bool(Prefs.screenshotShelf) || overrideFolder != nil else { return }
        let folder = self.folder
        // The save location can change (macOS setting or the test override): start over.
        if watchedPath != folder.path {
            watchedPath = folder.path
            resetBaseline(reason: "now watching \(folder.path)")
        }
        let token = generation
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let listing: Set<String>?
            do {
                listing = Set(try FileManager.default.contentsOfDirectory(atPath: folder.path))
            } catch {
                listing = nil
            }
            DispatchQueue.main.async {
                self?.finishCheck(folder: folder, token: token, listing: listing)
            }
        }
    }

    private func finishCheck(folder: URL, token: Int, listing: Set<String>?) {
        // A read that started before the folder or baseline changed is stale.
        guard token == generation, folder.path == watchedPath else { return }

        guard let names = listing else {
            // Unreadable (no permission yet, or missing): no baseline, so that when it becomes
            // readable its existing contents are baselined rather than imported.
            if known != nil { resetBaseline(reason: "folder became unreadable") }
            if !unreadableReported {
                unreadableReported = true
                Diagnostics.note("screenshots: cannot read \(folder.path); waiting")
            }
            return
        }
        unreadableReported = false

        guard let previous = known, let since = baselineDate else {
            known = names
            baselineDate = Date()
            Diagnostics.note("screenshots: baseline \(folder.path) (\(names.count) items, none imported)")
            return
        }
        known = names

        for name in names.subtracting(previous) where !name.hasPrefix(".") {
            let url = folder.appendingPathComponent(name)
            guard !imported.contains(url.path), ScreenshotWatcher.isScreenCapture(url) else { continue }
            // Belt and braces: only captures created after the baseline was taken.
            let created = (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
            guard created >= since.addingTimeInterval(-2) else {
                Diagnostics.note("screenshots: skipped older capture \(name)")
                continue
            }
            send(url)
        }
    }

    /// macOS marks screenshots and screen recordings with this extended attribute.
    static func isScreenCapture(_ url: URL) -> Bool {
        getxattr(url.path, "com.apple.metadata:kMDItemIsScreenCapture", nil, 0, 0, 0) > 0
    }

    private func relocate(_ url: URL) -> URL {
        guard overrideFolder == nil, Prefs.bool(Prefs.screenshotMove) else { return url }
        let pictures = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Screenshots", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: pictures, withIntermediateDirectories: true)
            var target = pictures.appendingPathComponent(url.lastPathComponent)
            var counter = 2
            while FileManager.default.fileExists(atPath: target.path) {
                let base = url.deletingPathExtension().lastPathComponent
                target = pictures.appendingPathComponent("\(base) \(counter).\(url.pathExtension)")
                counter += 1
            }
            try FileManager.default.moveItem(at: url, to: target)
            return target
        } catch {
            Diagnostics.note("screenshots: move failed \(error.localizedDescription)")
            return url
        }
    }
}
