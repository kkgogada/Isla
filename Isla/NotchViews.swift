import SwiftUI
import UniformTypeIdentifiers

/// The notch silhouette: top corners flare outward into the screen edge, bottom corners round in.
struct NotchShape: Shape {
    var topRadius: CGFloat
    var bottomRadius: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(topRadius, bottomRadius) }
        set {
            topRadius = newValue.first
            bottomRadius = newValue.second
        }
    }

    func path(in rect: CGRect) -> Path {
        let top = min(topRadius, rect.width / 4, rect.height / 2)
        let bottom = min(bottomRadius, (rect.width - top * 2) / 2, rect.height - top)
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addQuadCurve(
            to: CGPoint(x: rect.minX + top, y: rect.minY + top),
            control: CGPoint(x: rect.minX + top, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.minX + top, y: rect.maxY - bottom))
        path.addQuadCurve(
            to: CGPoint(x: rect.minX + top + bottom, y: rect.maxY),
            control: CGPoint(x: rect.minX + top, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX - top - bottom, y: rect.maxY))
        path.addQuadCurve(
            to: CGPoint(x: rect.maxX - top, y: rect.maxY - bottom),
            control: CGPoint(x: rect.maxX - top, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX - top, y: rect.minY + top))
        path.addQuadCurve(
            to: CGPoint(x: rect.maxX, y: rect.minY),
            control: CGPoint(x: rect.maxX - top, y: rect.minY))
        path.closeSubpath()
        return path
    }
}

struct NotchRootView: View {
    @ObservedObject var model: NotchViewModel
    @ObservedObject var media: NowPlayingService
    @ObservedObject var timer: TimerService

    init(model: NotchViewModel) {
        self.model = model
        self.media = model.media
        self.timer = model.timer
    }

    var body: some View {
        let size = model.currentSize
        let top = model.topRadius
        let shape = NotchShape(topRadius: top, bottomRadius: model.bottomRadius)
        let isOpen = model.state == .open

        ZStack(alignment: .top) {
            shape.fill(Color.black)

            if isOpen {
                OpenView(model: model)
                    .padding(.horizontal, top)
                    .frame(width: size.width + top * 2, height: size.height)
                    .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .top)))
            } else {
                ClosedView(model: model)
                    .padding(.horizontal, top)
                    .transition(.opacity)
            }
        }
        .frame(width: size.width + top * 2, height: size.height, alignment: .top)
        .clipShape(shape)
        .shadow(color: .black.opacity(isOpen ? 0.45 : 0), radius: 16, y: 8)
        .contentShape(Rectangle())
        // On a display without a notch, hidden mode makes the stand-in pill invisible too.
        .opacity(model.hidden && !isOpen && !model.hasPhysicalNotch && !model.capturing && model.sneak == nil ? 0.02 : 1)
        .onTapGesture {
            // Hidden mode opens on a double-click only.
            let clicks = NSApp.currentEvent?.clickCount ?? 1
            if !isOpen, !model.capturing, !model.hidden || clicks >= 2 { model.open() }
        }
        .onDrop(of: [UTType.fileURL], isTargeted: $model.dropTargeted) { providers in
            model.shelf.add(providers: providers)
            model.open(tab: .shelf)
            return true
        }
        .onChange(of: model.dropTargeted) { _, targeted in
            if targeted { model.open(tab: .shelf) }
        }
        .animation(NotchViewModel.spring, value: size)
        .animation(NotchViewModel.spring, value: isOpen)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .ignoresSafeArea()
        .preferredColorScheme(.dark)
    }
}

// MARK: - Collapsed

struct ClosedView: View {
    @ObservedObject var model: NotchViewModel
    @ObservedObject var media: NowPlayingService
    @ObservedObject var timer: TimerService
    @ObservedObject var calendar: CalendarService
    @ObservedObject var downloads: DownloadWatcher
    @ObservedObject var focus: FocusService
    @AppStorage(Prefs.visualizer) private var showVisualizer = true
    @AppStorage(Prefs.artworkTint) private var artworkTint = true

    init(model: NotchViewModel) {
        self.model = model
        self.media = model.media
        self.timer = model.timer
        self.calendar = model.calendar
        self.downloads = model.downloads
        self.focus = model.focus
    }

    var body: some View {
        let height = model.notchSize.height
        VStack(spacing: 0) {
            // Re-evaluated twice a minute so the event countdown stays current.
            TimelineView(.periodic(from: .now, by: 30)) { _ in
                HStack(spacing: 0) {
                    leftEar
                        .frame(width: model.earWidth, height: height)
                    Spacer(minLength: 0)
                    rightEar
                        .frame(width: model.earWidth, height: height)
                }
                .frame(height: height)
                .opacity(model.hasActivity ? 1 : 0)
            }
            .frame(height: height)

            if model.capturing {
                CaptureField(model: model)
                    .frame(height: 44)
                    .padding(.horizontal, 14)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            } else if let device = model.deviceBanner {
                DeviceBannerView(device: device)
                    .frame(height: 88)
                    .padding(.horizontal, 14)
                    .transition(.opacity.combined(with: .scale(scale: 0.85, anchor: .top)))
            } else if let level = model.level {
                LevelRow(level: level)
                    .frame(height: 26)
                    .padding(.horizontal, 18)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            } else if let sneak = model.sneak {
                SneakRow(content: sneak)
                    .frame(height: 30)
                    .padding(.horizontal, 12)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    // Left ear: what it is. Right ear: how it's going. Timers outrank events, then downloads, then music.

    @ViewBuilder private var leftEar: some View {
        if timer.isRunning {
            Image(systemName: focus.isActive ? "scope" : "timer")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.orange)
        } else if model.showsMusic {
            ArtworkView(image: model.closedArtwork, cornerRadius: 5)
                .frame(width: model.notchSize.height - 10, height: model.notchSize.height - 10)
                .transition(.scale.combined(with: .opacity))
        } else if let event = model.upcomingEvent {
            Image(systemName: "calendar")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(event.color)
        } else if model.showsDownload {
            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Color.blue)
        }
    }

    @ViewBuilder private var rightEar: some View {
        if timer.isRunning {
            earText(timer.text, color: .orange)
        } else if let event = model.upcomingEvent {
            earText("\(max(1, Int((event.start.timeIntervalSinceNow / 60).rounded(.up))))m", color: .red)
        } else if model.showsDownload {
            earText(downloads.sizeText, color: .blue)
        } else if model.showsMusic, showVisualizer {
            VisualizerBars(playing: model.closedPlaying, color: artworkTint ? model.closedAccent : .white)
                .frame(height: 16)
        }
    }

    private func earText(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold, design: .rounded).monospacedDigit())
            .foregroundStyle(color)
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .padding(.horizontal, 2)
    }
}

/// The one-line field that drops out of the notch for quick capture.
struct CaptureField: View {
    @ObservedObject var model: NotchViewModel
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "square.and.pencil")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.purple)
            TextField("Capture a thought, then press Return", text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .foregroundStyle(.white)
                .focused($focused)
                .onSubmit {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    model.endCapture(saving: trimmed.isEmpty ? nil : trimmed)
                }
            Text("esc")
                .font(.system(size: 9, weight: .semibold, design: .rounded))
                .foregroundStyle(.white.opacity(0.35))
                .padding(.horizontal, 5)
                .frame(height: 16)
                .background(RoundedRectangle(cornerRadius: 4).fill(Color.white.opacity(0.1)))
        }
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { focused = true }
        }
    }
}

struct SneakRow: View {
    let content: SneakContent

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: content.symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(content.tint)
            Text(content.title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
            if let subtitle = content.subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)
            }
            if let title = content.actionTitle, let action = content.action {
                Button(action: action) {
                    Text(title)
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 10)
                        .frame(height: 22)
                        .background(Capsule().fill(content.tint))
                        .contentShape(Capsule())
                }
                .buttonStyle(IslandButtonStyle())
            }
        }
        .frame(maxWidth: .infinity)
    }
}

/// Lively bars for the collapsed island. They follow play state, not the audio signal itself.
struct VisualizerBars: View {
    var playing: Bool
    var color: Color
    var count = 5

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !playing)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            HStack(alignment: .center, spacing: 2) {
                ForEach(0..<count, id: \.self) { index in
                    Capsule()
                        .fill(color)
                        .frame(width: 2.5, height: height(index, t))
                }
            }
        }
    }

    private func height(_ index: Int, _ t: Double) -> CGFloat {
        guard playing else { return 3 }
        let i = Double(index)
        let fast = sin(t * (5.3 + i * 1.37) + i * 1.9)
        let slow = sin(t * (2.1 + i * 0.61) + i * 0.7)
        let level = (fast * 0.6 + slow * 0.4 + 1) / 2
        return 3 + CGFloat(level) * 12
    }
}

struct ArtworkView: View {
    var image: NSImage?
    var cornerRadius: CGFloat

    var body: some View {
        // The artwork is laid over a fixed square and cropped to it, so wide images such as
        // video thumbnails fill the square instead of spilling past it.
        Color.clear
            .overlay {
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    ZStack {
                        LinearGradient(
                            colors: [Color(white: 0.28), Color(white: 0.14)],
                            startPoint: .top, endPoint: .bottom)
                        Image(systemName: "music.note")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.55))
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

// MARK: - Expanded

struct OpenView: View {
    @ObservedObject var model: NotchViewModel
    @ObservedObject var battery: BatteryService
    @ObservedObject var shelf: ShelfStore
    @ObservedObject var downloads: DownloadWatcher

    init(model: NotchViewModel) {
        self.model = model
        self.battery = model.battery
        self.shelf = model.shelf
        self.downloads = model.downloads
    }

    var body: some View {
        VStack(spacing: 8) {
            header
                .frame(height: max(model.notchSize.height, 28))
            Group {
                switch model.tab {
                case .home:
                    HomeView(model: model)
                case .spotify:
                    SpotifyView(player: model.spotify)
                case .books:
                    BooksView(books: model.audiobooks, showSettings: model.showSettings)
                case .clipboard:
                    ClipboardView(store: model.clipboard, model: model)
                case .shelf:
                    ShelfView(model: model)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 16)
    }

    /// Room the camera housing takes in the middle of the header (a small divider without a notch).
    private var notchGap: CGFloat {
        model.hasPhysicalNotch ? model.notchSize.width + 10 : 22
    }

    private var header: some View {
        HStack(spacing: 0) {
            // Left of the notch: Home and everything you listen to.
            HStack(spacing: 6) {
                ForEach(NotchTab.listening, id: \.self) { tabButton($0) }
                if model.tab == .spotify {
                    WebControls(player: model.spotify)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity)

            ZStack {
                if !model.hasPhysicalNotch {
                    Rectangle()
                        .fill(Color.white.opacity(0.15))
                        .frame(width: 1, height: 14)
                }
            }
            .frame(width: notchGap)

            // Right of the notch: the clipboard and file shelf, then status and settings at the edge.
            HStack(spacing: 6) {
                ForEach(NotchTab.tools, id: \.self) { tabButton($0) }
                Spacer(minLength: 6)
                ViewThatFits(in: .horizontal) {
                    statusItems(batteryPercent: true)
                    statusItems(batteryPercent: false)
                }
            }
            .frame(maxWidth: .infinity)
        }
    }

    private func tabButton(_ tab: NotchTab) -> some View {
        Button {
            withAnimation(NotchViewModel.spring) { model.tab = tab }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: tab.symbol)
                    .font(.system(size: 11, weight: .semibold))
                if tab == .shelf, !shelf.items.isEmpty {
                    Text("\(shelf.items.count)")
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                }
            }
            .foregroundStyle(model.tab == tab ? Color.white : Color.white.opacity(0.45))
            .padding(.horizontal, 9)
            .frame(height: 22)
            .background(Capsule().fill(Color.white.opacity(model.tab == tab ? 0.16 : 0)))
            .contentShape(Capsule())
        }
        .buttonStyle(IslandButtonStyle())
        .help(tab.title)
    }

    /// Download, battery, capture and settings. The battery drops its percentage when space runs out.
    private func statusItems(batteryPercent: Bool) -> some View {
        HStack(spacing: 6) {
            if downloads.isActive {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 11, weight: .semibold))
                    Text(downloads.sizeText)
                        .font(.system(size: 11, weight: .medium, design: .rounded).monospacedDigit())
                }
                .foregroundStyle(Color.blue)
                .fixedSize()
                .help("Download in progress")
            }

            if battery.hasBattery {
                HStack(spacing: 4) {
                    if batteryPercent {
                        Text("\(battery.percent)%")
                            .font(.system(size: 11, weight: .medium, design: .rounded).monospacedDigit())
                    }
                    Image(systemName: battery.symbolName)
                        .font(.system(size: 13))
                }
                .foregroundStyle(battery.isPluggedIn ? Color.green : Color.white.opacity(0.6))
                .fixedSize()
                .help("\(battery.percent)%")
            }

            Button {
                model.hidden.toggle()
            } label: {
                Image(systemName: model.hidden ? "eye.slash.fill" : "eye")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(model.hidden ? Color.orange : Color.white.opacity(0.6))
                    .frame(width: 24, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(IslandButtonStyle())
            .help(model.hidden
                  ? "Hidden mode is on: Isla shows nothing until you double-click the notch. Click to turn off."
                  : "Hidden mode: show nothing until the notch is double-clicked")

            Button {
                model.beginCapture()
            } label: {
                Image(systemName: "square.and.pencil")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.6))
                    .frame(width: 24, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(IslandButtonStyle())
            .help("Quick capture to Obsidian (⌃⌥Space)")

            Button {
                model.showSettings()
            } label: {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.6))
                    .frame(width: 24, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(IslandButtonStyle())
        }
    }
}

struct HomeView: View {
    @ObservedObject var model: NotchViewModel

    var body: some View {
        HStack(alignment: .center, spacing: 18) {
            HomePlayer(model: model)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            RoundedRectangle(cornerRadius: 0.5)
                .fill(Color.white.opacity(0.1))
                .frame(width: 1)
                .padding(.vertical, 6)
            SideColumn(calendar: model.calendar, timer: model.timer, weather: model.weather, focus: model.focus, showSettings: model.showSettings)
                .frame(width: 214)
                .frame(maxHeight: .infinity)
        }
    }
}

// MARK: - Bluetooth connection banner

struct DeviceBannerView: View {
    let device: ConnectedDevice
    @State private var arrived = false

    var body: some View {
        Group {
            if device.hasSeparateBuds {
                buds
            } else {
                single
            }
        }
        .onAppear {
            withAnimation(.spring(response: 0.55, dampingFraction: 0.62).delay(0.12)) { arrived = true }
        }
    }

    private var caption: some View {
        VStack(spacing: 1) {
            Text(device.name)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
            Text("Connected")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(Color.green)
        }
    }

    /// Earbuds: left and right fly in from their own sides, each with its own charge ring.
    private var buds: some View {
        HStack(spacing: 0) {
            BatteryRing(symbol: device.leftSymbol, level: device.left, label: "L", filled: arrived)
                .offset(x: arrived ? 0 : -46)
                .opacity(arrived ? 1 : 0)
            Spacer(minLength: 6)
            VStack(spacing: 6) {
                caption
                if let level = device.caseLevel {
                    HStack(spacing: 4) {
                        Image(systemName: device.caseSymbol)
                            .font(.system(size: 11))
                        Text("\(level)%")
                            .font(.system(size: 10, weight: .semibold, design: .rounded).monospacedDigit())
                    }
                    .foregroundStyle(.white.opacity(0.6))
                    .opacity(arrived ? 1 : 0)
                }
            }
            Spacer(minLength: 6)
            BatteryRing(symbol: device.rightSymbol, level: device.right, label: "R", filled: arrived)
                .offset(x: arrived ? 0 : 46)
                .opacity(arrived ? 1 : 0)
        }
    }

    /// Everything else: the device pops in with rings radiating from it.
    private var single: some View {
        HStack(spacing: 14) {
            ZStack {
                ForEach(0..<2, id: \.self) { index in
                    Circle()
                        .stroke(Color.blue.opacity(arrived ? 0 : 0.7), lineWidth: 1.5)
                        .frame(width: 44, height: 44)
                        .scaleEffect(arrived ? 1.9 : 0.6)
                        .animation(
                            .easeOut(duration: 1.3).repeatCount(3, autoreverses: false).delay(Double(index) * 0.45),
                            value: arrived)
                }
                Image(systemName: device.symbol)
                    .font(.system(size: 24, weight: .medium))
                    .foregroundStyle(.white)
                    .scaleEffect(arrived ? 1 : 0.3)
                    .opacity(arrived ? 1 : 0)
            }
            .frame(width: 60, height: 60)

            VStack(alignment: .leading, spacing: 4) {
                Text(device.name)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                HStack(spacing: 8) {
                    Text("Connected")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color.green)
                    if let level = device.single ?? device.left ?? device.right {
                        Text("\(level)%")
                            .font(.system(size: 11, weight: .semibold, design: .rounded).monospacedDigit())
                            .foregroundStyle(.white.opacity(0.6))
                    }
                }
            }
            Spacer(minLength: 0)
        }
    }
}

/// One earbud inside a ring that fills to its charge.
struct BatteryRing: View {
    var symbol: String
    var level: Int?
    var label: String
    var filled: Bool

    private var color: Color {
        guard let level else { return .white.opacity(0.5) }
        return level <= 20 ? .red : (level <= 40 ? .yellow : .green)
    }

    var body: some View {
        VStack(spacing: 3) {
            ZStack {
                Circle()
                    .stroke(Color.white.opacity(0.14), lineWidth: 3.5)
                RingArc(progress: filled ? CGFloat(level ?? 0) / 100 : 0)
                    .stroke(color, style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                    .animation(.easeOut(duration: 0.9).delay(0.35), value: filled)
                    .animation(.easeOut(duration: 0.6), value: level)
                Image(systemName: symbol)
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(.white)
            }
            .frame(width: 52, height: 52)

            Text(level.map { "\(label)  \($0)%" } ?? label)
                .font(.system(size: 10, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(.white.opacity(0.65))
        }
    }
}

/// An arc that starts at twelve o'clock and sweeps clockwise.
struct RingArc: Shape {
    var progress: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard progress > 0 else { return path }
        path.addArc(
            center: CGPoint(x: rect.midX, y: rect.midY), radius: min(rect.width, rect.height) / 2,
            startAngle: .degrees(-90), endAngle: .degrees(-90 + 360 * Double(min(progress, 1))), clockwise: false)
        return path
    }
}
