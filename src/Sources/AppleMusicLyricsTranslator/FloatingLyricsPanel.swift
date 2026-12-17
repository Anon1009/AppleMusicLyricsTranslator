import SwiftUI
import AppKit
import Combine
import QuartzCore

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

enum PlaybackControlKind: Equatable {
    case previous
    case playPause
    case next
}

@MainActor
final class ResizeHighlightState: ObservableObject {
    @Published var activeResizeEdges: ActiveResizeEdges = .none
}

@MainActor
final class ControlPulseState: ObservableObject {
    @Published var pulsedControl: PlaybackControlKind? = nil

    func trigger(_ kind: PlaybackControlKind) {
        pulsedControl = kind
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 170_000_000)
            if self?.pulsedControl == kind {
                self?.pulsedControl = nil
            }
        }
    }
}

/// Isolated lightweight observable for the playback progress bar so 2-4Hz time updates
/// NEVER invalidate the lyrics list or artwork column.
@MainActor
final class PlaybackProgressModel: ObservableObject {
    @Published private(set) var position: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0
    @Published var isHoveringBar: Bool = false
    @Published var scrubRatio: Double? = nil
    private var cancellables = Set<AnyCancellable>()

    func bind(to musicMonitor: MusicMonitor) {
        cancellables.removeAll()
        position = musicMonitor.interpolatedPosition
        duration = musicMonitor.currentTrack.duration

        musicMonitor.$currentTrack
            .sink { [weak self] track in
                guard let self else { return }
                if abs(self.duration - track.duration) > 0.25 {
                    self.duration = track.duration
                }
                if track.isEmpty {
                    self.position = 0
                }
            }
            .store(in: &cancellables)

        musicMonitor.positionPublisher
            .throttle(for: .milliseconds(250), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] pos in
                guard let self else { return }
                if abs(pos - self.position) >= 0.2 || Int(pos) != Int(self.position) {
                    self.position = pos
                }
            }
            .store(in: &cancellables)
    }
}

@MainActor
final class SmoothScrollController: NSObject {
    private weak var scrollView: NSScrollView?
    private weak var observedDocView: NSView?
    private var docFrameObserver: NSObjectProtocol?
    private var activeRowRect: CGRect = .zero
    private var lastTrackKey: String = ""
    private var lastViewportHeight: CGFloat = 0
    private var lastDocHeight: CGFloat = 0
    private var expectedContentHeight: CGFloat = 0
    private var lastAnchorY: CGFloat = 0.34
    private var lastSafeTopRatio: CGFloat = 0.0
    private var targetY: CGFloat = 0
    private var isAnimating: Bool = false
    private var lastFrameTimestamp: CFTimeInterval = 0
    private var displayLink: AnyObject?
    private var fallbackTimer: Timer?
    private var deferredSyncWorkItem: DispatchWorkItem?
    var isUserScrolling: Bool = false

    private struct PendingRequest {
        let rect: CGRect
        let trackKey: String
        let anchorY: CGFloat
        let safeTopRatio: CGFloat
        let animated: Bool
    }
    private var pendingRequest: PendingRequest?

    deinit {
        if let observer = docFrameObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func attach(scrollView: NSScrollView) {
        if self.scrollView !== scrollView {
            self.scrollView = scrollView
        }
        if let docView = scrollView.documentView {
            observeDocumentViewIfNeeded(docView)
        }
        if let pending = pendingRequest {
            pendingRequest = nil
            scrollToRowRect(
                pending.rect,
                trackKey: pending.trackKey,
                anchorY: pending.anchorY,
                safeTopRatio: pending.safeTopRatio,
                forceAnimated: pending.animated
            )
        }
    }

    private func observeDocumentViewIfNeeded(_ docView: NSView) {
        guard observedDocView !== docView else { return }
        if let observer = docFrameObserver {
            NotificationCenter.default.removeObserver(observer)
            docFrameObserver = nil
        }
        observedDocView = docView
        lastDocHeight = docView.bounds.height
        docView.postsFrameChangedNotifications = true
        docFrameObserver = NotificationCenter.default.addObserver(
            forName: NSView.frameDidChangeNotification,
            object: docView,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleDocumentViewFrameChanged()
            }
        }
    }

    private func handleDocumentViewFrameChanged() {
        guard let scrollView, let docView = scrollView.documentView else { return }
        let newDocH = docView.bounds.height
        guard abs(newDocH - lastDocHeight) > 0.5 else { return }
        lastDocHeight = newDocH

        guard !isUserScrolling, activeRowRect.height > 1 else { return }
        // Keep the active lyric row locked in place when AI translation expands rows above/below it.
        reapplyScrollToActiveRow(animated: false)
    }

    func updateExpectedContentHeight(_ height: CGFloat) {
        guard height > 10 else { return }
        let changed = abs(expectedContentHeight - height) > 0.5
        expectedContentHeight = height
        guard changed, !isUserScrolling, activeRowRect.height > 1 else { return }
        scheduleDeferredResync()
    }

    private func scheduleDeferredResync() {
        deferredSyncWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.isUserScrolling, self.activeRowRect.height > 1 else { return }
                self.reapplyScrollToActiveRow(animated: false)
            }
        }
        deferredSyncWorkItem = item
        DispatchQueue.main.async(execute: item)
    }

    private func computeTargetY(
        for rect: CGRect,
        viewportH: CGFloat,
        docView: NSView,
        anchorY: CGFloat,
        safeTopRatio: CGFloat
    ) -> CGFloat {
        let docH = docView.bounds.height
        // Keep the active row safely below the top fade gradient and above bottom clip whenever it fits
        let safeTop = safeTopRatio > 0 ? (viewportH * safeTopRatio + 4.0) : 0.0
        var desiredTop = viewportH * anchorY - rect.height * anchorY
        let maxTopToAvoidBottomClip = viewportH - rect.height - 8.0
        if maxTopToAvoidBottomClip >= safeTop {
            desiredTop = min(max(desiredTop, safeTop), maxTopToAvoidBottomClip)
        } else {
            desiredTop = max(0, min(safeTop, viewportH - rect.height))
        }

        let maxY = max(0, docH - viewportH)
        let rawY: CGFloat
        if docView.isFlipped {
            rawY = rect.minY - desiredTop
        } else {
            let rowTopFromBottom = docH - rect.minY
            rawY = rowTopFromBottom - (viewportH - desiredTop)
        }
        return min(maxY, max(0, rawY))
    }

    private func reapplyScrollToActiveRow(animated: Bool) {
        guard let scrollView, let docView = scrollView.documentView, activeRowRect.height > 1 else { return }
        let clipView = scrollView.contentView
        let viewportH = clipView.bounds.height
        let docH = docView.bounds.height
        guard viewportH > 10, docH > 0 else { return }

        lastDocHeight = docH
        let clampedY = computeTargetY(
            for: activeRowRect,
            viewportH: viewportH,
            docView: docView,
            anchorY: lastAnchorY,
            safeTopRatio: lastSafeTopRatio
        )
        let currentY = clipView.bounds.origin.y
        if abs(clampedY - currentY) < 0.6 {
            stopAnimation()
            return
        }
        if !animated {
            stopAnimation()
            clipView.scroll(to: NSPoint(x: 0, y: clampedY))
            scrollView.reflectScrolledClipView(clipView)
        } else {
            targetY = clampedY
            startDisplayLinkIfNeeded(for: scrollView)
        }
    }

    func stopAnimation() {
        isAnimating = false
        if #available(macOS 14.0, *), let link = displayLink as? CADisplayLink {
            link.invalidate()
        }
        displayLink = nil
        fallbackTimer?.invalidate()
        fallbackTimer = nil
    }

    func recordActiveRowRect(_ rect: CGRect) {
        guard rect.height > 1 else { return }
        activeRowRect = rect
    }

    func scrollToCurrentRow(trackKey: String, anchorY: CGFloat, safeTopRatio: CGFloat, animated: Bool) {
        guard activeRowRect.height > 1 else { return }
        scrollToRowRect(
            activeRowRect,
            trackKey: trackKey,
            anchorY: anchorY,
            safeTopRatio: safeTopRatio,
            forceAnimated: animated
        )
    }

    func scrollToRowRect(
        _ rect: CGRect,
        trackKey: String,
        anchorY: CGFloat,
        safeTopRatio: CGFloat,
        forceAnimated: Bool? = nil
    ) {
        guard rect.height > 1 else { return }
        activeRowRect = rect
        lastAnchorY = anchorY
        lastSafeTopRatio = safeTopRatio

        guard let scrollView, let docView = scrollView.documentView else {
            pendingRequest = PendingRequest(
                rect: rect,
                trackKey: trackKey,
                anchorY: anchorY,
                safeTopRatio: safeTopRatio,
                animated: forceAnimated ?? false
            )
            return
        }

        observeDocumentViewIfNeeded(docView)

        let clipView = scrollView.contentView
        let viewportH = clipView.bounds.height
        let docH = docView.bounds.height
        guard viewportH > 10, docH > 0 else {
            pendingRequest = PendingRequest(
                rect: rect,
                trackKey: trackKey,
                anchorY: anchorY,
                safeTopRatio: safeTopRatio,
                animated: forceAnimated ?? false
            )
            return
        }

        let isTrackSwitch = lastTrackKey != trackKey
        let isFirstLayout = lastTrackKey.isEmpty
        let heightChanged = lastViewportHeight > 0 && abs(lastViewportHeight - viewportH) > 1.0
        let docHeightChanged = lastDocHeight > 0 && abs(lastDocHeight - docH) > 1.0
        lastTrackKey = trackKey
        lastViewportHeight = viewportH
        lastDocHeight = docH

        // When AI translation expands rows, SwiftUI's preference update can fire before AppKit
        // finishes resizing `documentView`. Defer until AppKit commits the new document height
        // so we never compute a bogus scroll offset against a stale `docH`.
        let docHeightStale = rect.maxY > docH + 1.0
            || (expectedContentHeight > 10 && abs(docH - expectedContentHeight) > 1.5)
        if docHeightStale {
            scheduleDeferredResync()
            return
        }

        let clampedY = computeTargetY(
            for: rect,
            viewportH: viewportH,
            docView: docView,
            anchorY: anchorY,
            safeTopRatio: safeTopRatio
        )
        let currentY = clipView.bounds.origin.y

        if abs(clampedY - currentY) < 0.6 {
            stopAnimation()
            return
        }

        let shouldAnimate = forceAnimated ?? (!isTrackSwitch && !isFirstLayout && !heightChanged && !docHeightChanged)
        if !shouldAnimate {
            stopAnimation()
            clipView.scroll(to: NSPoint(x: 0, y: clampedY))
            scrollView.reflectScrolledClipView(clipView)
            return
        }

        targetY = clampedY
        startDisplayLinkIfNeeded(for: scrollView)
    }

    private func startDisplayLinkIfNeeded(for scrollView: NSScrollView) {
        if isAnimating { return }
        isAnimating = true
        lastFrameTimestamp = CACurrentMediaTime()

        if #available(macOS 14.0, *) {
            let link = scrollView.displayLink(target: self, selector: #selector(handleDisplayLinkTick))
            link.add(to: .main, forMode: .common)
            displayLink = link
        } else {
            let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    self?.stepFrame()
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            fallbackTimer = timer
        }
    }

    @objc private func handleDisplayLinkTick() {
        stepFrame()
    }

    private func stepFrame() {
        guard isAnimating, let scrollView else {
            stopAnimation()
            return
        }
        let clipView = scrollView.contentView
        if let docView = scrollView.documentView {
            let liveDocH = docView.bounds.height
            if abs(liveDocH - lastDocHeight) > 0.5 && activeRowRect.height > 1 {
                lastDocHeight = liveDocH
                targetY = computeTargetY(
                    for: activeRowRect,
                    viewportH: clipView.bounds.height,
                    docView: docView,
                    anchorY: lastAnchorY,
                    safeTopRatio: lastSafeTopRatio
                )
            }
        }
        let now = CACurrentMediaTime()
        let dt = min(0.05, max(0.001, now - lastFrameTimestamp))
        lastFrameTimestamp = now

        let curY = clipView.bounds.origin.y
        let diff = targetY - curY
        if abs(diff) < 0.35 {
            clipView.scroll(to: NSPoint(x: 0, y: targetY))
            scrollView.reflectScrolledClipView(clipView)
            stopAnimation()
            return
        }

        // Frame-rate-independent smooth exponential ease-out synchronized to 60/120Hz ProMotion VSync
        let factor = CGFloat(1.0 - exp(-11.5 * dt))
        let nextY = curY + diff * factor
        clipView.scroll(to: NSPoint(x: 0, y: nextY))
        scrollView.reflectScrolledClipView(clipView)
    }
}

@MainActor
final class OverlayUIState: ObservableObject {
    @Published var isHovering = false {
        didSet {
            if !isHovering && isNearTopRightCorner {
                isNearTopRightCorner = false
            }
        }
    }
    @Published var isNearTopRightCorner = false
    @Published var panelSize: NSSize = NSSize(width: 420, height: 112)
    @Published var isUserScrolling = false {
        didSet {
            scrollController.isUserScrolling = isUserScrolling
        }
    }
    @Published var scrollToCurrentToken = 0
    @Published var isLyricsHidden = false

    private var scrollResetTask: Task<Void, Never>?
    let scrollController = SmoothScrollController()
    var isHoveringProgressBar: Bool = false
    var isHoveringTopControls: Bool = false
    var isHoveringBottomControls: Bool = false

    func notifyUserScrolled() {
        scrollController.stopAnimation()
        if !isUserScrolling {
            isUserScrolling = true
        }
        scrollResetTask?.cancel()
        scrollResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard !Task.isCancelled else { return }
            self?.returnToCurrentLine()
        }
    }

    func returnToCurrentLine() {
        scrollResetTask?.cancel()
        scrollResetTask = nil
        if isUserScrolling {
            isUserScrolling = false
        }
        scrollToCurrentToken &+= 1
    }
}

private enum ToolbarHitTest {
    static func isInTopRightToolbar(location loc: NSPoint, in size: NSSize) -> Bool {
        loc.y > size.height - 38 && loc.x > size.width - 114 && loc.x < size.width - 6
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
    var onUserScrollActivity: (() -> Void)?
    var shouldPassThroughMouseDown: (() -> Bool)?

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
        if shouldPassThroughMouseDown?() == true {
            onResizeEdgesChanged?(.none)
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
            if ToolbarHitTest.isInTopRightToolbar(location: loc, in: size) || (shouldPassThroughMouseDown?() == true) {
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

        case .scrollWheel:
            if abs(event.scrollingDeltaY) > 0.1 {
                onUserScrollActivity?()
            }
            // Forward directly to native NSScrollView for smooth pixel-accurate flat scrolling
            super.sendEvent(event)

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
    private let resizeState = ResizeHighlightState()
    private let controlPulse = ControlPulseState()
    private let progressModel = PlaybackProgressModel()
    private var autoHideTask: Task<Void, Never>?
    private var isAutoHidden = false

    func setup(coordinator: LyricsCoordinator, settings: AppSettings, onOpenSettings: @escaping () -> Void) {
        if panel != nil { return }
        progressModel.bind(to: coordinator.musicMonitor)

        let contentView = FloatingLyricsOverlayView(
            coordinator: coordinator,
            musicMonitor: coordinator.musicMonitor,
            settings: settings,
            uiState: uiState,
            resizeState: resizeState,
            controlPulse: controlPulse,
            progressModel: progressModel,
            onOpenSettings: onOpenSettings
        )
        let targetSize = NSSize(width: 420, height: 112)
        let initialFrame = savedFrame(defaultSize: targetSize)
        uiState.panelSize = initialFrame.size

        let container = HoverTrackingView(frame: NSRect(origin: .zero, size: initialFrame.size))
        container.autoresizingMask = [.width, .height]
        container.onHoverChanged = { [weak uiState] hovering in
            Task { @MainActor in
                guard let uiState, uiState.isHovering != hovering else { return }
                uiState.isHovering = hovering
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
            if let uiState, uiState.panelSize != newFrame.size {
                uiState.panelSize = newFrame.size
            }
        }
        p.onResizeEdgesChanged = { [weak resizeState] edges in
            guard let resizeState, resizeState.activeResizeEdges != edges else { return }
            resizeState.activeResizeEdges = edges
        }
        p.onUserScrollActivity = { [weak uiState, weak coordinator] in
            guard let uiState, let coordinator, coordinator.lines.count > 1 else { return }
            uiState.notifyUserScrolled()
        }
        p.shouldPassThroughMouseDown = { [weak uiState] in
            uiState?.isHoveringProgressBar == true
                || uiState?.isHoveringTopControls == true
                || uiState?.isHoveringBottomControls == true
        }
        container.onMouseMoved = { [weak p, weak uiState] loc in
            p?.updateHoverEdges(at: loc)
            if let p, let uiState {
                let size = p.frame.size
                let inZone = loc.x >= size.width - 148 && loc.x <= size.width + 4
                    && loc.y >= size.height - 72 && loc.y <= size.height + 4
                let near = inZone || uiState.isHoveringTopControls
                if uiState.isNearTopRightCorner != near {
                    uiState.isNearTopRightCorner = near
                }
            }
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
    let musicMonitor: MusicMonitor
    @ObservedObject var settings: AppSettings
    @ObservedObject var uiState: OverlayUIState
    let resizeState: ResizeHighlightState
    let controlPulse: ControlPulseState
    let progressModel: PlaybackProgressModel
    let onOpenSettings: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    var body: some View {
        let w = uiState.panelSize.width
        let h = uiState.panelSize.height
        let isPortrait = h > w * 1.12 && h >= 260
        let outerPadH: CGFloat = isPortrait ? min(26, max(16, w * 0.062)) : min(38, max(16, w * 0.044))
        let outerPadV: CGFloat = isPortrait ? min(24, max(14, h * 0.036)) : min(28, max(13, h * 0.062))
        let colSpacing: CGFloat = min(40, max(16, w * 0.046))

        Group {
            if isPortrait {
                PortraitPlayerContainerView(
                    musicMonitor: musicMonitor,
                    settings: settings,
                    uiState: uiState,
                    controlPulse: controlPulse,
                    progressModel: progressModel,
                    panelSize: uiState.panelSize,
                    reduceMotion: reduceMotion,
                    lyricsContent: { rightLyricsColumn }
                )
            } else {
                let isCoverOnly = uiState.isLyricsHidden
                let landscapeMorph: Animation? = reduceMotion ? nil : .spring(response: 0.46, dampingFraction: 0.84)
                let innerW = max(120, w - outerPadH * 2)
                let track = coordinator.track
                let hasTrack = !track.isEmpty
                let normalArtW = LeftArtworkColumnView.computedArtSize(
                    w: w, h: h, outerPadV: outerPadV,
                    hasTrack: hasTrack, trackDuration: track.duration,
                    showPlaybackControls: settings.showPlaybackControls, isCoverOnly: false
                )
                let coverOnlyArtW = LeftArtworkColumnView.computedArtSize(
                    w: w, h: h, outerPadV: outerPadV,
                    hasTrack: hasTrack, trackDuration: track.duration,
                    showPlaybackControls: settings.showPlaybackControls, isCoverOnly: true
                )
                let activeArtW = isCoverOnly ? coverOnlyArtW : normalArtW
                let targetOffsetX = isCoverOnly ? max(0, (innerW - activeArtW) * 0.5) : 0

                ZStack(alignment: .leading) {
                    rightLyricsColumn
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding(.leading, normalArtW + colSpacing)
                        .opacity(isCoverOnly ? 0.0 : 1.0)
                        .offset(x: isCoverOnly ? 26 : 0)
                        .scaleEffect(isCoverOnly ? 0.96 : 1.0, anchor: .center)
                        .allowsHitTesting(!isCoverOnly)
                        .animation(landscapeMorph, value: isCoverOnly)

                    LeftArtworkColumnView(
                        musicMonitor: musicMonitor,
                        settings: settings,
                        uiState: uiState,
                        controlPulse: controlPulse,
                        progressModel: progressModel,
                        outerPadV: outerPadV,
                        isCoverOnly: isCoverOnly
                    )
                    .offset(x: targetOffsetX)
                    .animation(landscapeMorph, value: isCoverOnly)
                }
                .padding(.horizontal, outerPadH)
                .padding(.vertical, outerPadV)
            }
        }
        .frame(width: w, height: h)
        .overlay(alignment: .topTrailing) {
            if !settings.clickThroughLocked {
                let portraitPadH: CGFloat = min(28, max(18, w * 0.072))
                let portraitSmallArtY: CGFloat = min(24, max(14, h * 0.036))
                let portraitSmallArtSize: CGFloat = min(52, max(42, w * 0.15))
                let topPillTopPad: CGFloat = isPortrait
                    ? (uiState.isLyricsHidden ? 12 : portraitSmallArtY + (portraitSmallArtSize - 30) * 0.5)
                    : 9
                let topPillTrailingPad: CGFloat = isPortrait ? portraitPadH : 12

                // Hover-only frosted utility pill (no accidental Quit icon; ≥24pt targets + VoiceOver labels)
                HStack(spacing: 4) {
                    Button {
                        settings.clickThroughLocked = true
                    } label: {
                        Image(systemName: "lock.open")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 24, height: 24)
                            .contentShape(Circle())
                    }
                    .buttonStyle(HUDIconButtonStyle())
                    .help("锁定穿透（⌘⇧K 或菜单栏解锁）")
                    .accessibilityLabel("锁定鼠标穿透")

                    Button(action: onOpenSettings) {
                        Image(systemName: "gearshape")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 24, height: 24)
                            .contentShape(Circle())
                    }
                    .buttonStyle(HUDIconButtonStyle())
                    .help("打开设置")
                    .accessibilityLabel("打开设置")

                    Button {
                        settings.showFloatingWindow = false
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .bold))
                            .frame(width: 24, height: 24)
                            .contentShape(Circle())
                    }
                    .buttonStyle(HUDIconButtonStyle())
                    .help("隐藏悬浮窗（⌘⇧L 或菜单栏重新打开）")
                    .accessibilityLabel("隐藏悬浮窗")
                }
                .foregroundColor(.white.opacity(0.95))
                .shadow(color: .black.opacity(0.22), radius: 1.5, y: 0.5)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .modifier(
                    LiquidGlassCapsuleModifier(
                        reduceTransparency: reduceTransparency,
                        increasedContrast: colorSchemeContrast == .increased
                    )
                )
                .padding(.trailing, topPillTrailingPad)
                .padding(.top, topPillTopPad)
                .onHover { hovering in
                    uiState.isHoveringTopControls = hovering
                    if hovering && !uiState.isNearTopRightCorner {
                        uiState.isNearTopRightCorner = true
                    }
                }
                .onDisappear {
                    uiState.isHoveringTopControls = false
                }
                .opacity(uiState.isNearTopRightCorner ? 1.0 : 0.0)
                .allowsHitTesting(uiState.isNearTopRightCorner)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: uiState.isNearTopRightCorner)
                .animation(reduceMotion ? nil : .spring(response: 0.46, dampingFraction: 0.84), value: uiState.isLyricsHidden)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if !settings.clickThroughLocked {
                let portraitPadH: CGFloat = min(28, max(18, w * 0.072))
                let portraitDockBottom: CGFloat = min(22, max(14, h * 0.036))
                let portraitHasProgress = settings.showPlaybackControls && !coordinator.track.isEmpty && coordinator.track.duration > 1 && h >= 310
                let portraitDockH: CGFloat = settings.showPlaybackControls ? (portraitHasProgress ? 92 : 44) : 0
                let bottomInset: CGFloat = isPortrait ? (portraitDockBottom + portraitDockH + 14) : 9
                let trailingInset: CGFloat = isPortrait ? portraitPadH : 12
                BottomTrailingAccessoryView(
                    coordinator: coordinator,
                    settings: settings,
                    uiState: uiState,
                    resizeState: resizeState,
                    reduceMotion: reduceMotion,
                    reduceTransparency: reduceTransparency,
                    increasedContrast: colorSchemeContrast == .increased,
                    bottomPadding: bottomInset,
                    trailingPadding: trailingInset
                )
            }
        }
        .onChange(of: coordinator.track.trackKey) { _ in
            uiState.returnToCurrentLine()
        }
        .overlay {
            if !settings.clickThroughLocked {
                ResizeEdgeHighlightOverlay(resizeState: resizeState, panelSize: uiState.panelSize)
            }
        }
        .background(
            AmbientBackgroundView(
                musicMonitor: musicMonitor,
                panelSize: uiState.panelSize,
                backgroundOpacity: settings.backgroundOpacity,
                reduceTransparency: reduceTransparency,
                increasedContrast: colorSchemeContrast == .increased,
                reduceMotion: reduceMotion
            )
        )
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(
                    Color.white.opacity(colorSchemeContrast == .increased || reduceTransparency ? 0.30 : 0.16),
                    lineWidth: colorSchemeContrast == .increased ? 1.25 : 1
                )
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
            Text("等待 Apple Music / Spotify / QQ 音乐播放…")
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

    @ViewBuilder
    private var lyricsLinesView: some View {
        let h = uiState.panelSize.height
        let isTiny = h < 130
        let isBrowsing = uiState.isUserScrolling
        let activeIdx = min(max(0, coordinator.activeLineIndex), max(0, coordinator.lines.count - 1))
        let anchorY: CGFloat = isTiny ? 0.14 : (h < 185 ? 0.28 : (h < 250 ? 0.34 : 0.36))
        let topFadeEnd: CGFloat = isTiny ? 0.0 : (h < 250 ? 0.08 : (h < 340 ? 0.13 : 0.18))
        let bottomFadeStart: CGFloat = isTiny ? 0.84 : (h < 250 ? 0.87 : 0.82)
        let topPad: CGFloat = isTiny ? 4 : (h < 250 ? max(18, h * 0.22) : max(26, h * 0.34))
        let bottomPad: CGFloat = max(56, h * 0.64)
        let rowSpacing: CGFloat = h >= 250 ? 20 : (h >= 175 ? 15 : 10)
        // Limit cached blur layers strictly to rows near the viewport (saves 50+ offscreen GPU passes)
        let maxBlurDist = max(4, Int(ceil(h / 55.0)))
        let baseFont = CGFloat(settings.fontSize)

        let isHighContrast = colorSchemeContrast == .increased
        let disableFadeMask = reduceTransparency

        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: rowSpacing) {
                Color.clear.frame(height: topPad)

                ForEach(Array(coordinator.lines.enumerated()), id: \.element.id) { index, line in
                    let isCurrent = index == activeIdx
                    let dist = abs(index - activeIdx)
                    let nearViewport = dist <= maxBlurDist

                    let baseRowOpacity: Double = {
                        if isCurrent { return 1.0 }
                        if isBrowsing { return 0.80 }
                        if index < activeIdx {
                            return dist == 1 ? 0.30 : max(0.12, 0.24 - Double(dist - 1) * 0.08)
                        } else {
                            return max(0.22, 0.56 - Double(dist - 1) * 0.14)
                        }
                    }()
                    let rowOpacity = isHighContrast && !isCurrent ? min(0.92, baseRowOpacity + 0.18) : baseRowOpacity

                    let rawBlur: CGFloat = {
                        if isCurrent || isBrowsing || !nearViewport || reduceMotion { return 0 }
                        if index < activeIdx {
                            return dist == 1 ? 3.0 : min(4.8, 3.0 + CGFloat(dist - 1) * 1.1)
                        } else {
                            return min(4.2, 1.5 + CGFloat(dist - 1) * 1.15)
                        }
                    }()
                    let contrastBlur = isHighContrast ? rawBlur * 0.6 : rawBlur
                    let effectiveBlur = (uiState.isHovering && !isBrowsing) ? contrastBlur * 0.20 : contrastBlur
                    let rowScale: CGFloat = (isCurrent || reduceMotion) ? 1.0 : (dist == 1 && index > activeIdx ? 0.96 : 0.945)

                    EquatableView(content: LyricRowView(
                        line: line,
                        isCurrent: isCurrent,
                        opacity: rowOpacity,
                        blurRadius: effectiveBlur,
                        scale: rowScale,
                        baseFont: baseFont,
                        readingMode: settings.readingMode,
                        showTranslation: settings.showTranslation,
                        isJapaneseTrack: coordinator.isJapaneseTrack,
                        reduceMotion: reduceMotion,
                        isSynced: coordinator.isSynced,
                        onTap: {
                            uiState.returnToCurrentLine()
                            if coordinator.isSynced {
                                coordinator.seekToLine(line)
                            }
                        }
                    ))
                    .background(
                        Group {
                            if isCurrent {
                                GeometryReader { geo in
                                    Color.clear.preference(
                                        key: ActiveRowFrameKey.self,
                                        value: geo.frame(in: .named("lyricsContent"))
                                    )
                                }
                            }
                        }
                    )
                    .id(line.id)
                }

                if case .translating(let progress) = coordinator.status {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini).colorScheme(.dark)
                        Text(progress)
                            .font(.system(size: 11))
                            .foregroundColor(.white.opacity(0.65))
                    }
                }

                Color.clear.frame(height: bottomPad)
            }
            .padding(.trailing, 18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .coordinateSpace(name: "lyricsContent")
            .background(
                GeometryReader { contentGeo in
                    Color.clear.preference(
                        key: LyricsContentHeightKey.self,
                        value: contentGeo.size.height
                    )
                }
            )
            .background(ScrollViewFinder(controller: uiState.scrollController))
            .onPreferenceChange(LyricsContentHeightKey.self) { contentHeight in
                uiState.scrollController.updateExpectedContentHeight(contentHeight)
            }
            .onPreferenceChange(ActiveRowFrameKey.self) { rect in
                guard rect.height > 1 else { return }
                if uiState.isUserScrolling {
                    uiState.scrollController.recordActiveRowRect(rect)
                    return
                }
                uiState.scrollController.scrollToRowRect(
                    rect,
                    trackKey: coordinator.track.trackKey,
                    anchorY: anchorY,
                    safeTopRatio: disableFadeMask ? 0.0 : topFadeEnd,
                    forceAnimated: reduceMotion ? false : nil
                )
            }
            .onChange(of: uiState.scrollToCurrentToken) { _ in
                uiState.scrollController.scrollToCurrentRow(
                    trackKey: coordinator.track.trackKey,
                    anchorY: anchorY,
                    safeTopRatio: disableFadeMask ? 0.0 : topFadeEnd,
                    animated: !reduceMotion
                )
            }
            .onChange(of: uiState.panelSize.height) { _ in
                guard !uiState.isUserScrolling else { return }
                uiState.scrollController.scrollToCurrentRow(
                    trackKey: coordinator.track.trackKey,
                    anchorY: anchorY,
                    safeTopRatio: disableFadeMask ? 0.0 : topFadeEnd,
                    animated: false
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .mask(
            LinearGradient(
                stops: disableFadeMask
                    ? [
                        .init(color: .black, location: 0.0),
                        .init(color: .black, location: 1.0)
                    ]
                    : (isTiny
                        ? [
                            .init(color: .black, location: 0.0),
                            .init(color: .black, location: bottomFadeStart),
                            .init(color: .clear, location: 1.0)
                        ]
                        : [
                            .init(color: .clear, location: 0.0),
                            .init(color: .black.opacity(0.55), location: topFadeEnd * 0.52),
                            .init(color: .black, location: topFadeEnd),
                            .init(color: .black, location: bottomFadeStart),
                            .init(color: .clear, location: 1.0)
                        ]),
                startPoint: .top,
                endPoint: .bottom
            )
        )
    }
}

private struct ActiveRowFrameKey: PreferenceKey {
    static var defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next.height > 0 {
            value = next
        }
    }
}

private struct LyricsContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 {
            value = next
        }
    }
}

/// Persistently attaches the underlying `NSScrollView` to `SmoothScrollController` once per scroll view lifetime.
private struct ScrollViewFinder: NSViewRepresentable {
    let controller: SmoothScrollController

    func makeNSView(context: Context) -> NSView {
        let v = NSView(frame: .zero)
        v.isHidden = true
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            if let sv = nsView.enclosingScrollView {
                controller.attach(scrollView: sv)
            }
        }
    }
}

// MARK: - Isolated High-FPS Subviews

private struct AmbientBackgroundView: View {
    @ObservedObject var musicMonitor: MusicMonitor
    let panelSize: NSSize
    let backgroundOpacity: Double
    let reduceTransparency: Bool
    let increasedContrast: Bool
    let reduceMotion: Bool

    var body: some View {
        // Adaptive scrim: dark covers stay lush & untouched; bright covers get extra darkening so light text stays crisp
        let brightBoost = min(0.24, max(0.0, (musicMonitor.ambientLuminance - 0.42) * 0.52))
        let contrastBoost = increasedContrast ? 0.14 : 0.0
        let scrimOpacity = min(0.76, max(0.18, backgroundOpacity * 0.48) + brightBoost + contrastBoost)

        ZStack {
            if reduceTransparency {
                Color(red: 0.09, green: 0.10, blue: 0.13)
            } else {
                LinearGradient(
                    colors: [
                        Color(red: 0.16, green: 0.29, blue: 0.56),
                        Color(red: 0.26, green: 0.24, blue: 0.46),
                        Color(red: 0.14, green: 0.23, blue: 0.44)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )

                // High-resolution 256px vibrancy-boosted ambient backdrop (0% live GPU blur cost per frame)
                if let art = musicMonitor.ambientArtworkImage {
                    Image(nsImage: art)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFill()
                        .frame(width: panelSize.width, height: panelSize.height)
                        .clipped()
                        .scaleEffect(1.18)
                        .opacity(0.86)
                        .id(ObjectIdentifier(art))
                        .transition(.opacity)
                }

                // Subtle Apple Music-style luminous glass sheen + adaptive legibility scrim
                LinearGradient(
                    colors: [
                        Color.white.opacity(0.09),
                        Color.clear,
                        Color.black.opacity(0.16)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )

                Color.black.opacity(scrimOpacity)
            }
        }
        .frame(width: panelSize.width, height: panelSize.height)
        .clipped()
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.45), value: musicMonitor.ambientArtworkImage)
    }
}

/// Unified iOS Apple Music portrait layout that smoothly morphs (scales & repositions)
/// the same artwork and title/artist views between Cover-Only Mode and Lyrics Mode.
private struct PortraitPlayerContainerView<LyricsContent: View>: View {
    @ObservedObject var musicMonitor: MusicMonitor
    @ObservedObject var settings: AppSettings
    @ObservedObject var uiState: OverlayUIState
    @ObservedObject var controlPulse: ControlPulseState
    let progressModel: PlaybackProgressModel
    let panelSize: NSSize
    let reduceMotion: Bool
    @ViewBuilder let lyricsContent: () -> LyricsContent

    var body: some View {
        let w = panelSize.width
        let h = panelSize.height
        let isCoverOnly = uiState.isLyricsHidden
        let track = musicMonitor.currentTrack
        let hasTrack = !track.isEmpty

        let padH: CGFloat = min(28, max(18, w * 0.072))
        let contentW: CGFloat = max(120, w - padH * 2)
        let showControls = settings.showPlaybackControls
        let showProgress = showControls && hasTrack && track.duration > 1 && h >= 310
        let dockH: CGFloat = showControls ? (showProgress ? 92 : 44) : 0
        let dockBottomPad: CGFloat = isCoverOnly
            ? min(38, max(20, h * 0.068))
            : min(22, max(14, h * 0.036))

        // Lyrics-mode header geometry (top-left compact thumbnail + title/artist)
        let smallArtSize: CGFloat = min(52, max(42, w * 0.15))
        let smallArtX: CGFloat = padH
        let smallArtY: CGFloat = min(24, max(14, h * 0.036))
        let smallCorner: CGFloat = min(9, max(6, smallArtSize * 0.16))
        let metaSmallX: CGFloat = padH + smallArtSize + 12
        let metaSmallY: CGFloat = smallArtY + max(0, (smallArtSize - 36) * 0.5)
        let reserveTopPillW: CGFloat = (!isCoverOnly && uiState.isNearTopRightCorner && !settings.clickThroughLocked) ? 100 : 0
        let metaSmallW: CGFloat = max(48, contentW - smallArtSize - 12 - reserveTopPillW)

        // Cover-only hero geometry (Apple Music iOS Now Playing proportions)
        let metaBlockH: CGFloat = 44
        let metaGapAboveDock: CGFloat = 18
        let metaBigY: CGFloat = max(smallArtY + 120, h - dockBottomPad - dockH - metaGapAboveDock - metaBlockH)
        let topSafeY: CGFloat = min(54, max(28, h * 0.095))
        let availArtH: CGFloat = max(96, metaBigY - topSafeY - 22)
        let bigArtSize: CGFloat = min(contentW, min(340, availArtH))
        let bigArtX: CGFloat = (w - bigArtSize) * 0.5
        let bigArtY: CGFloat = topSafeY + max(0, (availArtH - bigArtSize) * 0.45)
        let bigCorner: CGFloat = min(16, max(10, bigArtSize * 0.058))

        // Interpolated morph targets
        let artSize = isCoverOnly ? bigArtSize : smallArtSize
        let artX = isCoverOnly ? bigArtX : smallArtX
        let artY = isCoverOnly ? bigArtY : smallArtY
        let artCorner = isCoverOnly ? bigCorner : smallCorner
        let metaX = isCoverOnly ? padH : metaSmallX
        let metaY = isCoverOnly ? metaBigY : metaSmallY
        let metaW = isCoverOnly ? contentW : metaSmallW

        let isArtworkExpanded = !hasTrack || track.isPlaying
        let pauseScale: CGFloat = (reduceMotion || isArtworkExpanded) ? 1.0 : (isCoverOnly ? 0.86 : 0.88)
        let shadowRadius = isCoverOnly ? min(18, max(8, artSize * 0.06)) : 7
        let morphAnim: Animation? = reduceMotion ? nil : .spring(response: 0.46, dampingFraction: 0.84)

        let lyricsTopY = smallArtY + smallArtSize + 10
        let lyricsBottomY = h - dockBottomPad - dockH - 10
        let lyricsH = max(40, lyricsBottomY - lyricsTopY)

        ZStack(alignment: .topLeading) {
            // 1. Middle lyrics stream (scales & fades smoothly out of the way in Cover-Only mode)
            lyricsContent()
                .frame(width: contentW, height: lyricsH, alignment: .topLeading)
                .offset(x: padH, y: lyricsTopY)
                .opacity(isCoverOnly ? 0.0 : 1.0)
                .scaleEffect(isCoverOnly ? 0.94 : 1.0, anchor: .center)
                .allowsHitTesting(!isCoverOnly)
                .animation(morphAnim, value: isCoverOnly)

            // 2. Single persistent Artwork view that smoothly scales & flies between hero & thumbnail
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
                            .font(.system(size: max(16, artSize * 0.28), weight: .medium))
                            .foregroundColor(.white.opacity(0.55))
                    )
                }
            }
            .frame(width: artSize, height: artSize)
            .clipShape(RoundedRectangle(cornerRadius: artCorner, style: .continuous))
            .shadow(
                color: .black.opacity(isArtworkExpanded ? 0.34 : 0.18),
                radius: isArtworkExpanded ? shadowRadius : shadowRadius * 0.55,
                y: isArtworkExpanded ? (isCoverOnly ? 6 : 3) : 2
            )
            .scaleEffect(pauseScale)
            .offset(x: artX, y: artY)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.35), value: musicMonitor.artworkImage)
            .animation(reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.72), value: isArtworkExpanded)
            .animation(morphAnim, value: isCoverOnly)
            .onTapGesture {
                uiState.isLyricsHidden.toggle()
            }
            .help(isCoverOnly ? "点击封面返回歌词显示模式" : "点击封面切换纯封面模式")

            // 3. Single persistent Title & Artist view that glides between header and above progress bar
            VStack(alignment: .leading, spacing: 2) {
                Text(hasTrack ? track.name : "等待播放")
                    .font(.system(size: isCoverOnly ? 17.5 : 14.5, weight: .bold))
                    .foregroundColor(.white.opacity(0.95))
                    .lineLimit(1)
                    .truncationMode(.tail)

                if hasTrack && !track.artist.isEmpty {
                    Text(track.artist)
                        .font(.system(size: isCoverOnly ? 14.0 : 12.5, weight: .regular))
                        .foregroundColor(.white.opacity(0.74))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .frame(width: metaW, alignment: .leading)
            .offset(x: metaX, y: metaY)
            .animation(morphAnim, value: isCoverOnly)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: uiState.isNearTopRightCorner)

            // 4. Persistent Bottom Dock (Progress Bar + Playback Controls)
            if showControls {
                PortraitBottomDockView(
                    musicMonitor: musicMonitor,
                    uiState: uiState,
                    controlPulse: controlPulse,
                    progressModel: progressModel,
                    contentWidth: contentW,
                    panelHeight: h
                )
                .offset(x: padH, y: h - dockBottomPad - dockH)
                .animation(morphAnim, value: isCoverOnly)
            }
        }
        .frame(width: w, height: h, alignment: .topLeading)
    }
}

/// iOS Apple Music-style bottom progress bar + playback controls dock for portrait orientation.
private struct PortraitBottomDockView: View {
    @ObservedObject var musicMonitor: MusicMonitor
    @ObservedObject var uiState: OverlayUIState
    @ObservedObject var controlPulse: ControlPulseState
    let progressModel: PlaybackProgressModel
    let contentWidth: CGFloat
    let panelHeight: CGFloat

    var body: some View {
        let track = musicMonitor.currentTrack
        let hasTrack = !track.isEmpty
        let showProgress = hasTrack && track.duration > 1 && panelHeight >= 310
        let isPlaying = track.isPlaying
        let btnOpacity = uiState.isHovering ? 0.96 : 0.86
        let btnSpacing = min(44, max(22, contentWidth * 0.14))

        VStack(spacing: 10) {
            if showProgress {
                PlaybackProgressBarView(
                    progressModel: progressModel,
                    uiState: uiState,
                    width: contentWidth,
                    onSeek: { target in
                        musicMonitor.seek(to: target)
                    }
                )
                .frame(width: contentWidth, height: 30)
            }

            HStack(spacing: btnSpacing) {
                Button {
                    controlPulse.trigger(.previous)
                    musicMonitor.previousTrack()
                } label: {
                    Image(systemName: "backward.fill")
                        .font(.system(size: 19, weight: .semibold))
                        .opacity(controlPulse.pulsedControl == .previous ? 0.42 : 1.0)
                        .scaleEffect(controlPulse.pulsedControl == .previous ? 0.88 : 1.0)
                        .frame(width: 34, height: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .animation(.easeOut(duration: 0.18), value: controlPulse.pulsedControl)
                .help("上一首")
                .accessibilityLabel("上一首")

                Button {
                    controlPulse.trigger(.playPause)
                    musicMonitor.togglePlayPause()
                } label: {
                    ZStack {
                        Image(systemName: "pause.fill")
                            .font(.system(size: 26, weight: .bold))
                            .opacity(isPlaying ? (controlPulse.pulsedControl == .playPause ? 0.55 : 1.0) : 0.0)
                            .scaleEffect(isPlaying ? (controlPulse.pulsedControl == .playPause ? 0.88 : 1.0) : 0.6)

                        Image(systemName: "play.fill")
                            .font(.system(size: 26, weight: .bold))
                            .opacity(isPlaying ? 0.0 : (controlPulse.pulsedControl == .playPause ? 0.55 : 1.0))
                            .scaleEffect(isPlaying ? 0.6 : (controlPulse.pulsedControl == .playPause ? 0.88 : 1.0))
                    }
                    .frame(width: 40, height: 36)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .animation(.easeInOut(duration: 0.22), value: isPlaying)
                .animation(.easeOut(duration: 0.16), value: controlPulse.pulsedControl)
                .help(isPlaying ? "暂停" : "播放")
                .accessibilityLabel(isPlaying ? "暂停" : "播放")

                Button {
                    controlPulse.trigger(.next)
                    musicMonitor.nextTrack()
                } label: {
                    Image(systemName: "forward.fill")
                        .font(.system(size: 19, weight: .semibold))
                        .opacity(controlPulse.pulsedControl == .next ? 0.42 : 1.0)
                        .scaleEffect(controlPulse.pulsedControl == .next ? 0.88 : 1.0)
                        .frame(width: 34, height: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .animation(.easeOut(duration: 0.18), value: controlPulse.pulsedControl)
                .help("下一首")
                .accessibilityLabel("下一首")
            }
            .foregroundColor(.white.opacity(btnOpacity))
            .shadow(color: .black.opacity(0.26), radius: 2, y: 1)
            .frame(maxWidth: .infinity, alignment: .center)
            .animation(.easeOut(duration: 0.15), value: uiState.isHovering)
        }
        .frame(width: contentWidth)
    }
}

private struct LeftArtworkColumnView: View {
    @ObservedObject var musicMonitor: MusicMonitor
    @ObservedObject var settings: AppSettings
    @ObservedObject var uiState: OverlayUIState
    @ObservedObject var controlPulse: ControlPulseState
    let progressModel: PlaybackProgressModel
    let outerPadV: CGFloat
    let isCoverOnly: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static func computedArtSize(
        w: CGFloat,
        h: CGFloat,
        outerPadV: CGFloat,
        hasTrack: Bool,
        trackDuration: TimeInterval,
        showPlaybackControls: Bool,
        isCoverOnly: Bool
    ) -> CGFloat {
        let wantControls = showPlaybackControls && h >= 118 && w >= 260
        let wantMeta = hasTrack && (isCoverOnly ? (h >= 210 && w >= 260) : (h >= 245 && w >= 380))
        let wantProgress = hasTrack && trackDuration > 1 && (isCoverOnly ? (h >= 250 && w >= 280) : (h >= 290 && w >= 420))

        let controlsHeight: CGFloat = wantControls ? min(34, max(22, h * 0.092)) : 0
        let metaHeight: CGFloat = wantMeta ? (h >= 340 ? 38 : 33) : 0
        let progressHeight: CGFloat = wantProgress ? 24 : 0

        let metaGap: CGFloat = wantMeta ? min(14, max(9, h * 0.03)) : 0
        let progressGap: CGFloat = wantProgress ? min(14, max(8, h * 0.028)) : 0
        let controlsGap: CGFloat = wantControls ? (wantProgress ? min(14, max(8, h * 0.026)) : min(14, max(7, h * 0.035))) : 0

        let maxArtW = isCoverOnly ? max(48, w - 36) : max(48, w * (wantMeta ? 0.37 : 0.31))
        let extraFullH = (wantMeta ? metaHeight + metaGap : 0)
            + (wantProgress ? progressHeight + progressGap : 0)
            + (wantControls ? controlsHeight + controlsGap : 0)
        let candidateArtFull = min(310, min(maxArtW, h - outerPadV * 2 - extraFullH))

        let showProgress = wantProgress && candidateArtFull >= 122
        let extraAfterProgressH = (wantMeta ? metaHeight + metaGap : 0)
            + (showProgress ? progressHeight + progressGap : 0)
            + (wantControls ? controlsHeight + controlsGap : 0)
        let candidateArtMeta = min(310, min(maxArtW, h - outerPadV * 2 - extraAfterProgressH))

        let showMeta = wantMeta && candidateArtMeta >= 106
        let extraAfterMetaH = (showMeta ? metaHeight + metaGap : 0)
            + (showProgress ? progressHeight + progressGap : 0)
            + (wantControls ? controlsHeight + controlsGap : 0)
        let candidateArtCtrl = min(310, min(maxArtW, h - outerPadV * 2 - extraAfterMetaH))

        let showControls = wantControls && candidateArtCtrl >= 74
        let finalExtraH = (showMeta ? metaHeight + metaGap : 0)
            + (showProgress ? progressHeight + progressGap : 0)
            + (showControls ? controlsHeight + controlsGap : 0)
        let availHForArt = max(48, h - outerPadV * 2 - finalExtraH)
        return min(310, max(48, min(availHForArt, maxArtW)))
    }

    var body: some View {
        let w = uiState.panelSize.width
        let h = uiState.panelSize.height
        let track = musicMonitor.currentTrack
        let hasTrack = !track.isEmpty

        let wantControls = settings.showPlaybackControls && h >= 118 && w >= 260
        let wantMeta = hasTrack && (isCoverOnly ? (h >= 210 && w >= 260) : (h >= 245 && w >= 380))
        let wantProgress = hasTrack && track.duration > 1 && (isCoverOnly ? (h >= 250 && w >= 280) : (h >= 290 && w >= 420))

        let controlsHeight: CGFloat = wantControls ? min(34, max(22, h * 0.092)) : 0
        let metaHeight: CGFloat = wantMeta ? (h >= 340 ? 38 : 33) : 0
        let progressHeight: CGFloat = wantProgress ? 24 : 0

        let metaGap: CGFloat = wantMeta ? min(14, max(9, h * 0.03)) : 0
        let progressGap: CGFloat = wantProgress ? min(14, max(8, h * 0.028)) : 0
        let controlsGap: CGFloat = wantControls ? (wantProgress ? min(14, max(8, h * 0.026)) : min(14, max(7, h * 0.035))) : 0

        let maxArtW = isCoverOnly ? max(48, w - 36) : max(48, w * (wantMeta ? 0.37 : 0.31))
        let extraFullH = (wantMeta ? metaHeight + metaGap : 0)
            + (wantProgress ? progressHeight + progressGap : 0)
            + (wantControls ? controlsHeight + controlsGap : 0)
        let candidateArtFull = min(310, min(maxArtW, h - outerPadV * 2 - extraFullH))

        // Gracefully degrade optional rows if window aspect ratio would squish the cover too small
        let showProgress = wantProgress && candidateArtFull >= 122
        let extraAfterProgressH = (wantMeta ? metaHeight + metaGap : 0)
            + (showProgress ? progressHeight + progressGap : 0)
            + (wantControls ? controlsHeight + controlsGap : 0)
        let candidateArtMeta = min(310, min(maxArtW, h - outerPadV * 2 - extraAfterProgressH))

        let showMeta = wantMeta && candidateArtMeta >= 106
        let extraAfterMetaH = (showMeta ? metaHeight + metaGap : 0)
            + (showProgress ? progressHeight + progressGap : 0)
            + (wantControls ? controlsHeight + controlsGap : 0)
        let candidateArtCtrl = min(310, min(maxArtW, h - outerPadV * 2 - extraAfterMetaH))

        let showControls = wantControls && candidateArtCtrl >= 74
        let finalExtraH = (showMeta ? metaHeight + metaGap : 0)
            + (showProgress ? progressHeight + progressGap : 0)
            + (showControls ? controlsHeight + controlsGap : 0)
        let availHForArt = max(48, h - outerPadV * 2 - finalExtraH)
        let artSize = min(310, max(48, min(availHForArt, maxArtW)))
        let cornerRadius = min(16, max(8, artSize * 0.075))

        let isArtworkExpanded = !hasTrack || track.isPlaying
        let artworkScale: CGFloat = (reduceMotion || isArtworkExpanded) ? 1.0 : 0.86
        let shadowRadius = min(16, max(6, artSize * 0.06))

        VStack(alignment: .leading, spacing: 0) {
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
                            .font(.system(size: max(18, artSize * 0.32), weight: .medium))
                            .foregroundColor(.white.opacity(0.55))
                    )
                }
            }
            .frame(width: artSize, height: artSize)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .shadow(
                color: .black.opacity(isArtworkExpanded ? 0.34 : 0.20),
                radius: isArtworkExpanded ? shadowRadius : shadowRadius * 0.55,
                y: isArtworkExpanded ? 5 : 2
            )
            .scaleEffect(artworkScale)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.4), value: musicMonitor.artworkImage)
            .animation(reduceMotion ? nil : .spring(response: 0.44, dampingFraction: 0.72), value: isArtworkExpanded)
            .onTapGesture {
                withAnimation(reduceMotion ? nil : .spring(response: 0.46, dampingFraction: 0.84)) {
                    uiState.isLyricsHidden.toggle()
                }
            }
            .help(isCoverOnly ? "点击封面返回歌词显示模式" : "点击封面切换封面模式")

            if showMeta {
                let titleSize = min(15.5, max(12.5, artSize * 0.064))
                let subSize = min(12.5, max(10.5, artSize * 0.052))
                let subtitle: String = {
                    if artSize >= 175 && !track.album.isEmpty && track.album != track.name {
                        return "\(track.artist) — \(track.album)"
                    }
                    return track.artist
                }()

                VStack(alignment: .leading, spacing: 2) {
                    Text(track.name)
                        .font(.system(size: titleSize, weight: .semibold))
                        .foregroundColor(.white.opacity(0.94))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: max(11, subSize), weight: .regular))
                            .foregroundColor(.white.opacity(0.74))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .frame(width: artSize, height: metaHeight, alignment: .leading)
                .padding(.top, metaGap)
            }

            if showProgress {
                PlaybackProgressBarView(
                    progressModel: progressModel,
                    uiState: uiState,
                    width: artSize,
                    onSeek: { target in
                        musicMonitor.seek(to: target)
                    }
                )
                .frame(width: artSize, height: progressHeight + 6)
                .padding(.top, progressGap)
            }

            if showControls {
                // Strictly bounded button slots (>=20pt macOS minimum hit region) so controls NEVER overflow artSize
                let sideSlot = max(20, min(controlsHeight, floor(artSize * 0.27)))
                let playSlot = max(24, min(controlsHeight + 4, floor(artSize * 0.32)))
                let freeSpace = max(0, artSize - sideSlot * 2 - playSlot)
                let btnSpacing = min(30, max(2, freeSpace * 0.36))
                let sideIconSize = min(18, max(11, sideSlot * 0.56))
                let playIconSize = min(24, max(13, playSlot * 0.66))
                let btnOpacity = uiState.isHovering ? 0.96 : 0.82
                let isPlaying = track.isPlaying

                HStack(spacing: btnSpacing) {
                    Button {
                        controlPulse.trigger(.previous)
                        musicMonitor.previousTrack()
                    } label: {
                        Image(systemName: "backward.fill")
                            .font(.system(size: sideIconSize, weight: .semibold))
                            .opacity(controlPulse.pulsedControl == .previous ? 0.42 : 1.0)
                            .scaleEffect(controlPulse.pulsedControl == .previous ? 0.88 : 1.0)
                            .frame(width: sideSlot, height: max(22, controlsHeight))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .animation(.easeOut(duration: 0.18), value: controlPulse.pulsedControl)
                    .help("上一首")
                    .accessibilityLabel("上一首")

                    Button {
                        controlPulse.trigger(.playPause)
                        musicMonitor.togglePlayPause()
                    } label: {
                        ZStack {
                            Image(systemName: "pause.fill")
                                .font(.system(size: playIconSize, weight: .bold))
                                .opacity(isPlaying ? (controlPulse.pulsedControl == .playPause ? 0.55 : 1.0) : 0.0)
                                .scaleEffect(isPlaying ? (controlPulse.pulsedControl == .playPause ? 0.88 : 1.0) : 0.6)

                            Image(systemName: "play.fill")
                                .font(.system(size: playIconSize, weight: .bold))
                                .opacity(isPlaying ? 0.0 : (controlPulse.pulsedControl == .playPause ? 0.55 : 1.0))
                                .scaleEffect(isPlaying ? 0.6 : (controlPulse.pulsedControl == .playPause ? 0.88 : 1.0))
                        }
                        .frame(width: playSlot, height: max(22, controlsHeight))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .animation(.easeInOut(duration: 0.22), value: isPlaying)
                    .animation(.easeOut(duration: 0.16), value: controlPulse.pulsedControl)
                    .help(isPlaying ? "暂停" : "播放")
                    .accessibilityLabel(isPlaying ? "暂停" : "播放")

                    Button {
                        controlPulse.trigger(.next)
                        musicMonitor.nextTrack()
                    } label: {
                        Image(systemName: "forward.fill")
                            .font(.system(size: sideIconSize, weight: .semibold))
                            .opacity(controlPulse.pulsedControl == .next ? 0.42 : 1.0)
                            .scaleEffect(controlPulse.pulsedControl == .next ? 0.88 : 1.0)
                            .frame(width: sideSlot, height: max(22, controlsHeight))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .animation(.easeOut(duration: 0.18), value: controlPulse.pulsedControl)
                    .help("下一首")
                    .accessibilityLabel("下一首")
                }
                .foregroundColor(.white.opacity(btnOpacity))
                .shadow(color: .black.opacity(0.28), radius: 2, y: 1)
                .frame(width: artSize, height: max(22, controlsHeight), alignment: .center)
                .padding(.top, controlsGap)
                .animation(.easeOut(duration: 0.15), value: uiState.isHovering)
            }
        }
        .frame(width: artSize)
        .animation(reduceMotion ? nil : .spring(response: 0.46, dampingFraction: 0.84), value: isCoverOnly)
    }
}

/// Apple Music-style interactive progress bar with hover thickening, live drag-scrub preview,
/// 20pt hit region, and 11pt legible monospaced timestamps.
private struct PlaybackProgressBarView: View {
    @ObservedObject var progressModel: PlaybackProgressModel
    let uiState: OverlayUIState
    let width: CGFloat
    let onSeek: (TimeInterval) -> Void

    var body: some View {
        let dur = max(1.0, progressModel.duration)
        let activeRatio: Double = {
            if let scrub = progressModel.scrubRatio {
                return max(0, min(1, scrub))
            }
            return max(0, min(1, progressModel.position / dur))
        }()
        let displayedPos = activeRatio * dur
        let remaining = max(0, dur - displayedPos)
        let isEngaged = progressModel.isHoveringBar || progressModel.scrubRatio != nil
        let barHeight: CGFloat = isEngaged ? 6.5 : 4.5
        let fillW = max(barHeight, width * CGFloat(activeRatio))

        VStack(spacing: 3) {
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(isEngaged ? 0.28 : 0.22))
                    .frame(width: width, height: barHeight)

                Capsule()
                    .fill(Color.white.opacity(isEngaged ? 0.94 : 0.78))
                    .frame(width: fillW, height: barHeight)

                if isEngaged {
                    Circle()
                        .fill(Color.white)
                        .frame(width: 9, height: 9)
                        .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
                        .offset(x: min(max(0, fillW - 4.5), max(0, width - 9)))
                }
            }
            .frame(width: width, height: 20, alignment: .center)
            .contentShape(Rectangle())
            .animation(.easeOut(duration: 0.16), value: isEngaged)
            .onHover { hovering in
                uiState.isHoveringProgressBar = hovering
                if progressModel.isHoveringBar != hovering {
                    progressModel.isHoveringBar = hovering
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let frac = max(0, min(1, Double(value.location.x / max(1, width))))
                        progressModel.scrubRatio = frac
                    }
                    .onEnded { value in
                        let frac = max(0, min(1, Double(value.location.x / max(1, width))))
                        progressModel.scrubRatio = nil
                        onSeek(frac * dur)
                    }
            )
            .help("点击或拖动进度条跳转播放位置")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("播放进度")
            .accessibilityValue("\(Self.formatTime(displayedPos)) / \(Self.formatTime(dur))")

            HStack {
                Text(Self.formatTime(displayedPos))
                Spacer()
                Text("-\(Self.formatTime(remaining))")
            }
            .font(.system(size: 11, weight: .medium).monospacedDigit())
            .foregroundColor(.white.opacity(isEngaged ? 0.88 : 0.72))
        }
    }

    private static func formatTime(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let mins = total / 60
        let secs = total % 60
        return String(format: "%d:%02d", mins, secs)
    }
}

private struct BottomTrailingAccessoryView: View {
    @ObservedObject var coordinator: LyricsCoordinator
    @ObservedObject var settings: AppSettings
    @ObservedObject var uiState: OverlayUIState
    @ObservedObject var resizeState: ResizeHighlightState
    let reduceMotion: Bool
    let reduceTransparency: Bool
    let increasedContrast: Bool
    let bottomPadding: CGFloat
    let trailingPadding: CGFloat

    private var readingBadgeText: String {
        switch settings.readingMode {
        case .romaji: return "R"
        case .kana, .none: return "あ"
        case .both: return "あR"
        }
    }

    private var readingHelpText: String {
        switch settings.readingMode {
        case .none: return "开启日语注音（点击切换罗马音）"
        case .romaji: return "注音：罗马音（点击切换假名）"
        case .kana: return "注音：假名（点击关闭）"
        case .both: return "注音：假名 + 罗马音（点击关闭）"
        }
    }

    private func cycleReadingMode() {
        switch settings.readingMode {
        case .none: settings.readingMode = .romaji
        case .romaji: settings.readingMode = .kana
        case .kana, .both: settings.readingMode = .none
        }
    }

    @ViewBuilder
    private var translateIcon: some View {
        if #available(macOS 15.0, *) {
            Image(systemName: "translate")
                .font(.system(size: 11.5, weight: .semibold))
        } else {
            Text("译")
                .font(.system(size: 11, weight: .bold))
        }
    }

    var body: some View {
        let showQuickToggles = !uiState.isLyricsHidden && !coordinator.lines.isEmpty && uiState.panelSize.height >= 125

        if !uiState.isLyricsHidden && uiState.isUserScrolling {
            Button {
                uiState.returnToCurrentLine()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 10, weight: .semibold))
                    Text("回到当前")
                        .font(.system(size: 11, weight: .medium))
                }
                .foregroundColor(.white.opacity(0.95))
                .shadow(color: .black.opacity(0.22), radius: 1.5, y: 0.5)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .frame(minHeight: 24)
                .modifier(
                    LiquidGlassCapsuleModifier(
                        reduceTransparency: reduceTransparency,
                        increasedContrast: increasedContrast
                    )
                )
                .contentShape(Capsule())
            }
            .buttonStyle(HUDIconButtonStyle())
            .onHover { uiState.isHoveringBottomControls = $0 }
            .onDisappear { uiState.isHoveringBottomControls = false }
            .padding(.trailing, trailingPadding)
            .padding(.bottom, bottomPadding)
            .accessibilityLabel("回到当前播放歌词")
            .transition(reduceMotion ? .identity : .opacity)
        } else if showQuickToggles {
            let translationOn = settings.showTranslation
            let readingOn = settings.readingMode != .none

            HStack(spacing: 4) {
                Button {
                    settings.showTranslation.toggle()
                } label: {
                    translateIcon
                        .foregroundColor(translationOn ? Color.black.opacity(0.84) : Color.white.opacity(0.84))
                        .frame(width: 24, height: 24)
                        .background(
                            Circle()
                                .fill(Color.white.opacity(translationOn ? 0.92 : 0.0))
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(HUDIconButtonStyle())
                .help(translationOn ? "隐藏中文译文" : "显示中文译文")
                .accessibilityLabel(translationOn ? "隐藏中文译文" : "显示中文译文")

                if coordinator.isJapaneseTrack {
                    Button {
                        cycleReadingMode()
                    } label: {
                        Text(readingBadgeText)
                            .font(.system(size: 11, weight: .bold, design: .rounded))
                            .foregroundColor(readingOn ? Color.black.opacity(0.84) : Color.white.opacity(0.84))
                            .frame(width: 24, height: 24)
                            .background(
                                Circle()
                                    .fill(Color.white.opacity(readingOn ? 0.92 : 0.0))
                            )
                            .contentShape(Circle())
                    }
                    .buttonStyle(HUDIconButtonStyle())
                    .help(readingHelpText)
                    .accessibilityLabel(readingHelpText)
                }
            }
            .padding(.horizontal, 5)
            .padding(.vertical, 3)
            .modifier(
                LiquidGlassCapsuleModifier(
                    reduceTransparency: reduceTransparency,
                    increasedContrast: increasedContrast
                )
            )
            .onHover { uiState.isHoveringBottomControls = $0 }
            .onDisappear { uiState.isHoveringBottomControls = false }
            .padding(.trailing, trailingPadding)
            .padding(.bottom, bottomPadding)
            .opacity(uiState.isHovering && !resizeState.activeResizeEdges.isAny ? 1.0 : 0.0)
            .allowsHitTesting(uiState.isHovering && !resizeState.activeResizeEdges.isAny)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: uiState.isHovering)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: translationOn)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: settings.readingMode)
        } else if uiState.isHovering && !resizeState.activeResizeEdges.isAny {
            Image(systemName: "arrow.up.left.and.arrow.down.right")
                .font(.system(size: 9))
                .foregroundColor(.white.opacity(0.45))
                .padding(10)
                .allowsHitTesting(false)
        }
    }
}

/// Native macOS 26+ Liquid Glass capsule with a handcrafted refractive glass fallback for macOS 13–25.
private struct LiquidGlassCapsuleModifier: ViewModifier {
    let reduceTransparency: Bool
    let increasedContrast: Bool

    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background(
                    Capsule()
                        .fill(Color(red: 0.14, green: 0.15, blue: 0.19))
                )
                .overlay(
                    Capsule()
                        .strokeBorder(Color.white.opacity(increasedContrast ? 0.45 : 0.28), lineWidth: 0.9)
                )
        } else if #available(macOS 26.0, *) {
            content
                .background(
                    Capsule()
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(0.14),
                                    Color.white.opacity(0.02),
                                    Color.white.opacity(0.07)
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                )
                .glassEffect(.clear.interactive(), in: Capsule())
                .overlay(
                    // Restore Apple Music-style directional specular rim (non-activating NSPanels dim native glass rim)
                    Capsule()
                        .strokeBorder(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(increasedContrast ? 0.82 : 0.64),
                                    Color.white.opacity(increasedContrast ? 0.26 : 0.14),
                                    Color.white.opacity(increasedContrast ? 0.18 : 0.10),
                                    Color.white.opacity(increasedContrast ? 0.64 : 0.46)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 0.9
                        )
                        .allowsHitTesting(false)
                )
                .shadow(color: .black.opacity(0.24), radius: 8, y: 2)
        } else {
            content
                .background(
                    Capsule()
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(0.18),
                                    Color.white.opacity(0.05),
                                    Color.white.opacity(0.10)
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                )
                .overlay(
                    Capsule()
                        .strokeBorder(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(increasedContrast ? 0.78 : 0.58),
                                    Color.white.opacity(increasedContrast ? 0.28 : 0.14),
                                    Color.white.opacity(increasedContrast ? 0.56 : 0.38)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 0.85
                        )
                        .allowsHitTesting(false)
                )
                .shadow(color: .black.opacity(0.18), radius: 7, y: 2)
        }
    }
}

private struct HUDIconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                Circle()
                    .fill(Color.white.opacity(configuration.isPressed ? 0.22 : 0.0))
            )
            .scaleEffect(configuration.isPressed ? 0.92 : 1.0)
            .opacity(configuration.isPressed ? 0.85 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

private struct ResizeEdgeHighlightOverlay: View {
    @ObservedObject var resizeState: ResizeHighlightState
    let panelSize: NSSize

    var body: some View {
        let edges = resizeState.activeResizeEdges
        let w = panelSize.width
        let h = panelSize.height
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
        .animation(.easeOut(duration: 0.14), value: edges)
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
}

/// Equatable lyric row with authentic Apple Music progressive optical depth-of-field blur
/// on visible rows only, constant font weight (zero text re-layout), and smooth GPU transitions.
private struct LyricRowView: View, Equatable {
    let line: LyricLine
    let isCurrent: Bool
    let opacity: Double
    let blurRadius: CGFloat
    let scale: CGFloat
    let baseFont: CGFloat
    let readingMode: ReadingMode
    let showTranslation: Bool
    let isJapaneseTrack: Bool
    let reduceMotion: Bool
    let isSynced: Bool
    let onTap: () -> Void

    static func == (lhs: LyricRowView, rhs: LyricRowView) -> Bool {
        lhs.line == rhs.line
            && lhs.isCurrent == rhs.isCurrent
            && abs(lhs.opacity - rhs.opacity) < 0.005
            && abs(lhs.blurRadius - rhs.blurRadius) < 0.05
            && abs(lhs.scale - rhs.scale) < 0.001
            && lhs.baseFont == rhs.baseFont
            && lhs.readingMode == rhs.readingMode
            && lhs.showTranslation == rhs.showTranslation
            && lhs.isJapaneseTrack == rhs.isJapaneseTrack
            && lhs.reduceMotion == rhs.reduceMotion
            && lhs.isSynced == rhs.isSynced
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(line.original)
                .font(.system(size: baseFont, weight: .bold))
                .foregroundColor(.white)
                .lineLimit(3)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .shadow(color: isCurrent ? .black.opacity(0.30) : .clear, radius: isCurrent ? 2.5 : 0, y: isCurrent ? 1 : 0)

            switch readingMode {
            case .none:
                EmptyView()
            case .kana:
                if isJapaneseTrack, let kana = line.kana, !kana.isEmpty {
                    Text(kana)
                        .font(.system(size: max(11, baseFont * 0.64), weight: .medium))
                        .foregroundColor(.cyan.opacity(0.9))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            case .romaji:
                if let romaji = line.romaji, !romaji.isEmpty {
                    Text(romaji)
                        .font(.system(size: max(11, baseFont * 0.62), weight: .medium, design: .rounded))
                        .foregroundColor(.white.opacity(0.84))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            case .both:
                if isJapaneseTrack, let kana = line.kana, !kana.isEmpty {
                    Text(kana)
                        .font(.system(size: max(11, baseFont * 0.62), weight: .medium))
                        .foregroundColor(.cyan.opacity(0.88))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let romaji = line.romaji, !romaji.isEmpty {
                    Text(romaji)
                        .font(.system(size: max(11, baseFont * 0.58), weight: .medium, design: .rounded))
                        .foregroundColor(.white.opacity(0.76))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if showTranslation, let zh = line.translation, !zh.isEmpty {
                Text(zh)
                    .font(.system(size: max(12, baseFont * 0.82), weight: .medium))
                    .foregroundColor(Color(red: 1.0, green: 0.93, blue: 0.68).opacity(0.96))
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .shadow(color: isCurrent ? .black.opacity(0.24) : .clear, radius: isCurrent ? 2 : 0, y: isCurrent ? 1 : 0)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .opacity(opacity)
        .blur(radius: blurRadius)
        .scaleEffect(scale, anchor: .leading)
        .contentShape(Rectangle())
        .animation(reduceMotion ? nil : .easeOut(duration: 0.30), value: opacity)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.30), value: blurRadius)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.30), value: scale)
        .onTapGesture(perform: onTap)
        .accessibilityElement(children: .combine)
        .accessibilityHint(isSynced ? "点击跳转到此句" : "")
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
