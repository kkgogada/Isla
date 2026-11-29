import QuickLookThumbnailing
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Player

/// Everything a player card needs, whichever source it comes from.
struct PlayerCardData {
    struct SideButton {
        var symbol: String
        var active: Bool?
        var action: () -> Void
    }

    var title: String
    var subtitle: String
    var artwork: NSImage?
    var badge: NSImage?
    var badgeSymbol: String?
    var tint: Color
    var isPlaying: Bool
    var duration: Double
    var elapsed: (Date) -> Double
    var toggle: () -> Void
    var next: () -> Void
    var previous: () -> Void
    var seek: (Double) -> Void
    var open: () -> Void
    var openHelp: String
    var leading: SideButton?
    var trailing: SideButton?
}

/// The Home tab's player: one card per audio source, switched with a two-finger sideways swipe.
struct HomePlayer: View {
    @ObservedObject var model: NotchViewModel
    @ObservedObject var media: NowPlayingService
    @ObservedObject var spotify: WebPlayer
    @ObservedObject var books: AudiobookService
    @AppStorage(Prefs.artworkTint) private var artworkTint = true

    init(model: NotchViewModel) {
        self.model = model
        self.media = model.media
        self.spotify = model.spotify
        self.books = model.audiobooks
    }

    var body: some View {
        let sources = model.sources
        VStack(spacing: 4) {
            if let source = model.activeSource {
                PlayerCard(data: data(for: source))
                    .id(source)
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
            } else if media.adapterMissing {
                placeholder(symbol: "exclamationmark.triangle", text: "Media bridge missing from this build")
            } else {
                placeholder(symbol: "music.note", text: "Nothing playing")
            }

            if sources.count > 1 {
                HStack(spacing: 5) {
                    ForEach(Array(sources.enumerated()), id: \.offset) { _, source in
                        Capsule()
                            .fill(Color.white.opacity(source == model.activeSource ? 0.85 : 0.25))
                            .frame(width: source == model.activeSource ? 14 : 5, height: 5)
                    }
                }
                .frame(height: 6)
                .help("Swipe sideways with two fingers to switch source")
            }
        }
    }

    private func data(for source: PlayerSource) -> PlayerCardData {
        switch source {
        case .system:
            return PlayerCardData(
                title: media.title,
                subtitle: media.artist.isEmpty ? (media.appName ?? " ") : media.artist,
                artwork: media.artwork, badge: media.appIcon, badgeSymbol: nil,
                tint: artworkTint ? media.accent : .white,
                isPlaying: media.isPlaying, duration: media.duration,
                elapsed: { media.elapsed(at: $0) },
                toggle: { media.togglePlayPause() }, next: { media.next() }, previous: { media.previous() },
                seek: { media.seek(to: $0) },
                open: {
                    if media.bundleID != Bundle.main.bundleIdentifier { model.close() }
                    media.openSourceApp()
                },
                openHelp: media.appName.map { "Go to \($0)" } ?? "Go to the player",
                leading: .init(symbol: "shuffle", active: media.shuffleMode != 1) { media.toggleShuffle() },
                trailing: .init(symbol: media.repeatMode == 2 ? "repeat.1" : "repeat", active: media.repeatMode != 1) {
                    media.cycleRepeat()
                })
        case .spotify:
            return PlayerCardData(
                title: spotify.title, subtitle: spotify.artist.isEmpty ? "Spotify" : spotify.artist,
                artwork: spotify.artwork, badge: nil, badgeSymbol: "music.note.list",
                tint: artworkTint ? spotify.accent : .white,
                isPlaying: spotify.isPlaying, duration: spotify.duration,
                elapsed: { spotify.elapsed(at: $0) },
                toggle: { spotify.togglePlayPause() }, next: { spotify.next() }, previous: { spotify.previous() },
                seek: { spotify.seek(to: $0) }, open: { model.open(tab: .spotify) },
                openHelp: "Go to the Spotify tab", leading: nil, trailing: nil)
        case .books:
            let book = books.current
            let author = book?.author ?? ""
            return PlayerCardData(
                title: books.currentChapter?.title ?? (book?.title ?? ""),
                subtitle: author.isEmpty ? (book?.title ?? "") : "\(book?.title ?? "") · \(author)",
                artwork: book?.artwork, badge: nil, badgeSymbol: "book.fill",
                tint: .white,
                isPlaying: books.isPlaying, duration: books.chapterDuration,
                elapsed: { _ in books.chapterElapsed },
                toggle: { books.togglePlayPause() }, next: { books.nextChapter() }, previous: { books.previousChapter() },
                seek: { target in
                    if books.chapterDuration > 0 { books.seek(toChapterFraction: target / books.chapterDuration) }
                },
                open: { model.open(tab: .books) },
                openHelp: "Go to the Audiobooks tab",
                leading: .init(symbol: "gobackward.15", active: nil) { books.skip(-AudiobookService.rewindSeconds) },
                trailing: .init(symbol: "goforward.30", active: nil) { books.skip(AudiobookService.forwardSeconds) })
        }
    }

    private func placeholder(symbol: String, text: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 24, weight: .medium))
            Text(text)
                .font(.system(size: 12, weight: .medium))
        }
        .foregroundStyle(.white.opacity(0.35))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct PlayerCard: View {
    var data: PlayerCardData

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            artwork
            VStack(alignment: .leading, spacing: 5) {
                // The title goes to the source too, like the artwork and the menu bar's player.
                VStack(alignment: .leading, spacing: 1) {
                    MarqueeText(text: data.title, font: .system(size: 14, weight: .semibold), color: .white)
                    MarqueeText(text: data.subtitle, font: .system(size: 12), color: .white.opacity(0.55))
                }
                .contentShape(Rectangle())
                .onTapGesture(perform: data.open)
                .help(data.openHelp)
                Scrubber(duration: data.duration, elapsed: data.elapsed, tint: data.tint, onSeek: data.seek)
                controls
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var artwork: some View {
        Button(action: data.open) {
            ArtworkView(image: data.artwork, cornerRadius: 14)
                .frame(width: 96, height: 96)
                .shadow(color: data.tint.opacity(data.artwork == nil ? 0 : 0.45), radius: 14, y: 4)
                .scaleEffect(data.isPlaying ? 1 : 0.9)
                .animation(.spring(response: 0.4, dampingFraction: 0.65), value: data.isPlaying)
                .overlay(alignment: .bottomTrailing) {
                    if let icon = data.badge {
                        Image(nsImage: icon)
                            .resizable()
                            .frame(width: 24, height: 24)
                            .offset(x: 6, y: 6)
                    } else if let symbol = data.badgeSymbol {
                        Image(systemName: symbol)
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 22, height: 22)
                            .background(Circle().fill(Color(white: 0.22)))
                            .overlay(Circle().stroke(Color.black, lineWidth: 2))
                            .offset(x: 6, y: 6)
                    }
                }
        }
        .buttonStyle(IslandButtonStyle())
        .help(data.openHelp)
    }

    private var controls: some View {
        HStack(spacing: 0) {
            side(data.leading)
            Spacer(minLength: 0)
            controlButton("backward.fill", size: 16, action: data.previous)
            Spacer(minLength: 0)
            controlButton(data.isPlaying ? "pause.fill" : "play.fill", size: 24, action: data.toggle)
            Spacer(minLength: 0)
            controlButton("forward.fill", size: 16, action: data.next)
            Spacer(minLength: 0)
            side(data.trailing)
        }
    }

    @ViewBuilder private func side(_ button: PlayerCardData.SideButton?) -> some View {
        if let button {
            controlButton(button.symbol, size: 13, active: button.active, plain: button.active == nil, action: button.action)
        } else {
            Color.clear.frame(width: 34, height: 30)
        }
    }

    private func controlButton(
        _ symbol: String, size: CGFloat, active: Bool? = nil, plain: Bool = true, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(plain ? Color.white : (active == true ? data.tint : Color.white.opacity(0.4)))
                .frame(width: 34, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(IslandButtonStyle())
    }
}

struct Scrubber: View {
    var duration: Double
    var elapsed: (Date) -> Double
    var tint: Color
    var onSeek: (Double) -> Void
    @State private var dragFraction: Double?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { context in
            let position = elapsed(context.date)
            let fraction = dragFraction ?? (duration > 0 ? position / duration : 0)

            VStack(spacing: 2) {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.16))
                        Capsule()
                            .fill(tint)
                            .frame(width: max(0, geo.size.width * CGFloat(min(max(fraction, 0), 1))))
                    }
                    .frame(height: dragFraction == nil ? 4 : 7)
                    .frame(maxHeight: .infinity, alignment: .center)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                guard duration > 0, geo.size.width > 0 else { return }
                                dragFraction = min(max(Double(value.location.x / geo.size.width), 0), 1)
                            }
                            .onEnded { value in
                                defer { dragFraction = nil }
                                guard duration > 0, geo.size.width > 0 else { return }
                                let target = min(max(Double(value.location.x / geo.size.width), 0), 1)
                                onSeek(target * duration)
                            }
                    )
                    .animation(.spring(response: 0.25, dampingFraction: 0.8), value: dragFraction == nil)
                }
                .frame(height: 12)

                HStack {
                    Text(formatClock(dragFraction.map { $0 * duration } ?? position))
                    Spacer()
                    Text(duration > 0 ? formatClock(duration) : "--:--")
                }
                .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                .foregroundStyle(.white.opacity(0.45))
            }
        }
    }
}

// MARK: - Side column (date, events, timer)

struct SideColumn: View {
    @ObservedObject var calendar: CalendarService
    @ObservedObject var timer: TimerService
    @ObservedObject var weather: WeatherService
    @ObservedObject var focus: FocusService
    var showSettings: () -> Void
    @AppStorage(Prefs.weatherFahrenheit) private var fahrenheit = true

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .top, spacing: 6) {
                Button {
                    calendar.openCalendarApp()
                } label: {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(Date().formatted(.dateTime.weekday(.wide)).uppercased())
                            .font(.system(size: 10, weight: .bold, design: .rounded))
                            .foregroundStyle(Color.red)
                        Text(Date().formatted(.dateTime.month(.abbreviated).day()))
                            .font(.system(size: 17, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(IslandButtonStyle())
                .help("Open calendar")

                Spacer(minLength: 0)
                weatherBlock
            }

            events
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            timerRow
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Weather

    @ViewBuilder private var weatherBlock: some View {
        if let reading = weather.reading {
            Button {
                weather.refresh(force: true)
            } label: {
                VStack(alignment: .trailing, spacing: 1) {
                    HStack(spacing: 5) {
                        Image(systemName: reading.symbol)
                            .symbolRenderingMode(.multicolor)
                            .font(.system(size: 16))
                        Text(degrees(reading.temperature))
                            .font(.system(size: 19, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white)
                    }
                    Text(detail(reading))
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.5))
                        .lineLimit(1)
                    if !reading.place.isEmpty {
                        Text(reading.place)
                            .font(.system(size: 9.5))
                            .foregroundStyle(.white.opacity(0.35))
                            .lineLimit(1)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(IslandButtonStyle())
            .help("\(reading.summary), feels like \(degrees(reading.feelsLike)). Click to refresh.")
        } else {
            switch weather.status {
            case .needsLocation, .cityNotFound:
                Button(action: showSettings) {
                    Label(weather.status == .cityNotFound ? "City not found" : "Set weather city", systemImage: "location.slash")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.7))
                        .padding(.horizontal, 8)
                        .frame(height: 22)
                        .background(Capsule().fill(Color.white.opacity(0.12)))
                        .contentShape(Capsule())
                }
                .buttonStyle(IslandButtonStyle())
            case .offline:
                Button {
                    weather.refresh(force: true)
                } label: {
                    Label("Weather offline", systemImage: "arrow.clockwise")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.5))
                        .contentShape(Rectangle())
                }
                .buttonStyle(IslandButtonStyle())
            default:
                Image(systemName: "cloud")
                    .font(.system(size: 15))
                    .foregroundStyle(.white.opacity(0.25))
            }
        }
    }

    private func degrees(_ value: Double) -> String { "\(Int(value.rounded()))°" }

    private func detail(_ reading: WeatherService.Reading) -> String {
        var parts = [reading.summary]
        if let high = reading.high, let low = reading.low {
            parts.append("\(degrees(high)) / \(degrees(low))")
        }
        return parts.joined(separator: " · ")
    }

    // MARK: Events

    @ViewBuilder private var events: some View {
        if calendar.authorized {
            if calendar.events.isEmpty {
                Text(calendar.hasCalendars ? "Nothing else today" : "No calendar account yet. Add one in Isla's settings.")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.4))
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Button {
                    calendar.openCalendarApp()
                } label: {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(calendar.events) { event in
                            HStack(spacing: 6) {
                                Capsule()
                                    .fill(event.color)
                                    .frame(width: 3, height: 22)
                                VStack(alignment: .leading, spacing: 0) {
                                    Text(event.title)
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(.white)
                                        .lineLimit(1)
                                    Text(event.isAllDay ? "All day" : event.start.formatted(date: .omitted, time: .shortened))
                                        .font(.system(size: 9.5))
                                        .foregroundStyle(.white.opacity(0.5))
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(IslandButtonStyle())
                .overlay(alignment: .topTrailing) {
                    if let link = calendar.events.first(where: { $0.joinURL != nil && $0.start.timeIntervalSinceNow < 900 })?.joinURL {
                        Button {
                            NSWorkspace.shared.open(link)
                        } label: {
                            Text("Join")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 9)
                                .frame(height: 20)
                                .background(Capsule().fill(Color.green))
                                .contentShape(Capsule())
                        }
                        .buttonStyle(IslandButtonStyle())
                    }
                }
            }
        } else if calendar.denied {
            Text("Calendar access is off for Isla in System Settings › Privacy & Security")
                .font(.system(size: 10))
                .foregroundStyle(.white.opacity(0.4))
                .fixedSize(horizontal: false, vertical: true)
        } else {
            Button {
                calendar.requestAccess()
            } label: {
                Label("Show today's events", systemImage: "calendar")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.8))
                    .padding(.horizontal, 9)
                    .frame(height: 24)
                    .background(Capsule().fill(Color.white.opacity(0.12)))
                    .contentShape(Capsule())
            }
            .buttonStyle(IslandButtonStyle())
        }
    }

    @ViewBuilder private var timerRow: some View {
        if timer.isRunning {
            HStack(spacing: 8) {
                Image(systemName: focus.isActive ? "scope" : "timer")
                    .font(.system(size: 12, weight: .semibold))
                Text(timer.text)
                    .font(.system(size: 15, weight: .semibold, design: .rounded).monospacedDigit())
                if focus.isActive {
                    Text("Focus")
                        .font(.system(size: 10, weight: .semibold))
                        .opacity(0.7)
                }
                Spacer(minLength: 0)
                Button {
                    focus.stop()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white.opacity(0.8))
                        .frame(width: 20, height: 20)
                        .background(Circle().fill(Color.white.opacity(0.14)))
                        .contentShape(Circle())
                }
                .buttonStyle(IslandButtonStyle())
                .help("End session")
            }
            .foregroundStyle(Color.orange)
            .frame(height: 24)
        } else {
            VStack(alignment: .leading, spacing: 4) {
            if focus.todayMinutes > 0 {
                Text("Focused today: \(focus.todayMinutes / 60 > 0 ? "\(focus.todayMinutes / 60)h " : "")\(focus.todayMinutes % 60)m")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.white.opacity(0.45))
            }
            HStack(spacing: 5) {
                Image(systemName: "scope")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.45))
                    .help("Start a focus session")
                ForEach([15, 25, 50], id: \.self) { minutes in
                    Button {
                        focus.start(minutes: minutes)
                    } label: {
                        Text("\(minutes)m")
                            .font(.system(size: 11, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white.opacity(0.85))
                            .frame(maxWidth: .infinity)
                            .frame(height: 24)
                            .background(Capsule().fill(Color.white.opacity(0.12)))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(IslandButtonStyle())
                }
            }
            }
        }
    }
}

// MARK: - Shelf

struct ShelfView: View {
    @ObservedObject var model: NotchViewModel
    @ObservedObject var shelf: ShelfStore

    init(model: NotchViewModel) {
        self.model = model
        self.shelf = model.shelf
    }

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(
                        Color.white.opacity(model.dropTargeted ? 0.7 : 0.18),
                        style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color.white.opacity(model.dropTargeted ? 0.1 : 0.03)))

                if shelf.items.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "tray.and.arrow.down")
                            .font(.system(size: 22, weight: .medium))
                        Text("Drop files here to keep them handy")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(.white.opacity(0.4))
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(shelf.items) { item in
                                ShelfItemView(item: item, shelf: shelf)
                            }
                        }
                        .padding(.horizontal, 10)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            VStack(spacing: 8) {
                sideButton("square.and.arrow.up", label: "AirDrop") { shelf.airDropAll() }
                sideButton("trash", label: "Clear") {
                    withAnimation(NotchViewModel.spring) { shelf.clear() }
                }
            }
            .disabled(shelf.items.isEmpty)
            .opacity(shelf.items.isEmpty ? 0.35 : 1)
        }
    }

    private func sideButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: symbol)
                    .font(.system(size: 14, weight: .semibold))
                Text(label)
                    .font(.system(size: 9.5, weight: .medium))
            }
            .foregroundStyle(.white.opacity(0.85))
            .frame(width: 62)
            .frame(maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white.opacity(0.1)))
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(IslandButtonStyle())
    }
}

struct ShelfItemView: View {
    let item: ShelfItem
    @ObservedObject var shelf: ShelfStore
    @State private var hovering = false
    @State private var preview: NSImage?

    var body: some View {
        VStack(spacing: 4) {
            Group {
                if let preview {
                    // A real preview, so screenshots and photos can be told apart.
                    Image(nsImage: preview)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.2), lineWidth: 0.5))
                } else {
                    Image(nsImage: item.icon)
                        .resizable()
                }
            }
            .frame(width: 64, height: 48)
            .task(id: item.id) { preview = await ShelfThumbnail.image(for: item.url) }
            Text(item.name)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.white.opacity(0.85))
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .frame(width: 76, height: 26, alignment: .top)
        }
        .padding(6)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.white.opacity(hovering ? 0.12 : 0)))
        .overlay(alignment: .topTrailing) {
            if hovering {
                Button {
                    withAnimation(NotchViewModel.spring) { shelf.remove(item) }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 18, height: 18)
                        .background(Circle().fill(Color(white: 0.32)))
                        .contentShape(Circle())
                }
                .buttonStyle(IslandButtonStyle())
                .offset(x: 2, y: -2)
            }
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(count: 2) { shelf.open(item) }
        .onDrag { NSItemProvider(contentsOf: item.url) ?? NSItemProvider() }
        .contextMenu {
            Button("Open") { shelf.open(item) }
            Button("Show in Finder") { shelf.reveal(item) }
            Divider()
            Button("Remove from Shelf") { shelf.remove(item) }
        }
        .help(item.name)
    }
}


/// Quick Look previews for shelf items, cached for the session.
enum ShelfThumbnail {
    @MainActor private static var cache: [String: NSImage] = [:]

    @MainActor
    static func image(for url: URL) async -> NSImage? {
        if let cached = cache[url.path] { return cached }
        let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 128, height: 96),
                                                   scale: NSScreen.main?.backingScaleFactor ?? 2,
                                                   representationTypes: .thumbnail)
        guard let thumbnail = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request) else {
            return nil
        }
        let image = thumbnail.nsImage
        cache[url.path] = image
        return image
    }
}
