import SwiftUI

// MARK: - Spotify (embedded web player)

struct SpotifyView: View {
    @ObservedObject var player: WebPlayer

    var body: some View {
        ZStack {
            WebPlayerView(player: player)

            if let failure = player.failure {
                VStack(spacing: 8) {
                    Image(systemName: "wifi.exclamationmark")
                        .font(.system(size: 24, weight: .medium))
                    Text("Couldn't load Spotify")
                        .font(.system(size: 13, weight: .semibold))
                    Text(failure)
                        .font(.system(size: 11))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.white.opacity(0.5))
                    Button {
                        player.reload()
                    } label: {
                        Text("Try Again")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .frame(height: 26)
                            .background(Capsule().fill(Color.white.opacity(0.16)))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(IslandButtonStyle())
                }
                .foregroundStyle(.white.opacity(0.8))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
            }
        }
        .onAppear {
            UserDefaults.standard.set(true, forKey: Prefs.spotifyUsed)
        }
        .onDisappear {
            player.park()
        }
    }
}

/// Back / home / reload for the web player, shown in the island's header.
struct WebControls: View {
    @ObservedObject var player: WebPlayer

    var body: some View {
        HStack(spacing: 2) {
            Rectangle()
                .fill(Color.white.opacity(0.15))
                .frame(width: 1, height: 14)
                .padding(.horizontal, 4)
            button("chevron.left", help: "Back") { player.goBack() }
                .opacity(player.canGoBack ? 1 : 0.35)
            button("arrow.clockwise", help: "Reload") { player.reload() }
            if player.isLoading {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.6)
                    .frame(width: 18, height: 18)
            }
        }
    }

    private func button(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.6))
                .frame(width: 24, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(IslandButtonStyle())
        .help(help)
    }
}

// MARK: - Audiobooks

struct BooksView: View {
    @ObservedObject var books: AudiobookService
    var showSettings: () -> Void
    @State private var picker: BookPicker?
    @State private var customMinutes = 20
    @State private var showHidden = false
    @State private var hovered: String?
    @State private var actionsFor: String?

    var body: some View {
        HStack(spacing: 14) {
            library
                .frame(width: 250)
                .frame(maxHeight: .infinity)
            RoundedRectangle(cornerRadius: 0.5)
                .fill(Color.white.opacity(0.1))
                .frame(width: 1)
                .padding(.vertical, 6)
            player
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear { books.loadLibraryIfNeeded() }
    }

    // MARK: Library list

    @ViewBuilder private var library: some View {
        switch books.status {
        case .scanning:
            message(symbol: "books.vertical", text: "Looking for your books…", showsFolderButton: false)
        case .notFound:
            message(symbol: "questionmark.folder", text: "Couldn't find BookPlayer's books on this Mac.", showsFolderButton: true)
        case .blocked:
            message(symbol: "lock", text: "macOS is blocking Isla from BookPlayer's files. Choose Allow when macOS asks, then reopen this tab. Or pick a folder of audiobooks.", showsFolderButton: true)
        case .empty:
            message(symbol: "books.vertical", text: "No audiobooks in this folder yet.", showsFolderButton: true)
        case .ready:
            VStack(alignment: .leading, spacing: 6) {
                if !seriesNames.isEmpty || hiddenCount > 0 {
                    libraryToolbar
                }
                ScrollView(.vertical, showsIndicators: false) {
                    // One gap between every top-level item, whether it's a book or a series.
                    LazyVStack(alignment: .leading, spacing: Self.itemGap) {
                        ForEach(entries) { entry in
                            switch entry {
                            case .book(let book):
                                row(book, height: 44, inSeries: false)
                                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .fill(Color.white.opacity(books.current?.id == book.id ? 0.13 : 0.04)))
                            case .series(let name, let list):
                                seriesCard(name, list)
                            }
                        }
                    }
                    .animation(NotchViewModel.spring, value: books.collapsedSeries)
                    .animation(NotchViewModel.spring, value: books.hiddenKeys)
                    .animation(NotchViewModel.spring, value: books.removedKeys)
                    .animation(NotchViewModel.spring, value: showHidden)
                }
            }
        }
    }

    // MARK: Library layout

    private static let itemGap: CGFloat = 6

    private enum LibraryEntry: Identifiable {
        case book(Audiobook)
        case series(String, [Audiobook])

        var id: String {
            switch self {
            case .book(let book): return book.id
            case .series(let name, _): return AudiobookService.seriesKey(name)
            }
        }
    }

    /// Standalone books and series, in library order. A series sits where its first book would.
    private var entries: [LibraryEntry] {
        var result: [LibraryEntry] = []
        var seriesAt: [String: Int] = [:]
        for book in books.books where !books.isRemoved(book) {
            if books.isHidden(book), !showHidden { continue }
            guard !book.group.isEmpty else {
                result.append(.book(book))
                continue
            }
            if let index = seriesAt[book.group], case .series(let name, var list) = result[index] {
                list.append(book)
                result[index] = .series(name, list)
            } else {
                seriesAt[book.group] = result.count
                result.append(.series(book.group, [book]))
            }
        }
        return result
    }

    private var seriesNames: [String] {
        var seen = Set<String>()
        return books.books.compactMap { book in
            guard !book.group.isEmpty, !books.isRemoved(book), seen.insert(book.group).inserted else { return nil }
            return book.group
        }
    }

    private var hiddenCount: Int {
        books.books.filter { !books.isRemoved($0) && books.isHidden($0) }.count
    }

    private var libraryToolbar: some View {
        let names = seriesNames
        let allCompact = !names.isEmpty && names.allSatisfy { books.isCollapsed(series: $0) }
        return HStack(spacing: 4) {
            Text("LIBRARY")
                .font(.system(size: 9, weight: .bold, design: .rounded))
                .foregroundStyle(.white.opacity(0.4))
            Spacer(minLength: 0)
            if !names.isEmpty {
                chip(allCompact ? "Expand series" : "Compact series",
                     symbol: allCompact ? "rectangle.expand.vertical" : "rectangle.compress.vertical",
                     active: false) {
                    books.setCollapsed(!allCompact, series: names)
                }
                .help(allCompact ? "Show every book in each series" : "Fold each series down to its title")
            }
            if hiddenCount > 0 {
                chip(showHidden ? "Done" : "Hidden \(hiddenCount)",
                     symbol: showHidden ? "checkmark" : "eye.slash",
                     active: showHidden) {
                    showHidden.toggle()
                    actionsFor = nil
                }
                .help(showHidden ? "Stop showing hidden books" : "Show hidden books so you can unhide them")
            }
        }
        .padding(.horizontal, 4)
        .frame(height: 18)
    }

    /// A series is one card: its books sit tight together inside it, closer than separate books do.
    private func seriesCard(_ name: String, _ list: [Audiobook]) -> some View {
        let collapsed = books.isCollapsed(series: name)
        let key = AudiobookService.seriesKey(name)
        let seriesHidden = books.hiddenKeys.contains(key)
        let playingHere = list.contains { $0.id == books.current?.id }
        return VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button {
                    books.setCollapsed(!collapsed, series: [name])
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(.white.opacity(0.5))
                            .rotationEffect(.degrees(collapsed ? 0 : 90))
                            .frame(width: 10)
                        if collapsed {
                            stackedArtwork(list)
                        }
                        VStack(alignment: .leading, spacing: 1) {
                            MarqueeText(text: name,
                                        font: .system(size: collapsed ? 11.5 : 10.5, weight: .semibold),
                                        color: .white.opacity(collapsed ? 1 : 0.75))
                            if collapsed {
                                Text(seriesSubtitle(list))
                                    .font(.system(size: 10))
                                    .foregroundStyle(.white.opacity(0.45))
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 0)
                        if collapsed, playingHere, actionsFor != key {
                            Image(systemName: books.isPlaying ? "speaker.wave.2.fill" : "pause.fill")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.7))
                        }
                        if !collapsed, actionsFor != key {
                            Text("\(list.count)")
                                .font(.system(size: 10, weight: .semibold, design: .rounded).monospacedDigit())
                                .foregroundStyle(.white.opacity(0.35))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(IslandButtonStyle())
                .help(collapsed ? "Show the books in this series" : "Fold this series down to its title")

                trailingActions(
                    key: key, hidden: seriesHidden,
                    hide: { books.setHidden(!seriesHidden, series: name) },
                    remove: { books.remove(series: name) })
            }
            .padding(.horizontal, 6)
            .frame(height: collapsed ? 38 : 24)
            .onHover { inside in hover(key, inside) }
            .opacity(seriesHidden ? 0.45 : 1)

            if !collapsed {
                VStack(spacing: 0) {
                    ForEach(list) { book in
                        row(book, height: 38, inSeries: true)
                    }
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(3)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.075)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.white.opacity(0.07), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    /// Up to three covers fanned out, so a folded series still reads as several books.
    private func stackedArtwork(_ list: [Audiobook]) -> some View {
        let covers = Array(list.prefix(3))
        return ZStack(alignment: .leading) {
            ForEach(Array(covers.enumerated().reversed()), id: \.element.id) { index, book in
                ArtworkView(image: book.artwork, cornerRadius: 5)
                    .frame(width: 28, height: 28)
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.black.opacity(0.5), lineWidth: 1))
                    .offset(x: CGFloat(index) * 4)
                    .opacity(index == 0 ? 1 : 0.7)
            }
        }
        .frame(width: 28 + CGFloat(max(0, covers.count - 1)) * 4, height: 28, alignment: .leading)
    }

    private func seriesSubtitle(_ list: [Audiobook]) -> String {
        let count = list.count == 1 ? "1 book" : "\(list.count) books"
        if let current = list.first(where: { $0.id == books.current?.id }) {
            return count + " · " + current.title
        }
        return count
    }

    private func row(_ book: Audiobook, height: CGFloat, inSeries: Bool) -> some View {
        let isCurrent = books.current?.id == book.id
        let hidden = books.isHidden(book)
        let artSize: CGFloat = inSeries ? 30 : 34
        return HStack(spacing: 0) {
            Button {
                books.select(book)
            } label: {
                HStack(spacing: 8) {
                    ArtworkView(image: book.artwork, cornerRadius: 6)
                        .frame(width: artSize, height: artSize)
                    VStack(alignment: .leading, spacing: 1) {
                        MarqueeText(text: book.title, font: .system(size: 11.5, weight: .medium), color: .white)
                        Text(subtitle(for: book))
                            .font(.system(size: 10))
                            .foregroundStyle(.white.opacity(0.45))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    if isCurrent, actionsFor != book.id {
                        Image(systemName: books.isPlaying ? "speaker.wave.2.fill" : "pause.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.7))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(IslandButtonStyle())

            trailingActions(
                key: book.id, hidden: hidden,
                hide: { books.setHidden(!hidden, book: book) },
                remove: { books.remove(book: book) })
        }
        .padding(.horizontal, 6)
        .frame(height: height)
        .background(
            RoundedRectangle(cornerRadius: inSeries ? 8 : 10, style: .continuous)
                .fill(Color.white.opacity(inSeries && isCurrent ? 0.12 : 0)))
        .opacity(hidden ? 0.45 : 1)
        .onHover { inside in hover(book.id, inside) }
    }

    /// The "…" button that appears on hover, and the Hide / Remove choices it opens, all inside the island.
    @ViewBuilder
    private func trailingActions(key: String, hidden: Bool, hide: @escaping () -> Void, remove: @escaping () -> Void) -> some View {
        if actionsFor == key {
            HStack(spacing: 4) {
                chip(hidden ? "Unhide" : "Hide", symbol: hidden ? "eye" : "eye.slash", active: false) {
                    actionsFor = nil
                    hide()
                }
                .help(hidden ? "Put it back in the list" : "Tuck it away. Show it again from Hidden at the top.")
                chip("Remove", symbol: "minus.circle", active: false) {
                    actionsFor = nil
                    remove()
                }
                .help("Take it out of Isla's list. The file isn't deleted; restore it in Settings → Audiobooks.")
                iconButton("xmark", help: "Cancel") { actionsFor = nil }
            }
            .padding(.leading, 4)
            .transition(.opacity)
        } else if hovered == key || (hidden && showHidden) {
            iconButton("ellipsis", help: "Hide or remove") { actionsFor = key }
                .transition(.opacity)
        }
    }

    private func hover(_ key: String, _ inside: Bool) {
        withAnimation(.easeOut(duration: 0.12)) {
            if inside { hovered = key } else if hovered == key { hovered = nil }
        }
    }

    private func chip(_ text: String, symbol: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: symbol)
                    .font(.system(size: 8.5, weight: .bold))
                Text(text)
                    .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                    .lineLimit(1)
                    .fixedSize()
            }
            .foregroundStyle(.white.opacity(active ? 1 : 0.8))
            .padding(.horizontal, 7)
            .frame(height: 18)
            .background(Capsule().fill(Color.white.opacity(active ? 0.22 : 0.12)))
            .contentShape(Capsule())
        }
        .buttonStyle(IslandButtonStyle())
    }

    private func iconButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.white.opacity(0.6))
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(IslandButtonStyle())
        .help(help)
    }

    private func subtitle(for book: Audiobook) -> String {
        var parts: [String] = []
        if !book.author.isEmpty { parts.append(book.author) }
        if let progress = books.progress(of: book) { parts.append(progress) }
        return parts.isEmpty ? " " : parts.joined(separator: " · ")
    }

    private func message(symbol: String, text: String, showsFolderButton: Bool) -> some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 22, weight: .medium))
            Text(text)
                .font(.system(size: 11, weight: .medium))
                .multilineTextAlignment(.center)
            if showsFolderButton {
                Button(action: showSettings) {
                    Text("Choose a Folder…")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.9))
                        .padding(.horizontal, 10)
                        .frame(height: 24)
                        .background(Capsule().fill(Color.white.opacity(0.14)))
                        .contentShape(Capsule())
                }
                .buttonStyle(IslandButtonStyle())
            }
        }
        .foregroundStyle(.white.opacity(0.4))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Player

    @ViewBuilder private var player: some View {
        if let book = books.current {
            if let picker {
                pickerPanel(picker)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 12) {
                        ArtworkView(image: book.artwork, cornerRadius: 12)
                            .frame(width: 64, height: 64)
                        VStack(alignment: .leading, spacing: 2) {
                            MarqueeText(text: book.title, font: .system(size: 14, weight: .semibold), color: .white)
                            if !book.author.isEmpty {
                                Text(book.author)
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.white.opacity(0.55))
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 0)
                    }

                    BookScrubber(
                        elapsed: books.chapterElapsed,
                        duration: books.chapterDuration,
                        onSeek: { books.seek(toChapterFraction: $0) })

                    HStack(spacing: 0) {
                        Spacer(minLength: 0)
                        control("backward.end.fill", size: 13, help: "Previous chapter") { books.previousChapter() }
                        control("gobackward.15", size: 18, help: "Back 15 seconds") { books.skip(-AudiobookService.rewindSeconds) }
                        control(books.isPlaying ? "pause.fill" : "play.fill", size: 24, help: "Play / Pause") { books.togglePlayPause() }
                        control("goforward.30", size: 18, help: "Forward 30 seconds") { books.skip(AudiobookService.forwardSeconds) }
                        control("forward.end.fill", size: 13, help: "Next chapter") { books.nextChapter() }
                        Spacer(minLength: 0)
                    }

                    // Speed on the left, the chapter in the middle, sleep on the right.
                    HStack(spacing: 8) {
                        pill(speedText(books.speed), symbol: "speedometer", active: books.speed != 1) { show(.speed) }
                            .help("Playback speed")
                        chapterPill
                        pill(books.sleepLabel ?? "Sleep", symbol: "moon.zzz.fill", active: books.sleep != .off) { show(.sleep) }
                            .help("Sleep timer")
                    }
                }
                .transition(.opacity)
            }
        } else {
            VStack(spacing: 8) {
                Image(systemName: "headphones")
                    .font(.system(size: 24, weight: .medium))
                Text("Pick a book to start listening")
                    .font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(.white.opacity(0.35))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func show(_ kind: BookPicker?) {
        withAnimation(NotchViewModel.spring) { picker = kind }
    }

    private func control(_ symbol: String, size: CGFloat, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 34)
                .contentShape(Rectangle())
        }
        .buttonStyle(IslandButtonStyle())
        .help(help)
    }

    private func pill(_ text: String, symbol: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(size: 10, weight: .semibold))
                Text(text)
                    .font(.system(size: 11, weight: .semibold, design: .rounded).monospacedDigit())
                    .lineLimit(1)
            }
            .foregroundStyle(active ? Color.orange : Color.white.opacity(0.8))
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(Capsule().fill(Color.white.opacity(0.12)))
            .contentShape(Capsule())
        }
        .buttonStyle(IslandButtonStyle())
        .fixedSize()
    }

    private var chapterPill: some View {
        Button {
            show(.chapters)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "list.bullet")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.5))
                Text(books.currentChapter?.title ?? "Loading…")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
                if books.chapters.count > 1 {
                    Text("\(books.chapterIndex + 1)/\(books.chapters.count)")
                        .font(.system(size: 10, weight: .semibold, design: .rounded).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.45))
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 26)
            .frame(maxWidth: .infinity)
            .background(Capsule().fill(Color.white.opacity(0.12)))
            .contentShape(Capsule())
        }
        .buttonStyle(IslandButtonStyle())
        .disabled(books.chapters.count < 2)
        .help("Chapters")
    }

    private func speedText(_ value: Float) -> String {
        let text = String(format: "%.2f", value)
            .replacingOccurrences(of: "0+$", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\\.$", with: "", options: .regularExpression)
        return text + "×"
    }

    // MARK: Pickers (drawn in the island, in place of system menus)

    private func pickerPanel(_ kind: BookPicker) -> some View {
        VStack(spacing: 8) {
            HStack {
                Text(kind.title)
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.white)
                Spacer()
                Button {
                    show(nil)
                } label: {
                    Text("Done")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .frame(height: 24)
                        .background(Capsule().fill(Color.white.opacity(0.16)))
                        .contentShape(Capsule())
                }
                .buttonStyle(IslandButtonStyle())
            }
            Group {
                switch kind {
                case .speed: speedPicker
                case .chapters: chapterPicker
                case .sleep: sleepPicker
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func chip(_ text: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(text)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(selected ? Color.black : Color.white.opacity(0.85))
                .frame(maxWidth: .infinity)
                .frame(height: 28)
                .background(Capsule().fill(selected ? Color.orange : Color.white.opacity(0.12)))
                .contentShape(Capsule())
        }
        .buttonStyle(IslandButtonStyle())
    }

    private func roundStep(_ text: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(text)
                .font(.system(size: 12, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .frame(width: 40, height: 32)
                .background(Capsule().fill(Color.white.opacity(0.14)))
                .contentShape(Capsule())
        }
        .buttonStyle(IslandButtonStyle())
        .help(help)
    }

    private var speedPicker: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                roundStep("−", help: "Slower by 0.05×") { books.nudgeSpeed(by: -0.05) }
                Text(speedText(books.speed))
                    .font(.system(size: 30, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundStyle(books.speed == 1 ? Color.white : Color.orange)
                    .frame(width: 120)
                roundStep("+", help: "Faster by 0.05×") { books.nudgeSpeed(by: 0.05) }
            }
            HStack(spacing: 5) {
                ForEach(AudiobookService.speeds, id: \.self) { value in
                    chip(speedText(value), selected: abs(value - books.speed) < 0.001) { books.setSpeed(value) }
                }
            }
        }
        .frame(maxHeight: .infinity)
    }

    private var chapterPicker: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(spacing: 2) {
                    ForEach(books.chapters) { chapter in
                        let isCurrent = chapter.id == books.chapterIndex
                        Button {
                            books.jump(to: chapter)
                            show(nil)
                        } label: {
                            HStack(spacing: 8) {
                                Text("\(chapter.id + 1)")
                                    .font(.system(size: 10, weight: .bold, design: .rounded).monospacedDigit())
                                    .foregroundStyle(isCurrent ? Color.orange : Color.white.opacity(0.4))
                                    .frame(width: 22, alignment: .trailing)
                                Text(chapter.title)
                                    .font(.system(size: 11.5, weight: isCurrent ? .semibold : .regular))
                                    .foregroundStyle(.white.opacity(isCurrent ? 1 : 0.85))
                                    .lineLimit(1)
                                Spacer(minLength: 0)
                                Text(formatClock(chapter.duration))
                                    .font(.system(size: 10, design: .rounded).monospacedDigit())
                                    .foregroundStyle(.white.opacity(0.4))
                            }
                            .padding(.horizontal, 8)
                            .frame(height: 28)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(isCurrent ? 0.14 : 0.04)))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(IslandButtonStyle())
                        .id(chapter.id)
                    }
                }
            }
            .onAppear { proxy.scrollTo(books.chapterIndex, anchor: .center) }
        }
    }

    private var sleepPicker: some View {
        VStack(spacing: 8) {
            HStack(spacing: 5) {
                ForEach(AudiobookService.sleepChoices, id: \.self) { minutes in
                    chip("\(minutes)m", selected: false) {
                        books.setSleep(minutes: minutes)
                        show(nil)
                    }
                }
            }
            HStack(spacing: 5) {
                chip("End of chapter", selected: books.sleep == .endOfChapter) {
                    books.sleepAtEndOfChapter()
                    show(nil)
                }
                chip("Off", selected: books.sleep == .off) {
                    books.setSleep(minutes: nil)
                    show(nil)
                }
            }
            // Custom: dial in any length, then set it.
            HStack(spacing: 6) {
                Text("Custom")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.5))
                Spacer(minLength: 0)
                roundStep("−5", help: "5 minutes less") { customMinutes = max(1, customMinutes - 5) }
                roundStep("−1", help: "1 minute less") { customMinutes = max(1, customMinutes - 1) }
                Text("\(customMinutes) min")
                    .font(.system(size: 15, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundStyle(.white)
                    .frame(width: 74)
                roundStep("+1", help: "1 minute more") { customMinutes = min(600, customMinutes + 1) }
                roundStep("+5", help: "5 minutes more") { customMinutes = min(600, customMinutes + 5) }
                Button {
                    books.setSleep(minutes: customMinutes)
                    show(nil)
                } label: {
                    Text("Set")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.black)
                        .frame(width: 44, height: 32)
                        .background(Capsule().fill(Color.orange))
                        .contentShape(Capsule())
                }
                .buttonStyle(IslandButtonStyle())
            }
            if let label = books.sleepLabel {
                Text("Sleeping in \(label)")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Color.orange)
            }
        }
        .frame(maxHeight: .infinity)
    }
}

enum BookPicker {
    case speed
    case chapters
    case sleep

    var title: String {
        switch self {
        case .speed: return "Playback speed"
        case .chapters: return "Chapters"
        case .sleep: return "Sleep timer"
        }
    }
}

struct BookScrubber: View {
    var elapsed: Double
    var duration: Double
    var onSeek: (Double) -> Void
    @State private var dragFraction: Double?

    var body: some View {
        let fraction = dragFraction ?? (duration > 0 ? elapsed / duration : 0)
        let shown = dragFraction.map { $0 * duration } ?? elapsed
        VStack(spacing: 2) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.16))
                    Capsule()
                        .fill(Color.white)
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
                            onSeek(min(max(Double(value.location.x / geo.size.width), 0), 1))
                        }
                )
            }
            .frame(height: 12)

            HStack {
                Text(formatClock(shown))
                Spacer()
                Text(duration > 0 ? "-" + formatClock(max(0, duration - shown)) : "--:--")
            }
            .font(.system(size: 9.5, weight: .medium).monospacedDigit())
            .foregroundStyle(.white.opacity(0.45))
        }
    }
}

// MARK: - Clipboard history

struct ClipboardView: View {
    @ObservedObject var store: ClipboardStore
    @ObservedObject var model: NotchViewModel
    @State private var copied: UUID?

    var body: some View {
        if store.items.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "doc.on.clipboard")
                    .font(.system(size: 22, weight: .medium))
                Text("Text you copy shows up here")
                    .font(.system(size: 12, weight: .medium))
                Text("Kept in memory only, and cleared when Isla quits")
                    .font(.system(size: 10))
            }
            .foregroundStyle(.white.opacity(0.4))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            HStack(alignment: .top, spacing: 10) {
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(spacing: 2) {
                        ForEach(store.items) { item in
                            row(item)
                        }
                    }
                }
                Button {
                    withAnimation(NotchViewModel.spring) { store.clear() }
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: "trash")
                            .font(.system(size: 14, weight: .semibold))
                        Text("Clear")
                            .font(.system(size: 9.5, weight: .medium))
                    }
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(width: 56, height: 52)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white.opacity(0.1)))
                    .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(IslandButtonStyle())
            }
        }
    }

    private func row(_ item: ClipItem) -> some View {
        Button {
            store.copy(item)
            copied = store.items.first?.id
            Haptics.tap()
            // Close first so the app you were using is in front, then paste into it.
            model.close()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { Paster.pasteIntoFrontApp() }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: copied == item.id ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(copied == item.id ? Color.green : Color.white.opacity(0.4))
                    .frame(width: 16)
                Text(item.text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ⏎ "))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.white.opacity(0.9))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
                Text(item.date.formatted(date: .omitted, time: .shortened))
                    .font(.system(size: 9.5))
                    .foregroundStyle(.white.opacity(0.35))
            }
            .padding(.horizontal, 8)
            .frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(0.06)))
            .contentShape(Rectangle())
        }
        .buttonStyle(IslandButtonStyle())
        .help("Click to paste this into the app you were using")
    }
}
