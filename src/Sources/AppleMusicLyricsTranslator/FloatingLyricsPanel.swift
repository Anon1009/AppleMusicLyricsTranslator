import SwiftUI
import AppKit

struct ActiveResizeEdges: Equatable {
    var left: Bool = false
    var right: Bool = false
    var top: Bool = false
    var bottom: Bool = false

    static let none = ActiveResizeEdges()
    var isAny: Bool { left || right || top || bottom }

    static func hitTest(location loc: NSPoint, in size: NSSize) -> ActiveResizeEdges {
        if ToolbarHitTest.isInTopRightToolbar(location: loc, in: size) {
            return .none
        }
        let edge: CGFloat = 14
        let onLeft = loc.x <= edge
        let onRight = loc.x >= size.width - edge
        let onBottom = loc.y <= edge
        let onTop = loc.y >= size.height - edge && (loc.x <= size.width - 125 || loc.x >= size.width - 10)
        return ActiveResizeEdges(left: onLeft, right: onRight, top: onTop, bottom: onBottom)
    }
}

@MainActor
final class OverlayUIState: ObservableObject {
    @Published var isHovering = false
    @Published var panelSize: NSSize = NSSize(width: 420, height: 112)
    @Published var activeResizeEdges: ActiveResizeEdges = .none
}

private enum ToolbarHitTest {
    static func isInTopRightToolbar(location loc: NSPoint, in size: NSSize) -> Bool {
        loc.y > size.height - 32 && loc.x > size.width - 125 && loc.x < size.width - 10
    }
}

final class HoverTrackingView: NSView {
    var onHoverChanged: ((Bool) -> Void)?
    var onMouseMoved: ((NSPoint) -> Void)?
    private var trackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        onHoverChanged?(true)
        onMouseMoved?(event.locationInWindow)
    }

    override func mouseMoved(with event: NSEvent) {
        onMouseMoved?(event.locationInWindow)
    }

    override func mouseExited(with event: NSEvent) {
        onHoverChanged?(false)
        onMouseMoved?(NSPoint(x: -100, y: -100))
    }
}

@MainActor
final class DraggableResizablePanel: NSPanel {
    private enum DragMode {
        case none
        case pendingMoveOrClick(downEvent: NSEvent)
        case move
        case resize(left: Bool, right: Bool, top: Bool, bottom: Bool)
    }

    private var dragMode: DragMode = .none
    private var initialMouseLocation: NSPoint = .zero
    private var initialWindowFrame: NSRect = .zero
    var onFrameChanged: ((NSRect) -> Void)?
    var onResizeEdgesChanged: ((ActiveResizeEdges) -> Void)?

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func updateHoverEdges(at locationInWindow: NSPoint) {
        guard !ignoresMouseEvents else {
            onResizeEdgesChanged?(.none)
            return
        }
        if case .resize(let l, let r, let t, let b) = dragMode {
            onResizeEdgesChanged?(ActiveResizeEdges(left: l, right: r, top: t, bottom: b))
            return
        }
        guard boundsContains(locationInWindow) else {
            onResizeEdgesChanged?(.none)
            return
        }
        onResizeEdgesChanged?(ActiveResizeEdges.hitTest(location: locationInWindow, in: frame.size))
    }

    private func boundsContains(_ p: NSPoint) -> Bool {
        p.x >= 0 && p.y >= 0 && p.x <= frame.size.width && p.y <= frame.size.height
    }

    override func sendEvent(_ event: NSEvent) {
        if ignoresMouseEvents {
            super.sendEvent(event)
            return
        }

        switch event.type {
        case .leftMouseDown:
            let loc = event.locationInWindow
            let size = frame.size
            if ToolbarHitTest.isInTopRightToolbar(location: loc, in: size) {
                dragMode = .none
                super.sendEvent(event)
                return
            }

            let edges = ActiveResizeEdges.hitTest(location: loc, in: size)
            initialMouseLocation = NSEvent.mouseLocation
            initialWindowFrame = frame
            if edges.isAny {
                dragMode = .resize(left: edges.left, right: edges.right, top: edges.top, bottom: edges.bottom)
                onResizeEdgesChanged?(edges)
            } else {
                dragMode = .pendingMoveOrClick(downEvent: event)
            }

        case .leftMouseDragged:
            switch dragMode {
            case .none:
                super.sendEvent(event)
            case .pendingMoveOrClick:
                let cur = NSEvent.mouseLocation
                let dx = cur.x - initialMouseLocation.x
                let dy = cur.y - initialMouseLocation.y
                if hypot(dx, dy) >= 4.0 {
                    dragMode = .move
                    setFrameOrigin(NSPoint(
                        x: initialWindowFrame.origin.x + dx,
                        y: initialWindowFrame.origin.y + dy
                    ))
                }
            case .move:
                let cur = NSEvent.mouseLocation
                let dx = cur.x - initialMouseLocation.x
                let dy = cur.y - initialMouseLocation.y
                setFrameOrigin(NSPoint(
                    x: initialWindowFrame.origin.x + dx,
                    y: initialWindowFrame.origin.y + dy
                ))
            case .resize(let left, let right, let top, let bottom):
                let cur = NSEvent.mouseLocation
                let dx = cur.x - initialMouseLocation.x
                let dy = cur.y - initialMouseLocation.y

                var newFrame = initialWindowFrame
                if right {
                    newFrame.size.width = min(maxSize.width, max(minSize.width, initialWindowFrame.width + dx))
                } else if left {
                    let clampedW = min(maxSize.width, max(minSize.width, initialWindowFrame.width - dx))
                    newFrame.origin.x = initialWindowFrame.maxX - clampedW
                    newFrame.size.width = clampedW
                }

                if top {
                    newFrame.size.height = min(maxSize.height, max(minSize.height, initialWindowFrame.height + dy))
                } else if bottom {
                    let clampedH = min(maxSize.height, max(minSize.height, initialWindowFrame.height - dy))
                    newFrame.origin.y = initialWindowFrame.maxY - clampedH
                    newFrame.size.height = clampedH
                }

                setFrame(newFrame, display: true)
                contentView?.frame = NSRect(origin: .zero, size: newFrame.size)
                onFrameChanged?(newFrame)
            }

        case .leftMouseUp:
            switch dragMode {
            case .pendingMoveOrClick(let downEvent):
                dragMode = .none
                super.sendEvent(downEvent)
                super.sendEvent(event)
            case .move, .resize:
                UserDefaults.standard.set(frame.origin.x, forKey: "floatingPanelX")
                UserDefaults.standard.set(frame.origin.y, forKey: "floatingPanelY")
                UserDefaults.standard.set(frame.size.width, forKey: "floatingPanelW")
                UserDefaults.standard.set(frame.size.height, forKey: "floatingPanelH")
                dragMode = .none
                updateHoverEdges(at: event.locationInWindow)
            case .none:
                super.sendEvent(event)
            }

        default:
            super.sendEvent(event)
        }
    }
}

@MainActor
final class FloatingLyricsPanelController: NSObject, ObservableObject, NSWindowDelegate {
    private static let minPanelSize = NSSize(width: 220, height: 72)
    private static let maxPanelSize = NSSize(width: 1600, height: 900)

    private var panel: DraggableResizablePanel?
    private var hostingView: NSHostingView<AnyView>?
    private let uiState = OverlayUIState()
    private var autoHideTask: Task<Void, Never>?
    private var isAutoHidden = false

    func setup(coordinator: LyricsCoordinator, settings: AppSettings, onOpenSettings: @escaping () -> Void) {
        if panel != nil { return }

        let contentView = FloatingLyricsOverlayView(
            coordinator: coordinator,
            musicMonitor: coordinator.musicMonitor,
            settings: settings,
            uiState: uiState,
            onOpenSettings: onOpenSettings
        )
        let targetSize = NSSize(width: 420, height: 112)
        let initialFrame = savedFrame(defaultSize: targetSize)
        uiState.panelSize = initialFrame.size

        let container = HoverTrackingView(frame: NSRect(origin: .zero, size: initialFrame.size))
        container.autoresizingMask = [.width, .height]
        container.onHoverChanged = { [weak uiState] hovering in
            Task { @MainActor in
                uiState?.isHovering = hovering
            }
        }

        let hosting = NSHostingView(rootView: AnyView(contentView))
        hosting.sizingOptions = []
        hosting.frame = container.bounds
        hosting.autoresizingMask = [.width, .height]
        container.addSubview(hosting)

        let p = DraggableResizablePanel(
            contentRect: initialFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.delegate = self
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.isMovableByWindowBackground = false
        p.hidesOnDeactivate = false
        p.acceptsMouseMovedEvents = true
        p.minSize = Self.minPanelSize
        p.maxSize = Self.maxPanelSize
        p.contentView = container
        p.onFrameChanged = { [weak uiState, weak hosting] newFrame in
            hosting?.frame = NSRect(origin: .zero, size: newFrame.size)
            uiState?.panelSize = newFrame.size
        }
        p.onResizeEdgesChanged = { [weak uiState] edges in
            guard let uiState, uiState.activeResizeEdges != edges else { return }
            uiState.activeResizeEdges = edges
        }
        container.onMouseMoved = { [weak p] loc in
            p?.updateHoverEdges(at: loc)
        }

        self.panel = p
        self.hostingView = hosting
        syncAppearance(settings: settings, track: coordinator.musicMonitor.currentTrack)
    }

    func windowDidMove(_ notification: Notification) {
        guard let frame = panel?.frame else { return }
        UserDefaults.standard.set(frame.origin.x, forKey: "floatingPanelX")
        UserDefaults.standard.set(frame.origin.y, forKey: "floatingPanelY")
    }

    func windowDidResize(_ notification: Notification) {
        guard let frame = panel?.frame else { return }
        let bounds = NSRect(origin: .zero, size: frame.size)
        hostingView?.frame = bounds
        uiState.panelSize = frame.size
        UserDefaults.standard.set(frame.size.width, forKey: "floatingPanelW")
        UserDefaults.standard.set(frame.size.height, forKey: "floatingPanelH")
    }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        NSSize(
            width: min(Self.maxPanelSize.width, max(Self.minPanelSize.width, frameSize.width)),
            height: min(Self.maxPanelSize.height, max(Self.minPanelSize.height, frameSize.height))
        )
    }

    func syncAppearance(settings: AppSettings, track: TrackInfo? = nil) {
        guard let panel else { return }
        panel.ignoresMouseEvents = settings.clickThroughLocked
        panel.isMovableByWindowBackground = false

        if !settings.showFloatingWindow {
            autoHideTask?.cancel()
            autoHideTask = nil
            isAutoHidden = false
            panel.orderOut(nil)
            return
        }

        if let track {
            updateAutoHideState(track: track, settings: settings)
        } else if !isAutoHidden {
            showPanelAnimated(panel)
        }
    }

    func updateAutoHideState(track: TrackInfo, settings: AppSettings) {
        guard let panel else { return }
        guard settings.showFloatingWindow else {
            autoHideTask?.cancel()
            autoHideTask = nil
            isAutoHidden = false
            panel.orderOut(nil)
            return
        }

        if !settings.autoHideWhenPaused {
            autoHideTask?.cancel()
            autoHideTask = nil
            isAutoHidden = false
            showPanelAnimated(panel)
            return
        }

        if track.isRunning && track.isPlaying {
            autoHideTask?.cancel()
            autoHideTask = nil
            isAutoHidden = false
            showPanelAnimated(panel)
        } else {
            if isAutoHidden || autoHideTask != nil { return }
            autoHideTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard !Task.isCancelled, let self, let panel = self.panel else { return }
                self.autoHideTask = nil
                self.isAutoHidden = true
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.35
                    panel.animator().alphaValue = 0.0
                }, completionHandler: { [weak panel, weak self] in
                    Task { @MainActor in
                        if self?.isAutoHidden == true {
                            panel?.orderOut(nil)
                        }
                    }
                })
            }
        }
    }

    private func showPanelAnimated(_ panel: NSPanel) {
        if !panel.isVisible {
            panel.alphaValue = 0.0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.25
                panel.animator().alphaValue = 1.0
            }
        } else if panel.alphaValue < 0.99 {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.2
                panel.animator().alphaValue = 1.0
            }
        }
    }

    private func savedFrame(defaultSize: NSSize) -> NSRect {
        let defaults = UserDefaults.standard
        let savedW = defaults.double(forKey: "floatingPanelW")
        let savedH = defaults.double(forKey: "floatingPanelH")
        let size: NSSize
        if savedW >= Self.minPanelSize.width && savedW <= Self.maxPanelSize.width &&
           savedH >= Self.minPanelSize.height && savedH <= Self.maxPanelSize.height {
            size = NSSize(width: savedW, height: savedH)
        } else {
            size = defaultSize
            defaults.set(defaultSize.width, forKey: "floatingPanelW")
            defaults.set(defaultSize.height, forKey: "floatingPanelH")
        }

        if defaults.object(forKey: "floatingPanelX") != nil && defaults.object(forKey: "floatingPanelY") != nil {
            let x = defaults.double(forKey: "floatingPanelX")
            let y = defaults.double(forKey: "floatingPanelY")
            let candidate = NSRect(origin: NSPoint(x: x, y: y), size: size)
            let isVisibleOnAnyScreen = NSScreen.screens.contains { screen in
                screen.visibleFrame.intersects(candidate.insetBy(dx: 24, dy: 24))
            }
            if isVisibleOnAnyScreen {
                return candidate
            }
        }

        let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let x = screenFrame.midX - size.width / 2
        let y = screenFrame.midY - size.height / 2
        return NSRect(origin: NSPoint(x: x, y: y), size: size)
    }
}

struct FloatingLyricsOverlayView: View {
    @ObservedObject var coordinator: LyricsCoordinator
    @ObservedObject var musicMonitor: MusicMonitor
    @ObservedObject var settings: AppSettings
    @ObservedObject var uiState: OverlayUIState
    let onOpenSettings: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            albumArtworkView

            rightLyricsColumn
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(width: uiState.panelSize.width, height: uiState.panelSize.height)
        .overlay(alignment: .top) {
            if !settings.clickThroughLocked {
                HStack(spacing: 10) {
                    if uiState.isHovering {
                        Text(coordinator.status.badgeText)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundColor(.white.opacity(0.65))
                            .lineLimit(1)

                        Spacer()

                        Button {
                            settings.clickThroughLocked = true
                        } label: {
                            Image(systemName: "lock.open")
                                .font(.system(size: 11))
                        }
                        .buttonStyle(.plain)
                        .help("锁定穿透（⌘⇧K 或菜单栏解锁）")

                        Button(action: onOpenSettings) {
                            Image(systemName: "gearshape")
                                .font(.system(size: 11))
                        }
                        .buttonStyle(.plain)
                        .help("打开设置")

                        Button {
                            NSApplication.shared.terminate(nil)
                        } label: {
                            Image(systemName: "power")
                                .font(.system(size: 11))
                        }
                        .buttonStyle(.plain)
                        .help("退出软件")
                    } else {
                        Spacer()
                    }

                    Button {
                        settings.showFloatingWindow = false
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundColor(.white.opacity(uiState.isHovering ? 0.85 : 0.35))
                    }
                    .buttonStyle(.plain)
                    .help("隐藏悬浮窗（⌘⇧L 或菜单栏重新打开）")
                }
                .foregroundColor(.white.opacity(0.85))
                .padding(.horizontal, 14)
                .padding(.top, 10)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if uiState.isHovering && !uiState.activeResizeEdges.isAny && !settings.clickThroughLocked {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 9))
                    .foregroundColor(.white.opacity(0.45))
                    .padding(10)
                    .allowsHitTesting(false)
            }
        }
        .overlay {
            if !settings.clickThroughLocked {
                resizeEdgeHighlightOverlay
            }
        }
        .background(ambientBackground)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.white.opacity(0.16), lineWidth: 1)
        )
        .contextMenu {
            Button("隐藏悬浮窗 (⌘⇧L)") {
                settings.showFloatingWindow = false
            }
            Button("锁定穿透 (⌘⇧K)") {
                settings.clickThroughLocked = true
            }
            Button("打开设置 / 搜词…", action: onOpenSettings)
            Divider()
            Button("退出软件") {
                NSApplication.shared.terminate(nil)
            }
        }
        .ignoresSafeArea()
    }

    @ViewBuilder
    private var resizeEdgeHighlightOverlay: some View {
        let edges = uiState.activeResizeEdges
        let w = uiState.panelSize.width
        let h = uiState.panelSize.height
        let hBarLen = min(72, max(24, w * 0.28))
        let vBarLen = min(64, max(22, h * 0.42))
        let isCorner = (edges.left || edges.right) && (edges.top || edges.bottom)

        ZStack {
            if isCorner {
                cornerArcIndicator(edges: edges)
                    .transition(.opacity)
            } else {
                if edges.left {
                    Capsule()
                        .fill(Color.white.opacity(0.8))
                        .frame(width: 3, height: vBarLen)
                        .shadow(color: .white.opacity(0.45), radius: 3)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                        .padding(.leading, 3)
                        .transition(.opacity)
                }
                if edges.right {
                    Capsule()
                        .fill(Color.white.opacity(0.8))
                        .frame(width: 3, height: vBarLen)
                        .shadow(color: .white.opacity(0.45), radius: 3)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                        .padding(.trailing, 3)
                        .transition(.opacity)
                }
                if edges.top {
                    Capsule()
                        .fill(Color.white.opacity(0.8))
                        .frame(width: hBarLen, height: 3)
                        .shadow(color: .white.opacity(0.45), radius: 3)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .padding(.top, 3)
                        .transition(.opacity)
                }
                if edges.bottom {
                    Capsule()
                        .fill(Color.white.opacity(0.8))
                        .frame(width: hBarLen, height: 3)
                        .shadow(color: .white.opacity(0.45), radius: 3)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                        .padding(.bottom, 3)
                        .transition(.opacity)
                }
            }
        }
        .allowsHitTesting(false)
        .animation(.easeOut(duration: 0.14), value: uiState.activeResizeEdges)
    }

    @ViewBuilder
    private func cornerArcIndicator(edges: ActiveResizeEdges) -> some View {
        let alignment: Alignment = {
            switch (edges.left, edges.top) {
            case (true, true): return .topLeading
            case (false, true): return .topTrailing
            case (true, false): return .bottomLeading
            case (false, false): return .bottomTrailing
            }
        }()
        let startAngle: Angle = {
            switch (edges.left, edges.top) {
            case (true, true): return .degrees(180)
            case (false, true): return .degrees(270)
            case (true, false): return .degrees(90)
            case (false, false): return .degrees(0)
            }
        }()

        CornerArcShape(startAngle: startAngle, endAngle: startAngle + .degrees(90))
            .stroke(Color.white.opacity(0.88), style: StrokeStyle(lineWidth: 3, lineCap: .round))
            .frame(width: 28, height: 28)
            .shadow(color: .white.opacity(0.5), radius: 4)
            .padding(4)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
    }

    @ViewBuilder
    private var ambientBackground: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.16, green: 0.29, blue: 0.56),
                    Color(red: 0.26, green: 0.24, blue: 0.46),
                    Color(red: 0.14, green: 0.23, blue: 0.44)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            if let art = musicMonitor.artworkImage {
                Image(nsImage: art)
                    .resizable()
                    .scaledToFill()
                    .frame(width: uiState.panelSize.width, height: uiState.panelSize.height)
                    .clipped()
                    .blur(radius: 50)
                    .scaleEffect(1.25)
                    .opacity(0.75)
                    .id(ObjectIdentifier(art))
                    .transition(.opacity)
            }

            Color.black.opacity(max(0.22, settings.backgroundOpacity * 0.55))
        }
        .frame(width: uiState.panelSize.width, height: uiState.panelSize.height)
        .clipped()
        .animation(.easeInOut(duration: 0.45), value: musicMonitor.artworkImage)
    }

    @ViewBuilder
    private var albumArtworkView: some View {
        let artSize = min(140, max(52, uiState.panelSize.height - 28))
        ZStack {
            if let art = musicMonitor.artworkImage {
                Image(nsImage: art)
                    .resizable()
                    .scaledToFill()
                    .id(ObjectIdentifier(art))
                    .transition(.opacity)
            } else {
                LinearGradient(
                    colors: [Color.white.opacity(0.18), Color.white.opacity(0.06)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .overlay(
                    Image(systemName: "music.note")
                        .font(.system(size: max(18, artSize * 0.34), weight: .medium))
                        .foregroundColor(.white.opacity(0.55))
                )
            }
        }
        .frame(width: artSize, height: artSize)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .shadow(color: .black.opacity(0.3), radius: 8, y: 4)
        .animation(.easeInOut(duration: 0.4), value: musicMonitor.artworkImage)
    }

    @ViewBuilder
    private var rightLyricsColumn: some View {
        switch coordinator.status {
        case .permissionDenied(let msg):
            VStack(alignment: .leading, spacing: 8) {
                Text(msg)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(.orange)
                Button("打开系统设置授权") {
                    musicMonitor.openAutomationSettings()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

        case .waitingForMusic:
            Text("等待 Apple Music / Spotify 播放歌曲…")
                .font(.system(size: CGFloat(settings.fontSize), weight: .semibold))
                .foregroundColor(.white.opacity(0.65))
                .frame(maxWidth: .infinity, alignment: .leading)

        case .fetchingLyrics:
            HStack(spacing: 10) {
                ProgressView().controlSize(.small).colorScheme(.dark)
                Text("正在获取时间轴歌词：《\(coordinator.track.name)》")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundColor(.white.opacity(0.85))
            }
            .frame(maxWidth: .infinity, alignment: .leading)

        case .notFound(let msg):
            VStack(alignment: .leading, spacing: 6) {
                Text("\(coordinator.track.name) — \(coordinator.track.artist)")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(.white.opacity(0.92))
                Text(msg)
                    .font(.system(size: 13))
                    .foregroundColor(.white.opacity(0.65))
            }
            .frame(maxWidth: .infinity, alignment: .leading)

        case .error(let msg):
            VStack(alignment: .leading, spacing: 8) {
                if !coordinator.lines.isEmpty {
                    lyricsLinesView
                }
                Text(msg)
                    .font(.system(size: 11))
                    .foregroundColor(.red.opacity(0.9))
                    .lineLimit(2)
            }

        default:
            if coordinator.lines.isEmpty {
                Text("暂无歌词")
                    .font(.system(size: 15))
                    .foregroundColor(.white.opacity(0.6))
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                lyricsLinesView
            }
        }
    }

    private struct VisibleLyricItem: Identifiable {
        let line: LyricLine
        let isCurrent: Bool
        let opacity: Double
        var id: Int { line.id }
    }

    @ViewBuilder
    private var lyricsLinesView: some View {
        let idx = coordinator.activeLineIndex
        let rowH = CGFloat(settings.fontSize) * (settings.showTranslation ? 2.15 : 1.35) + 8
        let availH = max(50, uiState.panelSize.height - 20)
        let maxLines = max(1, min(7, Int(floor(availH / rowH))))

        let visibleItems: [VisibleLyricItem] = {
            guard idx >= 0 && idx < coordinator.lines.count else { return [] }
            var items: [VisibleLyricItem] = []

            if maxLines == 1 {
                items.append(VisibleLyricItem(line: coordinator.lines[idx], isCurrent: true, opacity: 1.0))
                return items
            }

            if maxLines == 2 {
                items.append(VisibleLyricItem(line: coordinator.lines[idx], isCurrent: true, opacity: 1.0))
                if idx + 1 < coordinator.lines.count {
                    items.append(VisibleLyricItem(line: coordinator.lines[idx + 1], isCurrent: false, opacity: 0.52))
                }
                return items
            }

            let prevCount = max(1, (maxLines - 1) / 3)
            let nextCount = maxLines - 1 - prevCount

            let startPrev = max(0, idx - prevCount)
            for i in startPrev..<idx {
                let dist = idx - i
                let fade = max(0.28, 0.56 - Double(dist - 1) * 0.1)
                items.append(VisibleLyricItem(line: coordinator.lines[i], isCurrent: false, opacity: fade))
            }

            items.append(VisibleLyricItem(line: coordinator.lines[idx], isCurrent: true, opacity: 1.0))

            let endNext = min(coordinator.lines.count - 1, idx + nextCount)
            if idx + 1 <= endNext {
                for i in (idx + 1)...endNext {
                    let dist = i - idx
                    let fade = max(0.28, 0.56 - Double(dist - 1) * 0.1)
                    items.append(VisibleLyricItem(line: coordinator.lines[i], isCurrent: false, opacity: fade))
                }
            }
            return items
        }()

        let stack = VStack(alignment: .leading, spacing: 6) {
            ForEach(visibleItems) { item in
                lyricRowView(line: item.line, isCurrent: item.isCurrent, opacity: item.opacity)
                    .id(item.line.id)
                    .transition(
                        .asymmetric(
                            insertion: .move(edge: .bottom)
                                .combined(with: .opacity)
                                .combined(with: .scale(scale: 0.94, anchor: .leading)),
                            removal: .move(edge: .top)
                                .combined(with: .opacity)
                                .combined(with: .scale(scale: 0.94, anchor: .leading))
                        )
                    )
            }

            if case .translating(let progress) = coordinator.status {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini).colorScheme(.dark)
                    Text(progress)
                        .font(.system(size: 11))
                        .foregroundColor(.white.opacity(0.65))
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .clipped()
        .animation(.spring(response: 0.42, dampingFraction: 0.84), value: coordinator.activeLineIndex)

        if maxLines >= 3 {
            stack.mask(
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0.0),
                        .init(color: .black, location: 0.08),
                        .init(color: .black, location: 0.92),
                        .init(color: .clear, location: 1.0)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
        } else {
            stack
        }
    }

    @ViewBuilder
    private func lyricRowView(line: LyricLine, isCurrent: Bool, opacity: Double) -> some View {
        let baseFont = CGFloat(settings.fontSize)
        VStack(alignment: .leading, spacing: 3) {
            if isCurrent {
                switch settings.readingMode {
                case .none:
                    EmptyView()
                case .kana:
                    if coordinator.isJapaneseTrack, let kana = line.kana, !kana.isEmpty {
                        Text(kana)
                            .font(.system(size: max(11, baseFont * 0.66), weight: .regular))
                            .foregroundColor(.cyan.opacity(0.9))
                            .multilineTextAlignment(.leading)
                    }
                case .romaji:
                    if let romaji = line.romaji, !romaji.isEmpty {
                        Text(romaji)
                            .font(.system(size: max(11, baseFont * 0.64), weight: .regular, design: .rounded))
                            .foregroundColor(.cyan.opacity(0.88))
                            .multilineTextAlignment(.leading)
                    }
                case .both:
                    if coordinator.isJapaneseTrack, let kana = line.kana, !kana.isEmpty {
                        Text(kana)
                            .font(.system(size: max(11, baseFont * 0.65), weight: .regular))
                            .foregroundColor(.cyan.opacity(0.9))
                            .multilineTextAlignment(.leading)
                    }
                    if let romaji = line.romaji, !romaji.isEmpty {
                        Text(romaji)
                            .font(.system(size: max(10, baseFont * 0.58), weight: .regular, design: .rounded))
                            .foregroundColor(.white.opacity(0.65))
                            .multilineTextAlignment(.leading)
                    }
                }
            }

            Text(line.original)
                .font(.system(size: baseFont, weight: isCurrent ? .bold : .semibold))
                .foregroundColor(.white.opacity(isCurrent ? 1.0 : opacity))
                .lineLimit(isCurrent ? nil : 1)
                .multilineTextAlignment(.leading)
                .shadow(color: .black.opacity(isCurrent ? 0.35 : 0.15), radius: 2, y: 1)

            if settings.showTranslation, let zh = line.translation, !zh.isEmpty {
                Text(zh)
                    .font(.system(size: max(12, baseFont * 0.85), weight: isCurrent ? .medium : .regular))
                    .foregroundColor(Color(red: 1.0, green: 0.93, blue: 0.68).opacity(isCurrent ? 0.98 : opacity * 0.9))
                    .lineLimit(isCurrent ? nil : 1)
                    .multilineTextAlignment(.leading)
                    .shadow(color: .black.opacity(isCurrent ? 0.3 : 0.12), radius: 2, y: 1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .scaleEffect(isCurrent ? 1.0 : 0.92, anchor: .leading)
        .onTapGesture {
            if coordinator.isSynced {
                coordinator.seekToLine(line)
            }
        }
    }
}

private struct CornerArcShape: Shape {
    let startAngle: Angle
    let endAngle: Angle

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let radius = min(rect.width, rect.height) / 2
        let center = CGPoint(x: rect.midX, y: rect.midY)
        path.addArc(center: center, radius: radius, startAngle: startAngle, endAngle: endAngle, clockwise: false)
        return path
    }
}
