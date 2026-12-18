import Combine
import SwiftUI

/// Holds the latest reading of each app's status card. Cards are read when the Apps tab appears,
/// never on a timer, and nothing is ever written. The view works out current, closed or stale
/// from the reading at the moment it draws.
final class AppCardStore: ObservableObject {
    @Published private(set) var readings: [String: AppCardReading] = [:]
    let sources = AppCardSource.all
    private let queue = DispatchQueue(label: "isla.appcards", qos: .utility)

    /// Where cards are read from: `~/Library/Application Support/AppCards`, or the folder in the
    /// `appCardFolder` default (for trying the fixtures). Nothing on this Mac writes there yet:
    /// APEX writes its card on CHALLENGER, and there is no approved way to bring it across.
    var folder: URL {
        let custom = UserDefaults.standard.string(forKey: Prefs.appCardFolder) ?? ""
        if !custom.isEmpty { return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true) }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return support.appendingPathComponent("AppCards", isDirectory: true)
    }

    /// For trying the fixtures: the `appCardClock` default sets "now" to a fixture's moment
    /// (e.g. 2026-12-18T20:00:00Z) at launch, and time runs on from there.
    private let clockOffset: TimeInterval = {
        guard let text = UserDefaults.standard.string(forKey: Prefs.appCardClock), let start = AppCardDate.parse(text) else { return 0 }
        return start.timeIntervalSinceNow
    }()

    var now: Date { Date().addingTimeInterval(clockOffset) }

    func reading(for source: AppCardSource) -> AppCardReading {
        readings[source.id] ?? .unavailable(.missing)
    }

    func refresh() {
        let folder = folder, sources = sources
        queue.async { [weak self] in
            var result: [String: AppCardReading] = [:]
            for source in sources { result[source.id] = AppCardReader.read(source: source, in: folder) }
            let read = result
            DispatchQueue.main.async {
                guard let self, self.readings != read else { return }
                self.readings = read
            }
        }
    }
}

// MARK: - Apps tab

struct AppsView: View {
    @ObservedObject var store: AppCardStore

    var body: some View {
        VStack(spacing: 8) {
            ForEach(store.sources) { source in
                AppCardView(source: source, reading: store.reading(for: source), clock: { store.now })
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear { store.refresh() }
    }
}

/// One app's compact, read-only status card.
struct AppCardView: View {
    let source: AppCardSource
    let reading: AppCardReading
    var clock: () -> Date = Date.init

    var body: some View {
        // Ticks every second only while a live timer is on screen; otherwise twice a minute so
        // "closed" turns into "stale" at the card's validUntil.
        TimelineView(.periodic(from: .now, by: hasLiveTimer ? 1 : 30)) { _ in
            let now = clock()
            let state = reading.state(at: now)
            VStack(alignment: .leading, spacing: 8) {
                header(state: state, now: now)
                if case .unavailable(let problem) = state {
                    unavailable(problem)
                } else if let card = reading.card {
                    tiles(card, state: state, now: now)
                        .opacity(state == .stale ? 0.5 : 1)
                    footer(card)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private var hasLiveTimer: Bool {
        reading.card?.items.contains { $0.isRunning } ?? false
    }

    private var name: String {
        let written = reading.card?.app.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return written.isEmpty ? source.name : written
    }

    // MARK: Header

    private func header(state: AppCardState, now: Date) -> some View {
        HStack(spacing: 8) {
            Image(systemName: source.symbol)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.white.opacity(0.85))
                .frame(width: 22, height: 22)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.white.opacity(0.12)))
            Text(name)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
            badge(state: state, now: now)
            Spacer(minLength: 6)
            if let card = reading.card, !card.app.open.isEmpty {
                ActionChip(label: "Open", reason: source.actionsUnavailableReason)
            }
        }
    }

    @ViewBuilder private func badge(state: AppCardState, now: Date) -> some View {
        let updated = reading.card.map { "updated \(AppCardFormat.age(of: $0.generatedAt, at: now))" } ?? ""
        switch state {
        case .current:
            StateBadge(text: "Live", color: .green, help: updated)
        case .closed:
            StateBadge(text: "Closed · \(updated)", color: .white.opacity(0.5), help: "\(name) is closed. This is what it showed when it closed.")
        case .stale:
            StateBadge(text: "Stale · \(updated)", color: .orange, help: "\(name) hasn't refreshed this card in time, so it may be out of date.")
        case .unavailable:
            StateBadge(text: "Unavailable", color: .white.opacity(0.35), help: "")
        }
    }

    // MARK: Body

    private func tiles(_ card: AppCard, state: AppCardState, now: Date) -> some View {
        HStack(alignment: .top, spacing: 8) {
            ForEach(Array(card.knownItems.prefix(4).enumerated()), id: \.offset) { _, item in
                AppCardTile(item: item, state: state, now: now, actionReason: source.actionsUnavailableReason)
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    @ViewBuilder private func footer(_ card: AppCard) -> some View {
        HStack(spacing: 6) {
            ForEach(Array(card.actions.prefix(3).enumerated()), id: \.offset) { _, action in
                ActionChip(label: action.label, reason: source.actionsUnavailableReason)
            }
            Spacer(minLength: 6)
            if let device = source.device, !source.actionsAvailable {
                Label("Read-only. Actions run on \(device).", systemImage: "lock.fill")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.35))
                    .lineLimit(1)
                    .help(source.actionsUnavailableReason ?? "")
            }
        }
    }

    private func unavailable(_ problem: AppCardProblem) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(unavailableTitle(problem))
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.6))
            Text(unavailableDetail(problem))
                .font(.system(size: 10.5))
                .foregroundStyle(.white.opacity(0.4))
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.05)))
    }

    private func unavailableTitle(_ problem: AppCardProblem) -> String {
        switch problem {
        case .missing: return source.device.map { "\(source.name) runs on \($0)" } ?? "No status from \(source.name) yet"
        case .unreadable: return "Couldn't read \(source.name)'s status"
        case .invalid: return "\(source.name)'s status isn't in a form Isla understands"
        case .newerVersion(let v): return "\(source.name) writes a newer status format (version \(v))"
        }
    }

    private func unavailableDetail(_ problem: AppCardProblem) -> String {
        switch problem {
        case .missing:
            return source.device == nil
                ? "Open \(source.name) and turn on its status card."
                : "Isla shows its status once there's an approved way to bring the card to this Mac. Nothing is synced or shared until then."
        case .unreadable, .invalid:
            return "\(source.name) itself is unaffected. Isla will try again next time this tab opens."
        case .newerVersion:
            return "Update Isla to show it. \(source.name) itself is unaffected."
        }
    }
}

// MARK: - Pieces

private struct AppCardTile: View {
    let item: AppCard.Item
    let state: AppCardState
    let now: Date
    let actionReason: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(item.label.uppercased())
                .font(.system(size: 9, weight: .bold, design: .rounded))
                .foregroundStyle(.white.opacity(0.45))
                .lineLimit(1)
            content
            Spacer(minLength: 4)
            if let action = item.actions.first {
                ActionChip(label: action.label, reason: actionReason)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.07)))
    }

    @ViewBuilder private var content: some View {
        switch item.knownKind {
        case .timer?:
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                if item.isRunning && state != .stale {
                    Circle().fill(Color.orange).frame(width: 6, height: 6)
                }
                Text(AppCardFormat.elapsed(item, at: now, state: state).map(AppCardFormat.clock) ?? "–")
                    .font(.system(size: 18, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundStyle(item.isRunning ? Color.orange : .white)
                if let planned = item.plannedSeconds, planned > 0 {
                    Text("/ \(AppCardFormat.minutes(planned))")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.45))
                }
            }
            line(item.title, size: 11, opacity: 0.85)
            if let detail = item.detail { line(detail, size: 10, opacity: 0.45) }
        case .progress?:
            line(item.title, size: 12.5, opacity: 1, weight: .semibold)
            if let fraction = AppCardFormat.fraction(item) {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.12))
                        Capsule().fill(Color.green).frame(width: max(4, geo.size.width * fraction))
                    }
                }
                .frame(height: 4)
                .padding(.top, 2)
            }
            if let detail = item.detail { line(detail, size: 10, opacity: 0.45) }
        default:
            Text(item.title)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            if let detail = item.detail { line(detail, size: 10, opacity: 0.5) }
            if let at = item.at { line(AppCardFormat.age(of: at, at: now), size: 9.5, opacity: 0.35) }
        }
    }

    private func line(_ text: String, size: CGFloat, opacity: Double, weight: Font.Weight = .regular) -> some View {
        Text(text)
            .font(.system(size: size, weight: weight))
            .foregroundStyle(.white.opacity(opacity))
            .lineLimit(1)
    }
}

private struct StateBadge: View {
    let text: String
    let color: Color
    let help: String

    var body: some View {
        Text(text)
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(color)
            .lineLimit(1)
            .padding(.horizontal, 7)
            .frame(height: 17)
            .background(Capsule().fill(color.opacity(0.14)))
            .help(help)
    }
}

/// An app's action, drawn but switched off while the app's actions are unavailable. Isla never
/// follows a card's link itself in this version: there is no enabled state yet.
private struct ActionChip: View {
    let label: String
    let reason: String?

    var body: some View {
        Text(label)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.white.opacity(0.35))
            .lineLimit(1)
            .padding(.horizontal, 8)
            .frame(height: 20)
            .background(Capsule().strokeBorder(Color.white.opacity(0.14)))
            .help(reason ?? label)
            .accessibilityLabel("\(label), unavailable")
    }
}
