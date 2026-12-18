import Foundation

// Read-only reader for the "app-card" contract, version 1.
//
// An app such as Project APEX writes a small status card, `{app id}.card.json`, and a companion
// like Isla shows it without knowing anything else about the app. The card is a summary, never a
// data store: Isla only reads it, never writes it, and never follows its links on its own.
//
// Reader rules from the contract (APEX `AppCardJson.TryRead`):
// - reject another schema, a version below 1 or above the one supported, a missing `app.id` or a
//   missing `generatedAt`, and anything that is not well-formed JSON: the card is "unavailable";
// - label the card stale after `validUntil`;
// - tolerate unknown fields and skip unknown item kinds.
//
// This file uses Foundation only, so the tests can run it without the rest of Isla.

struct AppCard: Decodable, Equatable {
    static let schemaName = "app-card"
    static let supportedVersion = 1

    struct App: Decodable, Equatable {
        var id = ""
        var name = ""
        var version = ""
        /// Link that opens or focuses the app. Isla shows it but does not follow it (see `AppCardSource`).
        var open = ""
    }

    struct Action: Decodable, Equatable {
        var id = ""
        var label = ""
        var link = ""
    }

    enum Kind: String {
        case nextAction = "next-action"
        case progress
        case timer
        case summary
        case milestone
    }

    struct Item: Decodable, Equatable {
        var id = ""
        /// Kept as text so a card with a kind this reader doesn't know still loads; see `knownKind`.
        var kind = ""
        var label = ""
        var title = ""
        var detail: String?
        /// When the underlying event happened (match played, milestone reached).
        var at: Date?
        // progress
        var value: Double?
        var target: Double?
        var unit: String?
        // timer
        /// "running", "paused" or "none".
        var state: String?
        /// Active seconds as of `elapsedAt`. While running, add the time since `elapsedAt`.
        var elapsedSeconds: Double?
        var elapsedAt: Date?
        var plannedSeconds: Double?
        var actions: [Action] = []

        var knownKind: Kind? { Kind(rawValue: kind) }
        var isRunning: Bool { knownKind == .timer && state == "running" }
    }

    var schema: String
    var schemaVersion: Int
    var app: App
    var generatedAt: Date
    /// After this time the card is stale. A card without one is treated as stale straight away.
    var validUntil: Date?
    /// True while the publishing app is open.
    var appOpen = false
    var items: [Item] = []
    var actions: [Action] = []

    /// Items this reader knows how to draw, in the order the app wrote them.
    var knownItems: [Item] { items.filter { $0.knownKind != nil } }
}

// Decoding mirrors System.Text.Json's behaviour in APEX: a missing or null field takes its default,
// a field of the wrong type rejects the whole card.
extension AppCard {
    private enum Keys: String, CodingKey {
        case schema, schemaVersion, app, generatedAt, validUntil, appOpen, items, actions
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        schema = try c.decodeIfPresent(String.self, forKey: .schema) ?? ""
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 0
        app = try c.decodeIfPresent(App.self, forKey: .app) ?? App()
        guard let generated = try c.decodeIfPresent(Date.self, forKey: .generatedAt) else {
            throw DecodingError.valueNotFound(Date.self, .init(codingPath: [Keys.generatedAt], debugDescription: "generatedAt is required"))
        }
        generatedAt = generated
        validUntil = try c.decodeIfPresent(Date.self, forKey: .validUntil)
        appOpen = try c.decodeIfPresent(Bool.self, forKey: .appOpen) ?? false
        items = try c.decodeIfPresent([Item].self, forKey: .items) ?? []
        actions = try c.decodeIfPresent([Action].self, forKey: .actions) ?? []
    }
}

extension AppCard.App {
    private enum Keys: String, CodingKey { case id, name, version, open }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        version = try c.decodeIfPresent(String.self, forKey: .version) ?? ""
        open = try c.decodeIfPresent(String.self, forKey: .open) ?? ""
    }
}

extension AppCard.Action {
    private enum Keys: String, CodingKey { case id, label, link }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? ""
        link = try c.decodeIfPresent(String.self, forKey: .link) ?? ""
    }
}

extension AppCard.Item {
    private enum Keys: String, CodingKey {
        case id, kind, label, title, detail, at, value, target, unit, state, elapsedSeconds, elapsedAt, plannedSeconds, actions
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? ""
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? ""
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        detail = try c.decodeIfPresent(String.self, forKey: .detail)
        at = try c.decodeIfPresent(Date.self, forKey: .at)
        value = try c.decodeIfPresent(Double.self, forKey: .value)
        target = try c.decodeIfPresent(Double.self, forKey: .target)
        unit = try c.decodeIfPresent(String.self, forKey: .unit)
        state = try c.decodeIfPresent(String.self, forKey: .state)
        elapsedSeconds = try c.decodeIfPresent(Double.self, forKey: .elapsedSeconds)
        elapsedAt = try c.decodeIfPresent(Date.self, forKey: .elapsedAt)
        plannedSeconds = try c.decodeIfPresent(Double.self, forKey: .plannedSeconds)
        actions = try c.decodeIfPresent([AppCard.Action].self, forKey: .actions) ?? []
    }
}

// MARK: - Reading

/// Why a card can't be shown. Every case falls back to the same quiet "unavailable" card.
enum AppCardProblem: Equatable {
    /// No card file. On this Mac that is the normal case for an app that runs on another computer.
    case missing
    /// The file exists but couldn't be read, or is too large to be a status card.
    case unreadable
    /// Not a valid card: malformed JSON, another schema, a missing app id or time, or another app's card.
    case invalid
    /// A card from a newer version of the contract than this Isla understands.
    case newerVersion(Int)
}

/// What a card currently says about its app, worked out at a given moment.
enum AppCardState: Equatable {
    /// The app is open and the card is within its validity window.
    case current
    /// The app has closed; the card is still within its validity window.
    case closed
    /// The card is past its `validUntil`. Shown dimmed and labelled, with timers frozen.
    case stale
    case unavailable(AppCardProblem)
}

/// The result of reading one card file. The state depends on the time, so it is worked out when drawn.
struct AppCardReading: Equatable {
    let card: AppCard?
    let problem: AppCardProblem?

    static func unavailable(_ problem: AppCardProblem) -> AppCardReading { AppCardReading(card: nil, problem: problem) }

    func state(at now: Date) -> AppCardState {
        guard let card else { return .unavailable(problem ?? .invalid) }
        guard let until = card.validUntil, now <= until else { return .stale }
        return card.appOpen ? .current : .closed
    }
}

enum AppCardReader {
    /// A status card is a few kilobytes. Anything far larger is not one.
    static let maxBytes = 64 * 1024

    /// Validates and decodes a card. `expectedID`, when given, must match the card's `app.id`.
    static func read(_ data: Data, expectedID: String? = nil) -> AppCardReading {
        guard data.count <= maxBytes else { return .unavailable(.unreadable) }
        // Check the version on its own first, so a newer card says so rather than failing as invalid.
        if let header = try? JSONDecoder().decode(Header.self, from: data),
           header.schema == AppCard.schemaName, let version = header.schemaVersion, version > AppCard.supportedVersion {
            return .unavailable(.newerVersion(version))
        }
        guard let card = try? decoder.decode(AppCard.self, from: data),
              card.schema == AppCard.schemaName,
              (1...AppCard.supportedVersion).contains(card.schemaVersion),
              !card.app.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return .unavailable(.invalid) }
        if let expectedID, card.app.id != expectedID { return .unavailable(.invalid) }
        return AppCardReading(card: card, problem: nil)
    }

    /// Reads `{id}.card.json` from `folder`. Never throws: a card is optional.
    static func read(source: AppCardSource, in folder: URL) -> AppCardReading {
        guard AppCardSource.isValidID(source.id) else { return .unavailable(.invalid) }
        let url = folder.appendingPathComponent("\(source.id).card.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return .unavailable(.missing) }
        if let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber, size.intValue > maxBytes {
            return .unavailable(.unreadable)
        }
        guard let data = try? Data(contentsOf: url) else { return .unavailable(.unreadable) }
        return read(data, expectedID: source.id)
    }

    private struct Header: Decodable {
        var schema: String?
        var schemaVersion: Int?
    }

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            guard let date = AppCardDate.parse(text) else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Not an ISO 8601 time: \(text)"))
            }
            return date
        }
        return d
    }()
}

/// Parses the ISO 8601 times .NET writes for `DateTimeOffset`: "2026-12-18T19:58:12.3456789+00:00",
/// "2026-12-18T19:58:12Z" and so on. Fractions are cut to milliseconds before parsing, because
/// Foundation's parser does not accept seven digits on every macOS version.
enum AppCardDate {
    static func parse(_ text: String) -> Date? {
        var s = text.trimmingCharacters(in: .whitespaces)
        var hasFraction = false
        if let dot = s.firstIndex(of: ".") {
            var end = s.index(after: dot)
            while end < s.endIndex, s[end].isNumber { end = s.index(after: end) }
            let digits = s[s.index(after: dot)..<end]
            guard !digits.isEmpty else { return nil }
            let millis = String((digits + "000").prefix(3))
            s.replaceSubrange(dot..<end, with: "." + millis)
            hasFraction = true
        }
        let f = ISO8601DateFormatter()
        f.formatOptions = hasFraction ? [.withInternetDateTime, .withFractionalSeconds] : [.withInternetDateTime]
        return f.date(from: s)
    }
}

// MARK: - Where a card comes from

/// One app whose card Isla may show. Isla keeps only this configuration and never the app's data.
struct AppCardSource: Equatable, Identifiable {
    /// The app's card id, also its file name: "{id}.card.json".
    let id: String
    /// Shown when there is no card to take the name from.
    let name: String
    /// SF Symbol for the card's header.
    let symbol: String
    /// The computer the app runs on, when it isn't this Mac.
    let device: String?
    /// Whether Isla may follow the card's links. Off for an app on another computer until there is an
    /// approved way to send actions there: an `apex://` link means nothing on this Mac.
    let actionsAvailable: Bool

    /// Project APEX runs on the Windows PC CHALLENGER. Its actions stay off on the Mac.
    static let apex = AppCardSource(id: "apex", name: "Project APEX", symbol: "scope", device: "CHALLENGER", actionsAvailable: false)

    static let all: [AppCardSource] = [.apex]

    /// Ids become file names, so only lowercase letters, digits and dashes are allowed.
    static func isValidID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64 && id.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" }
    }

    /// Why an action can't be used, for its tooltip. Nil when actions are available.
    var actionsUnavailableReason: String? {
        guard !actionsAvailable else { return nil }
        if let device { return "Runs on \(device). Isla can't send actions there until a cross-device connection is approved." }
        return "Actions are off for this app."
    }
}

// MARK: - Presenting values

enum AppCardFormat {
    /// Active time of a timer item at `now`. Running timers count on from `elapsedAt`, except on a
    /// stale card, where the last written value is shown as it was.
    static func elapsed(_ item: AppCard.Item, at now: Date, state: AppCardState) -> TimeInterval? {
        guard let base = item.elapsedSeconds, base >= 0 else { return nil }
        let live = state == .current || state == .closed
        if item.isRunning, live, let since = item.elapsedAt, now > since {
            return base + now.timeIntervalSince(since)
        }
        return base
    }

    /// "4:05" or "1:02:09".
    static func clock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    /// "30m", "1h 30m".
    static func minutes(_ seconds: TimeInterval) -> String {
        let total = max(0, Int((seconds / 60).rounded()))
        let h = total / 60, m = total % 60
        if h == 0 { return "\(m)m" }
        return m == 0 ? "\(h)h" : "\(h)h \(m)m"
    }

    /// Share of a progress item's target reached, from 0 to 1. Nil without a positive target.
    static func fraction(_ item: AppCard.Item) -> Double? {
        guard let value = item.value, let target = item.target, target > 0, value.isFinite, target.isFinite else { return nil }
        return min(max(value / target, 0), 1)
    }

    /// "just now", "5m ago", "3h ago", "2d ago".
    static func age(of date: Date, at now: Date) -> String {
        let seconds = now.timeIntervalSince(date)
        if seconds < 60 { return "just now" }
        if seconds < 3600 { return "\(Int(seconds / 60))m ago" }
        if seconds < 86400 { return "\(Int(seconds / 3600))h ago" }
        return "\(Int(seconds / 86400))d ago"
    }
}
