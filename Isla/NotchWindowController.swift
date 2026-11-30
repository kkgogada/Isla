import AppKit
import Combine
import SwiftUI

final class NotchPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Lets the first click on the island act immediately even though the panel never becomes key.
final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Owns the transparent panel pinned to the top centre of the notch display, and decides
/// when the pointer is "on" the island. Outside that region the panel ignores the mouse
/// entirely, so the menu bar and windows underneath behave normally.
final class NotchWindowController {
    private let model: NotchViewModel
    private let panel: NotchPanel
    private var pollTimer: Timer?
    private var monitors: [Any] = []
    private var pointerInside = false
    private var buttonsWereDown = false
    private var dragCountAtMouseDown = 0
    private var scrollTotal: CGFloat = 0
    private var scrollAcross: CGFloat = 0
    private var scrollConsumed = false
    private var expanded = false
    private var shrinkWork: DispatchWorkItem?
    private var bag = Set<AnyCancellable>()

    init(model: NotchViewModel) {
        self.model = model
        panel = NotchPanel(
            contentRect: CGRect(origin: .zero, size: NotchViewModel.canvasSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isMovable = false
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 3)
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.ignoresMouseEvents = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.contentView = FirstMouseHostingView(rootView: NotchRootView(model: model))
    }

    func show() {
        reposition()
        panel.orderFrontRegardless()
        setUpKeyboard()

        // The panel only covers the area the island can occupy: a small strip around the notch
        // while collapsed, the full canvas while open. It grows before the open animation starts
        // and shrinks after the close animation has finished.
        model.$state
            .removeDuplicates()
            .sink { [weak self] state in
                guard let self else { return }
                self.shrinkWork?.cancel()
                if state == .open {
                    self.expanded = true
                    self.applyFrame()
                } else {
                    self.releaseKeyboard()
                    let work = DispatchWorkItem { [weak self] in
                        guard let self, self.model.state == .closed else { return }
                        self.expanded = false
                        self.applyFrame()
                    }
                    self.shrinkWork = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
                }
            }
            .store(in: &bag)

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.reposition()
        }

        // Polling keeps hover detection independent of any event-monitoring permission;
        // the monitors below only make it feel instant.
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in self?.evaluatePointer() }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer

        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .leftMouseDown, .leftMouseUp]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] _ in
            self?.evaluatePointer()
        }) {
            monitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
            self?.evaluatePointer()
            return event
        }) {
            monitors.append(local)
        }
        if let scroll = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel, handler: { [weak self] event in
            self?.handleScroll(event)
            return event
        }) {
            monitors.append(scroll)
        }
    }

    // MARK: Keyboard focus

    /// The island normally never takes the keyboard. The web player needs it for its search field,
    /// so a click inside that tab makes the panel key; closing hands the keyboard back.
    private func setUpKeyboard() {
        model.holdOpen = { [weak self] in self?.panel.isKeyWindow ?? false }

        if let down = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown, handler: { [weak self] event in
            if let self, event.window === self.panel, self.model.state == .open, self.model.tab == .spotify,
               !self.panel.isKeyWindow {
                self.panel.makeKey()
            }
            return event
        }) {
            monitors.append(down)
        }
        if let keys = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            if let self, event.keyCode == 53, self.panel.isKeyWindow {
                if self.model.capturing { self.model.endCapture(saving: nil) } else { self.model.close() }
                return nil
            }
            return event
        }) {
            monitors.append(keys)
        }
        NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: panel, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            if self.model.capturing {
                self.model.endCapture(saving: nil)
            } else if self.model.state == .open, !self.pointerInside {
                self.model.close()
            }
        }

        // Quick capture takes the keyboard while its field is up and gives it back afterwards.
        model.$capturing
            .removeDuplicates()
            .sink { [weak self] capturing in
                guard let self else { return }
                if capturing {
                    self.panel.ignoresMouseEvents = false
                    self.panel.makeKey()
                } else {
                    DispatchQueue.main.async { self.releaseKeyboard() }
                }
            }
            .store(in: &bag)

        // Full-screen apps: keep the island quiet until the pointer goes to it.
        let watcher = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in self?.updateFullScreen() }
        RunLoop.main.add(watcher, forMode: .common)
        fullScreenTimer = watcher
    }

    private var fullScreenTimer: Timer?

    /// Diagnostics: the top of the on-screen window list, as the full-screen check sees it.
    func describeWindows() -> [String] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return ["no list"] }
        var lines: [String] = ["front app \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "-") | visibleFrame \(String(describing: targetScreen?.visibleFrame))"]
        for info in list.prefix(28) {
            let owner = info[kCGWindowOwnerName as String] as? String ?? "?"
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1
            let bounds = info[kCGWindowBounds as String] as? [String: Any] ?? [:]
            let x = (bounds["X"] as? NSNumber)?.intValue ?? 0
            let y = (bounds["Y"] as? NSNumber)?.intValue ?? 0
            let w = (bounds["Width"] as? NSNumber)?.intValue ?? 0
            let h = (bounds["Height"] as? NSNumber)?.intValue ?? 0
            lines.append("win \(owner) L\(layer) \(x),\(y) \(w)x\(h)")
        }
        return lines
    }

    /// A full-screen Space is recognised by two things in the on-screen window list: the front app
    /// has a window filling the display below the notch, and the full-screen menu bar overlay exists.
    private func updateFullScreen() {
        guard let screen = targetScreen, !fullScreenCheckRunning else { return }
        let frame = screen.frame
        let inset = Double(screen.safeAreaInsets.top)
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        fullScreenCheckRunning = true
        // Listing every window on screen can take a while; keep it off the main thread.
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var fillsDisplay = false
            var overlayPresent = false
            let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
            if let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] {
                for info in list {
                    guard let bounds = info[kCGWindowBounds as String] as? [String: Any],
                          let width = (bounds["Width"] as? NSNumber)?.doubleValue,
                          let height = (bounds["Height"] as? NSNumber)?.doubleValue,
                          abs(width - Double(frame.width)) < 2 else { continue }
                    let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1
                    let owner = info[kCGWindowOwnerName as String] as? String ?? ""
                    let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value
                    if owner == "MenuBarAgent" { overlayPresent = true }
                    if layer == 0, pid == frontPID, height >= Double(frame.height) - inset - 2 { fillsDisplay = true }
                }
            }
            let fullScreen = fillsDisplay && overlayPresent
            DispatchQueue.main.async {
                guard let self else { return }
                self.fullScreenCheckRunning = false
                if self.model.suppressed != fullScreen {
                    Diagnostics.note("fullscreen: \(fullScreen)")
                    withAnimation(NotchViewModel.spring) { self.model.suppressed = fullScreen }
                }
            }
        }
    }

    private var fullScreenCheckRunning = false

    private func releaseKeyboard() {
        guard panel.isKeyWindow else { return }
        panel.orderOut(nil)
        panel.orderFrontRegardless()
    }

    // MARK: Diagnostics

    func diagnosticLines() -> [String] {
        let screen = targetScreen
        return [
            "screens \(NSScreen.screens.map { "\($0.frame) inset \($0.safeAreaInsets.top)" })",
            "target screen \(String(describing: screen?.frame)) aux L \(String(describing: screen?.auxiliaryTopLeftArea)) R \(String(describing: screen?.auxiliaryTopRightArea))",
            "panel frame \(panel.frame) key \(panel.isKeyWindow) visible \(panel.isVisible) ignoresMouse \(panel.ignoresMouseEvents) level \(panel.level.rawValue)",
            "suppressed \(model.suppressed) capturing \(model.capturing) | active rect \(activeRect()) mouse \(NSEvent.mouseLocation) inside \(pointerInside)",
        ]
    }

    func snapshotPNG() -> Data? {
        guard let view = panel.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep.representation(using: .png, properties: [:])
    }

    // MARK: Placement

    private var targetScreen: NSScreen? {
        NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) ?? NSScreen.main ?? NSScreen.screens.first
    }

    private func reposition() {
        guard let screen = targetScreen else { return }
        let frame = screen.frame
        let inset = screen.safeAreaInsets.top

        if inset > 0 {
            let left = screen.auxiliaryTopLeftArea?.width ?? 0
            let right = screen.auxiliaryTopRightArea?.width ?? 0
            let width = (left > 0 && right > 0) ? frame.width - left - right : 185
            model.notchSize = CGSize(width: width + 4, height: inset)
            model.hasPhysicalNotch = true
        } else {
            let menuBar = frame.maxY - screen.visibleFrame.maxY
            model.notchSize = CGSize(width: 170, height: min(max(menuBar, 24), 30))
            model.hasPhysicalNotch = false
        }

        applyFrame()
    }

    private func applyFrame() {
        guard let screen = targetScreen else { return }
        let frame = screen.frame
        let size: CGSize
        if expanded {
            size = NotchViewModel.canvasSize
        } else {
            size = CGSize(
                width: model.notchSize.width + model.earWidth * 2 + 240,
                height: model.notchSize.height + 120)
        }
        let origin = CGPoint(x: frame.midX - size.width / 2, y: frame.maxY - size.height)
        panel.setFrame(CGRect(origin: origin, size: size), display: true)
    }

    /// The island's current footprint in screen coordinates, with a little slack.
    private func activeRect() -> CGRect {
        let canvas = panel.frame
        var size = model.currentSize
        let slack: CGFloat = model.state == .open ? 12 : 3
        size.width += model.topRadius * 2 + slack * 2
        size.height += slack
        return CGRect(x: canvas.midX - size.width / 2, y: canvas.maxY - size.height, width: size.width, height: size.height)
    }

    // MARK: Pointer tracking

    private func evaluatePointer() {
        let buttonsDown = NSEvent.pressedMouseButtons != 0
        if buttonsDown && !buttonsWereDown {
            dragCountAtMouseDown = NSPasteboard(name: .drag).changeCount
        }
        buttonsWereDown = buttonsDown

        if model.capturing {
            // The capture field needs clicks and the keyboard wherever the pointer is.
            if panel.ignoresMouseEvents { panel.ignoresMouseEvents = false }
            return
        }
        let inside = activeRect().contains(NSEvent.mouseLocation)
        guard inside != pointerInside else {
            if !inside, !panel.ignoresMouseEvents { panel.ignoresMouseEvents = true }
            return
        }

        if inside {
            pointerInside = true
            panel.ignoresMouseEvents = false
            model.pointerEntered(draggingFiles: buttonsDown && isDraggingFiles())
        } else {
            // A press that started on the island (scrubbing, dragging a file out) keeps it alive.
            if buttonsDown && model.state == .open { return }
            pointerInside = false
            panel.ignoresMouseEvents = true
            model.pointerExited()
        }
    }

    private func isDraggingFiles() -> Bool {
        let pasteboard = NSPasteboard(name: .drag)
        guard pasteboard.changeCount != dragCountAtMouseDown else { return false }
        return pasteboard.types?.contains(.fileURL) ?? false
    }

    // MARK: Trackpad swipes

    private func handleScroll(_ event: NSEvent) {
        guard event.window === panel else { return }
        if event.phase == .began {
            scrollTotal = 0
            scrollAcross = 0
            scrollConsumed = false
        }
        guard !scrollConsumed, event.momentumPhase == [] else { return }

        // Positive means the fingers moved down (or right) on the trackpad.
        let inverted = event.isDirectionInvertedFromDevice
        scrollTotal += inverted ? event.scrollingDeltaY : -event.scrollingDeltaY
        scrollAcross += inverted ? event.scrollingDeltaX : -event.scrollingDeltaX

        if model.state == .closed {
            if scrollTotal > 24, !model.hidden {
                scrollConsumed = true
                model.open()
            }
            return
        }

        // Tabs with their own scrolling content keep the gesture: there, swiping up only closes
        // the island from its header strip.
        let headerHeight = max(model.notchSize.height, 28) + 6
        let inHeader = NSEvent.mouseLocation.y > panel.frame.maxY - headerHeight
        let contentScrolls = model.tab != .home

        if model.tab == .home, !inHeader, abs(scrollAcross) > 45, abs(scrollAcross) > abs(scrollTotal) * 1.5 {
            scrollConsumed = true
            model.stepSource(scrollAcross < 0 ? 1 : -1)
        } else if scrollTotal < -40, abs(scrollTotal) > abs(scrollAcross) * 1.5, inHeader || !contentScrolls {
            scrollConsumed = true
            model.close()
        }
    }
}
