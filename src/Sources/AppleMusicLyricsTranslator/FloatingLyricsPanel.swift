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

    static func hitTest(location loc: NSPoint, in size: NSSize, isLyricsHidden: Bool = false) -> ActiveResizeEdges {
        if ToolbarHitTest.isInTopRightToolbar(location: loc, in: size, isLyricsHidden: isLyricsHidden) {
            return .none
        }
        let edge: CGFloat = 14
        let onLeft = loc.x <= edge
        let onRight = loc.x >= size.width - edge
        let onBottom = loc.y <= edge
        let onTop: Bool
        if ToolbarHitTest.isPortraitLayout(size: size) {
            onTop = loc.y >= size.height - edge
        } else {
            onTop = loc.y >= size.height - edge && (loc.x <= size.width - 125 || loc.x >= size.width - 10)
        }
        return ActiveResizeEdges(left: onLeft, right: onRight, top: onTop, bottom: onBottom)
    }
}

enum PlaybackControlKind: Equatable {
    case previous
    case next
}

@MainActor
final class ResizeHighlightState: ObservableObject {
    @Published var activeResizeEdges: ActiveResizeEdges = .none
}

/// Isolated hover observable for the top-right utility pill so corner pointer movement
/// NEVER invalidates the lyrics list, artwork column, or ambient background.
@MainActor
final class TopRightHoverState: ObservableObject {
    @Published var isNearTopRightCorner: Bool = false
}

@MainActor
final class ControlPulseState: ObservableObject {
    @Published var pulsedControl: PlaybackControlKind? = nil
    private var resetTask: Task<Void, Never>?

    func trigger(_ kind: PlaybackControlKind) {
        pulsedControl = kind
        resetTask?.cancel()
        resetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 170_000_000)
            guard !Task.isCancelled else { return }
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
    private var isPanelVisible: Bool = true
    private var cancellables = Set<AnyCancellable>()

    func setPanelVisible(_ visible: Bool, musicMonitor: MusicMonitor?) {
        guard isPanelVisible != visible else { return }
        isPanelVisible = visible
        if visible, let musicMonitor {
            position = musicMonitor.interpolatedPosition
            duration = musicMonitor.currentTrack.duration
        } else {
            if isHoveringBar { isHoveringBar = false }
            if scrubRatio != nil { scrubRatio = nil }
        }
    }

    func commitSeek(to target: TimeInterval) {
        let clamped = max(0, duration > 0 ? min(target, duration) : target)
        scrubRatio = nil
        position = clamped
    }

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
                    if self.isHoveringBar { self.isHoveringBar = false }
                    if self.scrubRatio != nil { self.scrubRatio = nil }
                }
            }
            .store(in: &cancellables)

        musicMonitor.positionPublisher
            .throttle(for: .milliseconds(250), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] pos in
                guard let self, self.isPanelVisible else { return }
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
    private let docFrameObserver = PanelObserver()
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
    private var canAnimate: Bool = true
    var isUserScrolling: Bool = false

    private struct PendingRequest {
        let rect: CGRect
        let trackKey: String
        let anchorY: CGFloat
        let safeTopRatio: CGFloat
        let animated: Bool
    }
    private var pendingRequest: PendingRequest?

    func isAttached(to sv: NSScrollView) -> Bool {
        scrollView === sv && observedDocView === sv.documentView && pendingRequest == nil
    }

    func setCanAnimate(_ allowed: Bool) {
        guard canAnimate != allowed else { return }
        canAnimate = allowed
        if !allowed {
            stopAnimation()
            deferredSyncWorkItem?.cancel()
            deferredSyncWorkItem = nil
        } else if !isUserScrolling && activeRowRect.height > 1 {
            reapplyScrollToActiveRow(animated: false)
        }
    }

    func handleScreenChanged() {
        guard isAnimating, let scrollView else { return }
        stopAnimation()
        startDisplayLinkIfNeeded(for: scrollView)
    }

    func resetForTrackChange() {
        stopAnimation()
        deferredSyncWorkItem?.cancel()
        deferredSyncWorkItem = nil
        pendingRequest = nil
        activeRowRect = .zero
        lastDocHeight = 0
        expectedContentHeight = 0
        lastTrackKey = ""
    }

    func attach(scrollView: NSScrollView) {
        if self.scrollView !== scrollView {
            // Crucial: invalidate any CADisplayLink tied to a torn-down NSScrollView
            // so `isAnimating` never gets stuck at `true` after switching tracks.
            stopAnimation()
            self.scrollView = scrollView
            lastDocHeight = 0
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
        } else if !isUserScrolling && activeRowRect.height > 1 {
            reapplyScrollToActiveRow(animated: false)
        }
    }

    private func observeDocumentViewIfNeeded(_ docView: NSView) {
        guard observedDocView !== docView else { return }
        docFrameObserver.token = nil
        observedDocView = docView
        lastDocHeight = docView.bounds.height
        docView.postsFrameChangedNotifications = true
        docFrameObserver.token = NotificationCenter.default.addObserver(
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

        let shouldAnimate = canAnimate && (forceAnimated ?? (!isTrackSwitch && !isFirstLayout && !heightChanged && !docHeightChanged))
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
        // Guard against stale displayLink, hidden/ordered-out panel, or detached window
        // so hidden/cover-only modes NEVER spin a 120Hz CADisplayLink.
        if !canAnimate || scrollView.window == nil || !(scrollView.window?.isVisible ?? false) {
            stopAnimation()
            let clipView = scrollView.contentView
            clipView.scroll(to: NSPoint(x: 0, y: targetY))
            scrollView.reflectScrolledClipView(clipView)
            return
        }
        if isAnimating {
            // Recover if displayLink was somehow cleared or stalled > 0.25s
            if displayLink == nil && fallbackTimer == nil {
                isAnimating = false
            } else if CACurrentMediaTime() - lastFrameTimestamp > 0.25 {
                stopAnimation()
            } else {
                return
            }
        }
        isAnimating = true
        lastFrameTimestamp = CACurrentMediaTime()

        if #available(macOS 14.0, *) {
            let link = scrollView.displayLink(target: self, selector: #selector(handleDisplayLinkTick))
            let screenMax = Float(scrollView.window?.screen?.maximumFramesPerSecond ?? 120)
            let targetFPS = ProcessInfo.processInfo.isLowPowerModeEnabled ? min(60, screenMax) : screenMax
            let minFPS = ProcessInfo.processInfo.isLowPowerModeEnabled ? min(30, targetFPS) : min(80, targetFPS)
            link.preferredFrameRateRange = CAFrameRateRange(
                minimum: minFPS,
                maximum: targetFPS,
                preferred: targetFPS
            )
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

/// Explicitly requests native ProMotion (up to 120Hz) frame rate on macOS 14+ adaptive displays
/// ONLY during active animations (play/pause cover spring, cover-only morph, lyrics scroll,
/// syllable karaoke sweep, or interlude dots) and immediately releases back to 0 wakeups when idle.
@MainActor
final class ProMotionRefreshBooster: NSObject {
    private weak var window: NSWindow?
    private var displayLink: AnyObject?
    private var burstEndTask: Task<Void, Never>?
    private var isPanelVisible = true
    private var isContinuousActive = false
    private var isBurstActive = false
    private let powerStateObserver = PanelObserver()

    func attach(window: NSWindow) {
        self.window = window
        powerStateObserver.token = NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.syncDisplayLink()
            }
        }
        syncDisplayLink()
    }

    func handleScreenChanged() {
        if #available(macOS 14.0, *), let link = displayLink as? CADisplayLink {
            link.invalidate()
        }
        displayLink = nil
        syncDisplayLink()
    }

    func setPanelVisible(_ visible: Bool) {
        guard isPanelVisible != visible else { return }
        isPanelVisible = visible
        if !visible {
            burstEndTask?.cancel()
            burstEndTask = nil
            isBurstActive = false
        }
        syncDisplayLink()
    }

    func setContinuousHighRefresh(_ active: Bool) {
        guard isContinuousActive != active else { return }
        isContinuousActive = active
        syncDisplayLink()
    }

    func boost(duration: TimeInterval = 0.65) {
        guard isPanelVisible else { return }
        isBurstActive = true
        burstEndTask?.cancel()
        burstEndTask = Task { @MainActor [weak self] in
            let ns = UInt64(max(0.1, duration) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: ns)
            guard !Task.isCancelled, let self else { return }
            self.isBurstActive = false
            self.burstEndTask = nil
            self.syncDisplayLink()
        }
        syncDisplayLink()
    }

    private func syncDisplayLink() {
        let needLink = isPanelVisible && !ProcessInfo.processInfo.isLowPowerModeEnabled && (isContinuousActive || isBurstActive)
        if needLink {
            guard displayLink == nil, let window else { return }
            if #available(macOS 14.0, *) {
                let maxFPS = Float(window.screen?.maximumFramesPerSecond ?? 120)
                guard maxFPS > 60 else { return }
                let link = window.displayLink(target: self, selector: #selector(handleTick))
                link.preferredFrameRateRange = CAFrameRateRange(
                    minimum: min(80, maxFPS),
                    maximum: maxFPS,
                    preferred: maxFPS
                )
                link.add(to: .main, forMode: .common)
                displayLink = link
            }
        } else {
            if #available(macOS 14.0, *), let link = displayLink as? CADisplayLink {
                link.invalidate()
            }
            displayLink = nil
        }
    }

    @objc private func handleTick() {
        // Holding an active CADisplayLink with an 80–120Hz CAFrameRateRange tells WindowServer
        // to run SwiftUI & CoreAnimation transitions on this non-activating NSPanel at native ProMotion 120Hz.
    }
}

@MainActor
final class OverlayUIState: ObservableObject {
    @Published var isHovering = false {
        didSet {
            if !isHovering {
                clearHoverStates()
            }
        }
    }
    @Published var panelSize: NSSize = NSSize(width: 420, height: 112)
    @Published var isUserScrolling = false {
        didSet {
            scrollController.isUserScrolling = isUserScrolling
        }
    }
    @Published var scrollToCurrentToken = 0
    @Published var isLyricsHidden = false {
        didSet {
            scrollController.setCanAnimate(isPanelVisible && !isLyricsHidden)
        }
    }
    @Published var isPanelVisible = true {
        didSet {
            scrollController.setCanAnimate(isPanelVisible && !isLyricsHidden)
            if !isPanelVisible {
                clearHoverStates()
            }
        }
    }

    private var scrollResetTask: Task<Void, Never>?
    let scrollController = SmoothScrollController()
    let proMotionBooster = ProMotionRefreshBooster()
    var isHoveringProgressBar: Bool = false
    var isHoveringTopControls: Bool = false
    var isHoveringBottomControls: Bool = false

    func clearHoverStates() {
        isHoveringProgressBar = false
        isHoveringTopControls = false
        isHoveringBottomControls = false
    }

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
    static func isPortraitLayout(size: NSSize) -> Bool {
        size.height > size.width * 1.12 && size.height >= 260
    }

    static func isInTopRightToolbar(location loc: NSPoint, in size: NSSize, isLyricsHidden: Bool = false) -> Bool {
        if isPortraitLayout(size: size) {
            let padH: CGFloat = min(28, max(18, size.width * 0.072))
            let smallArtY: CGFloat = min(24, max(14, size.height * 0.036))
            let smallArtSize: CGFloat = min(52, max(42, size.width * 0.15))
            let topPad: CGFloat = isLyricsHidden ? 10 : smallArtY + (smallArtSize - 27) * 0.5
            let minX = size.width - padH - 88
            let maxX = size.width - max(4, padH - 4)
            let maxY = size.height - max(0, topPad - 5)
            let minY = size.height - (topPad + 32)
            return loc.x >= minX && loc.x <= maxX && loc.y >= minY && loc.y <= maxY
        }
        return loc.y > size.height - 38 && loc.x > size.width - 114 && loc.x < size.width - 6
    }

    static func isInTopRightHoverZone(location loc: NSPoint, in size: NSSize) -> Bool {
        loc.x >= size.width - 148 && loc.x <= size.width + 4
            && loc.y >= size.height - 76 && loc.y <= size.height + 4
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
    var isLyricsHiddenProvider: (() -> Bool)?

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func cancelActiveDrag() {
        dragMode = .none
        onResizeEdgesChanged?(.none)
    }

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
        let lyricsHidden = isLyricsHiddenProvider?() ?? false
        onResizeEdgesChanged?(ActiveResizeEdges.hitTest(location: locationInWindow, in: frame.size, isLyricsHidden: lyricsHidden))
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
            let lyricsHidden = isLyricsHiddenProvider?() ?? false
            if ToolbarHitTest.isInTopRightToolbar(location: loc, in: size, isLyricsHidden: lyricsHidden) || (shouldPassThroughMouseDown?() == true) {
                dragMode = .none
                super.sendEvent(event)
                return
            }

            let edges = ActiveResizeEdges.hitTest(location: loc, in: size, isLyricsHidden: lyricsHidden)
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
    private weak var musicMonitor: MusicMonitor?
    private let uiState = OverlayUIState()
    private let topRightHover = TopRightHoverState()
    private let resizeState = ResizeHighlightState()
    private let controlPulse = ControlPulseState()
    private let progressModel = PlaybackProgressModel()
    private var autoHideTask: Task<Void, Never>?
    private var frameSaveTask: Task<Void, Never>?
    private let screenParamsObserver = PanelObserver()
    private var isAutoHidden = false

    func setup(coordinator: LyricsCoordinator, settings: AppSettings, onOpenSettings: @escaping () -> Void) {
        if panel != nil { return }
        self.musicMonitor = coordinator.musicMonitor
        progressModel.bind(to: coordinator.musicMonitor)

        let contentView = FloatingLyricsOverlayView(
            coordinator: coordinator,
            musicMonitor: coordinator.musicMonitor,
            settings: settings,
            uiState: uiState,
            topRightHover: topRightHover,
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
        container.onHoverChanged = { [weak uiState, weak topRightHover] hovering in
            guard let uiState else { return }
            if uiState.isHovering != hovering {
                uiState.isHovering = hovering
            }
            if !hovering, let topRightHover, topRightHover.isNearTopRightCorner {
                topRightHover.isNearTopRightCorner = false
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
        p.acceptsMouseMovedEvents = !settings.clickThroughLocked
        p.minSize = Self.minPanelSize
        p.maxSize = Self.maxPanelSize
        p.contentView = container
        uiState.proMotionBooster.attach(window: p)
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
        p.isLyricsHiddenProvider = { [weak uiState] in
            uiState?.isLyricsHidden == true
        }
        container.onMouseMoved = { [weak p, weak uiState, weak topRightHover] loc in
            p?.updateHoverEdges(at: loc)
            if let p, let uiState, let topRightHover {
                let near = ToolbarHitTest.isInTopRightHoverZone(location: loc, in: p.frame.size)
                    || uiState.isHoveringTopControls
                if topRightHover.isNearTopRightCorner != near {
                    topRightHover.isNearTopRightCorner = near
                }
            }
        }

        screenParamsObserver.token = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleScreenParametersChanged()
            }
        }

        self.panel = p
        self.hostingView = hosting
        syncAppearance(
            settings: settings,
            track: coordinator.musicMonitor.currentTrack,
            visibilityJustEnabled: settings.showFloatingWindow
        )
    }

    private func handleScreenParametersChanged() {
        uiState.proMotionBooster.handleScreenChanged()
        uiState.scrollController.handleScreenChanged()
        guard let panel else { return }
        let frame = panel.frame
        let isVisibleOnAnyScreen = NSScreen.screens.contains { screen in
            screen.visibleFrame.intersects(frame.insetBy(dx: 24, dy: 24))
        }
        if !isVisibleOnAnyScreen, let fallback = NSScreen.main ?? NSScreen.screens.first {
            let vf = fallback.visibleFrame
            let clampedW = min(frame.size.width, vf.width)
            let clampedH = min(frame.size.height, vf.height)
            let origin = NSPoint(
                x: vf.midX - clampedW / 2,
                y: vf.midY - clampedH / 2
            )
            let rescued = NSRect(origin: origin, size: NSSize(width: clampedW, height: clampedH))
            panel.setFrame(rescued, display: true)
            scheduleFramePersistence(rescued)
        }
    }

    private func resetInteractiveHoverState() {
        panel?.cancelActiveDrag()
        if uiState.isHovering {
            uiState.isHovering = false
        } else {
            uiState.clearHoverStates()
        }
        if topRightHover.isNearTopRightCorner {
            topRightHover.isNearTopRightCorner = false
        }
        if resizeState.activeResizeEdges != .none {
            resizeState.activeResizeEdges = .none
        }
        if progressModel.isHoveringBar {
            progressModel.isHoveringBar = false
        }
        if progressModel.scrubRatio != nil {
            progressModel.scrubRatio = nil
        }
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard let panel, panel.isVisible else { return }
        applyPanelVisibility(panel.occlusionState.contains(.visible))
    }

    private func applyPanelVisibility(_ visible: Bool) {
        if uiState.isPanelVisible != visible {
            uiState.isPanelVisible = visible
        }
        progressModel.setPanelVisible(visible, musicMonitor: musicMonitor)
        uiState.proMotionBooster.setPanelVisible(visible)
        if !visible {
            resetInteractiveHoverState()
        }
    }

    private func scheduleFramePersistence(_ fallbackFrame: NSRect) {
        frameSaveTask?.cancel()
        frameSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled else { return }
            let frame = self?.panel?.frame ?? fallbackFrame
            let defaults = UserDefaults.standard
            defaults.set(frame.origin.x, forKey: "floatingPanelX")
            defaults.set(frame.origin.y, forKey: "floatingPanelY")
            defaults.set(frame.size.width, forKey: "floatingPanelW")
            defaults.set(frame.size.height, forKey: "floatingPanelH")
        }
    }

    func windowDidMove(_ notification: Notification) {
        guard let frame = panel?.frame else { return }
        scheduleFramePersistence(frame)
    }

    func windowDidChangeScreen(_ notification: Notification) {
        uiState.proMotionBooster.handleScreenChanged()
        uiState.scrollController.handleScreenChanged()
    }

    func windowDidResize(_ notification: Notification) {
        guard let frame = panel?.frame else { return }
        if hostingView?.frame.size != frame.size {
            hostingView?.frame = NSRect(origin: .zero, size: frame.size)
        }
        if uiState.panelSize != frame.size {
            uiState.panelSize = frame.size
        }
        scheduleFramePersistence(frame)
    }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        NSSize(
            width: min(Self.maxPanelSize.width, max(Self.minPanelSize.width, frameSize.width)),
            height: min(Self.maxPanelSize.height, max(Self.minPanelSize.height, frameSize.height))
        )
    }

    func syncAppearance(settings: AppSettings, track: TrackInfo? = nil, visibilityJustEnabled: Bool = false) {
        guard let panel else { return }
        if panel.ignoresMouseEvents != settings.clickThroughLocked {
            panel.ignoresMouseEvents = settings.clickThroughLocked
        }
        let shouldAcceptMouseMoved = !settings.clickThroughLocked
        if panel.acceptsMouseMovedEvents != shouldAcceptMouseMoved {
            panel.acceptsMouseMovedEvents = shouldAcceptMouseMoved
        }
        if settings.clickThroughLocked {
            resetInteractiveHoverState()
        }
        panel.isMovableByWindowBackground = false

        if !settings.showFloatingWindow {
            autoHideTask?.cancel()
            autoHideTask = nil
            isAutoHidden = false
            applyPanelVisibility(false)
            panel.orderOut(nil)
            return
        }

        if let track {
            updateAutoHideState(track: track, settings: settings, revealIfHidden: visibilityJustEnabled)
        } else if !isAutoHidden {
            showPanelAnimated(panel)
        }
    }

    func updateAutoHideState(track: TrackInfo, settings: AppSettings, revealIfHidden: Bool = false) {
        guard let panel else { return }
        guard settings.showFloatingWindow else {
            autoHideTask?.cancel()
            autoHideTask = nil
            isAutoHidden = false
            applyPanelVisibility(false)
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
            if revealIfHidden {
                autoHideTask?.cancel()
                autoHideTask = nil
                isAutoHidden = false
                showPanelAnimated(panel)
            } else if isAutoHidden || autoHideTask != nil {
                return
            }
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
                        if let self, self.isAutoHidden {
                            self.applyPanelVisibility(false)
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
            applyPanelVisibility(true)
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.25
                panel.animator().alphaValue = 1.0
            }
        } else {
            applyPanelVisibility(panel.occlusionState.contains(.visible))
            if panel.alphaValue < 0.99 {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.2
                    panel.animator().alphaValue = 1.0
                }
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
    let coordinator: LyricsCoordinator
    @ObservedObject var musicMonitor: MusicMonitor
    @ObservedObject var settings: AppSettings
    @ObservedObject var uiState: OverlayUIState
    let topRightHover: TopRightHoverState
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
        let isPortrait = ToolbarHitTest.isPortraitLayout(size: uiState.panelSize)
        let outerPadH: CGFloat = isPortrait ? min(26, max(16, w * 0.062)) : min(38, max(16, w * 0.044))
        let outerPadV: CGFloat = isPortrait ? min(24, max(14, h * 0.036)) : min(28, max(13, h * 0.062))
        let colSpacing: CGFloat = min(40, max(16, w * 0.046))
        let track = musicMonitor.currentTrack

        Group {
            if isPortrait {
                PortraitPlayerContainerView(
                    musicMonitor: musicMonitor,
                    settings: settings,
                    uiState: uiState,
                    topRightHover: topRightHover,
                    controlPulse: controlPulse,
                    progressModel: progressModel,
                    panelSize: uiState.panelSize,
                    reduceMotion: reduceMotion,
                    lyricsContent: {
                        LyricsColumnView(
                            coordinator: coordinator,
                            musicMonitor: musicMonitor,
                            settings: settings,
                            uiState: uiState,
                            reduceMotion: reduceMotion,
                            reduceTransparency: reduceTransparency,
                            increasedContrast: colorSchemeContrast == .increased
                        )
                    }
                )
            } else {
                let isCoverOnly = uiState.isLyricsHidden
                let landscapeMorph: Animation? = reduceMotion ? nil : .spring(response: 0.46, dampingFraction: 0.84)
                let innerW = max(120, w - outerPadH * 2)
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
                    LyricsColumnView(
                        coordinator: coordinator,
                        musicMonitor: musicMonitor,
                        settings: settings,
                        uiState: uiState,
                        reduceMotion: reduceMotion,
                        reduceTransparency: reduceTransparency,
                        increasedContrast: colorSchemeContrast == .increased
                    )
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
                TopRightUtilityPillView(
                    settings: settings,
                    uiState: uiState,
                    topRightHover: topRightHover,
                    isPortrait: isPortrait,
                    isLyricsHidden: uiState.isLyricsHidden,
                    panelSize: uiState.panelSize,
                    reduceMotion: reduceMotion,
                    reduceTransparency: reduceTransparency,
                    increasedContrast: colorSchemeContrast == .increased,
                    onOpenSettings: onOpenSettings
                )
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if !settings.clickThroughLocked {
                let portraitPadH: CGFloat = min(28, max(18, w * 0.072))
                let portraitDockBottom: CGFloat = min(22, max(14, h * 0.036))
                let portraitHasProgress = settings.showPlaybackControls && !track.isEmpty && track.duration > 1 && h >= 310
                let portraitDockH: CGFloat = settings.showPlaybackControls ? (portraitHasProgress ? 92 : 44) : 0
                let bottomInset: CGFloat = isPortrait ? (portraitDockBottom + portraitDockH + 14) : 6.5
                let trailingInset: CGFloat = isPortrait ? portraitPadH : 6.5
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
        .overlay {
            if !settings.clickThroughLocked {
                ResizeEdgeHighlightOverlay(
                    resizeState: resizeState,
                    panelSize: uiState.panelSize,
                    reduceMotion: reduceMotion
                )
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
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(colorSchemeContrast == .increased || reduceTransparency ? 0.34 : 0.24),
                            Color.white.opacity(colorSchemeContrast == .increased || reduceTransparency ? 0.22 : 0.09)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: colorSchemeContrast == .increased ? 1.25 : 0.75
                )
        )
        .contextMenu {
            PanelContextMenuView(
                coordinator: coordinator,
                settings: settings,
                onOpenSettings: onOpenSettings
            )
        }
        .ignoresSafeArea()
    }
}

private struct PanelContextMenuView: View {
    @ObservedObject var coordinator: LyricsCoordinator
    let settings: AppSettings
    let onOpenSettings: () -> Void

    var body: some View {
        Button("隐藏悬浮窗 (⌘⇧L)") {
            settings.showFloatingWindow = false
        }
        Button("锁定穿透 (⌘⇧K)") {
            settings.clickThroughLocked = true
        }
        Button("打开设置 / 搜词…", action: onOpenSettings)
        Divider()
        Button("时间轴延后 -0.2s (⌃⌥[)") {
            coordinator.adjustOffset(by: -0.2)
        }
        .disabled(coordinator.lines.isEmpty)
        Button("时间轴提前 +0.2s (⌃⌥])") {
            coordinator.adjustOffset(by: 0.2)
        }
        .disabled(coordinator.lines.isEmpty)
        Button("重置时间轴偏移 (⌃⌥0)") {
            coordinator.resetOffset()
        }
        .disabled(coordinator.lines.isEmpty || coordinator.timeOffset == 0)
        Button("导出双语 LRC 歌词…") {
            coordinator.exportCurrentBilingualLRC()
        }
        .disabled(coordinator.lines.isEmpty)
        Divider()
        Button("退出软件") {
            NSApplication.shared.terminate(nil)
        }
    }
}

/// Isolated top-right hover utility pill: observes only `topRightHover` and unmounts its
/// `.glassEffect` capsule when not hovered to avoid idle WindowServer backdrop sampling layers.
private struct TopRightUtilityPillView: View {
    let settings: AppSettings
    let uiState: OverlayUIState
    @ObservedObject var topRightHover: TopRightHoverState
    let isPortrait: Bool
    let isLyricsHidden: Bool
    let panelSize: NSSize
    let reduceMotion: Bool
    let reduceTransparency: Bool
    let increasedContrast: Bool
    let onOpenSettings: () -> Void

    var body: some View {
        let w = panelSize.width
        let h = panelSize.height
        let portraitPadH: CGFloat = min(28, max(18, w * 0.072))
        let portraitSmallArtY: CGFloat = min(24, max(14, h * 0.036))
        let portraitSmallArtSize: CGFloat = min(52, max(42, w * 0.15))
        let topPillTopPad: CGFloat = isPortrait
            ? (isLyricsHidden ? 10 : portraitSmallArtY + (portraitSmallArtSize - 27) * 0.5)
            : 6.5
        let topPillTrailingPad: CGFloat = isPortrait ? portraitPadH : 6.5

        ZStack {
            if topRightHover.isNearTopRightCorner {
                // Hover-only frosted utility pill (concentric with 20pt panel corner radius: 13.5 + 6.5 = 20)
                HStack(spacing: 4) {
                    Button {
                        settings.clickThroughLocked = true
                    } label: {
                        Image(systemName: "lock.open")
                            .font(.system(size: 10.5, weight: .semibold))
                            .frame(width: 22, height: 22)
                            .contentShape(Circle())
                    }
                    .buttonStyle(HUDIconButtonStyle())
                    .help("锁定穿透（⌘⇧K 或菜单栏解锁）")
                    .accessibilityLabel("锁定鼠标穿透")

                    Button(action: onOpenSettings) {
                        Image(systemName: "gearshape")
                            .font(.system(size: 10.5, weight: .semibold))
                            .frame(width: 22, height: 22)
                            .contentShape(Circle())
                    }
                    .buttonStyle(HUDIconButtonStyle())
                    .help("打开设置")
                    .accessibilityLabel("打开设置")

                    Button {
                        settings.showFloatingWindow = false
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10.5, weight: .bold))
                            .frame(width: 22, height: 22)
                            .contentShape(Circle())
                    }
                    .buttonStyle(HUDIconButtonStyle())
                    .help("隐藏悬浮窗（⌘⇧L 或菜单栏重新打开）")
                    .accessibilityLabel("隐藏悬浮窗")
                }
                .foregroundColor(.white.opacity(0.95))
                .shadow(color: .black.opacity(0.22), radius: 1.5, y: 0.5)
                .padding(2.5)
                .modifier(
                    LiquidGlassCapsuleModifier(
                        reduceTransparency: reduceTransparency,
                        increasedContrast: increasedContrast
                    )
                )
                .onHover { hovering in
                    uiState.isHoveringTopControls = hovering
                    if hovering && !topRightHover.isNearTopRightCorner {
                        topRightHover.isNearTopRightCorner = true
                    }
                }
                .onDisappear {
                    uiState.isHoveringTopControls = false
                }
                .transition(reduceMotion ? .identity : .opacity)
            }
        }
        .padding(.trailing, topPillTrailingPad)
        .padding(.top, topPillTopPad)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: topRightHover.isNearTopRightCorner)
        .animation(reduceMotion ? nil : .spring(response: 0.46, dampingFraction: 0.84), value: isLyricsHidden)
    }
}

/// Isolated lyrics column: owns `@ObservedObject var coordinator` so lyric line advances and
/// streaming AI translation updates NEVER invalidate the artwork column, ambient background, or chrome.
private struct LyricsColumnView: View {
    @ObservedObject var coordinator: LyricsCoordinator
    let musicMonitor: MusicMonitor
    @ObservedObject var settings: AppSettings
    @ObservedObject var uiState: OverlayUIState
    let reduceMotion: Bool
    let reduceTransparency: Bool
    let increasedContrast: Bool

    var body: some View {
        columnContent
            .onChange(of: coordinator.track.trackKey) { _ in
                uiState.scrollController.resetForTrackChange()
                uiState.returnToCurrentLine()
                if !reduceMotion && uiState.isPanelVisible {
                    uiState.proMotionBooster.boost(duration: 0.65)
                }
                syncProMotionContinuousMode()
            }
            .onChange(of: coordinator.track.isPlaying) { _ in
                if !reduceMotion && uiState.isPanelVisible {
                    uiState.proMotionBooster.boost(duration: 0.65)
                }
                syncProMotionContinuousMode()
            }
            .onChange(of: uiState.isLyricsHidden) { _ in
                if !reduceMotion && uiState.isPanelVisible {
                    uiState.proMotionBooster.boost(duration: 0.65)
                }
                syncProMotionContinuousMode()
            }
            .onChange(of: uiState.isPanelVisible) { _ in
                syncProMotionContinuousMode()
            }
            .onChange(of: reduceMotion) { _ in
                syncProMotionContinuousMode()
            }
            .onChange(of: coordinator.activeLineIndex) { _ in
                if !reduceMotion && coordinator.track.isPlaying && uiState.isPanelVisible && !uiState.isLyricsHidden {
                    uiState.proMotionBooster.boost(duration: 0.45)
                }
                syncProMotionContinuousMode()
            }
            .onChange(of: coordinator.activeInterlude) { _ in
                if !reduceMotion && coordinator.track.isPlaying && uiState.isPanelVisible && !uiState.isLyricsHidden {
                    uiState.proMotionBooster.boost(duration: 0.45)
                }
                syncProMotionContinuousMode()
            }
            .onChange(of: coordinator.status) { _ in
                syncProMotionContinuousMode()
            }
            .onChange(of: coordinator.lines.count) { _ in
                syncProMotionContinuousMode()
            }
            .onAppear {
                syncProMotionContinuousMode()
            }
    }

    private var isDisplayingLyricsStream: Bool {
        switch coordinator.status {
        case .permissionDenied, .waitingForMusic, .fetchingLyrics, .notFound:
            return false
        case .error, .idle, .translating, .ready:
            return !coordinator.lines.isEmpty
        }
    }

    private func syncProMotionContinuousMode() {
        guard !reduceMotion,
              uiState.isPanelVisible,
              coordinator.track.isPlaying,
              !uiState.isLyricsHidden,
              isDisplayingLyricsStream else {
            uiState.proMotionBooster.setContinuousHighRefresh(false)
            return
        }
        let hasInterlude = coordinator.activeInterlude != nil
        let hasActiveKaraoke: Bool = {
            guard !hasInterlude,
                  !coordinator.lines.isEmpty else { return false }
            let idx = min(max(0, coordinator.activeLineIndex), coordinator.lines.count - 1)
            return !(coordinator.lines[idx].words?.isEmpty ?? true)
        }()
        uiState.proMotionBooster.setContinuousHighRefresh(hasInterlude || hasActiveKaraoke)
    }

    @ViewBuilder
    private var columnContent: some View {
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
        let isLyricsVisible = uiState.isPanelVisible && !uiState.isLyricsHidden
        let activeIdx = min(max(0, coordinator.activeLineIndex), max(0, coordinator.lines.count - 1))
        let activeInterlude = coordinator.activeInterlude
        let anchorY: CGFloat = isTiny ? 0.14 : (h < 185 ? 0.26 : (h < 250 ? 0.32 : 0.34))
        let topFadeEnd: CGFloat = isTiny ? 0.0 : (h < 250 ? 0.06 : (h < 340 ? 0.10 : 0.14))
        let bottomFadeStart: CGFloat = isTiny ? 0.86 : (h < 250 ? 0.88 : 0.84)
        let topPad: CGFloat = isTiny ? 4 : (h < 250 ? max(18, h * 0.20) : max(26, h * 0.32))
        let bottomPad: CGFloat = max(56, h * 0.64)
        let rowSpacing: CGFloat = h >= 250 ? 24 : (h >= 175 ? 17 : 11)
        let baseFont = CGFloat(settings.fontSize)

        // Asymmetric viewport window (+2 offscreen row buffer) so CoreImage blur / scale / animation
        // modifiers ONLY mount on visible/incoming rows and NEVER allocate offscreen CA::Render::Image layers.
        let estRowH = max(30, baseFont * (settings.showTranslation ? 2.1 : 1.25) + rowSpacing)
        let maxAboveDist = max(2, Int(ceil((h * anchorY) / estRowH)) + 2)
        let maxBelowDist = max(3, Int(ceil((h * (1.0 - anchorY)) / estRowH)) + 2)

        let isHighContrast = increasedContrast
        let disableFadeMask = reduceTransparency

        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: rowSpacing) {
                Color.clear.frame(height: topPad)

                ForEach(LyricsDisplayCollection(lines: coordinator.lines, activeInterlude: activeInterlude)) { row in
                    switch row {
                    case .interlude(let interlude):
                        InterludeDotsRowView(
                            interlude: interlude,
                            baseFont: baseFont,
                            isPlaying: coordinator.track.isPlaying,
                            isLyricsVisible: isLyricsVisible,
                            timeOffset: coordinator.timeOffset,
                            reduceMotion: reduceMotion,
                            musicMonitor: musicMonitor
                        )
                        .background {
                            GeometryReader { geo in
                                Color.clear.preference(
                                    key: ActiveRowFrameKey.self,
                                    value: geo.frame(in: .named("lyricsContent"))
                                )
                            }
                        }
                        .transition(
                            reduceMotion
                                ? .identity
                                : .asymmetric(
                                    insertion: .opacity.combined(with: .scale(scale: 0.84, anchor: .leading)),
                                    removal: .opacity.combined(with: .scale(scale: 0.62, anchor: .leading))
                                )
                        )

                    case .lyric(let index, let line):
                        let isCurrent = (activeInterlude == nil) && (index == activeIdx)
                        let isBeforeFocus: Bool = {
                            if let interlude = activeInterlude {
                                return index <= interlude.afterLineIndex
                            }
                            return index < activeIdx
                        }()
                        let dist: Int = {
                            if let interlude = activeInterlude {
                                if index <= interlude.afterLineIndex {
                                    return (interlude.afterLineIndex - index) + 1
                                }
                                return index - interlude.afterLineIndex
                            }
                            return abs(index - activeIdx)
                        }()
                        let nearViewport = isCurrent || (isBeforeFocus ? (dist <= maxAboveDist) : (dist <= maxBelowDist))

                        let baseRowOpacity: Double = {
                            if isCurrent { return 1.0 }
                            if isBrowsing { return 0.82 }
                            if isBeforeFocus {
                                return dist == 1 ? 0.26 : max(0.10, 0.20 - Double(dist - 1) * 0.06)
                            } else {
                                return dist == 1 ? 0.64 : max(0.24, 0.50 - Double(dist - 2) * 0.12)
                            }
                        }()
                        let rowOpacity = isHighContrast && !isCurrent ? min(0.92, baseRowOpacity + 0.18) : baseRowOpacity

                        let rawBlur: CGFloat = {
                            if isCurrent || isBrowsing || !nearViewport || reduceMotion { return 0 }
                            if isBeforeFocus {
                                return dist == 1 ? 3.2 : min(5.0, 3.2 + CGFloat(dist - 1) * 1.1)
                            } else {
                                if dist == 1 { return 0.85 }
                                return min(4.0, 1.9 + CGFloat(dist - 2) * 1.05)
                            }
                        }()
                        let contrastBlur = isHighContrast ? rawBlur * 0.6 : rawBlur
                        let effectiveBlur = (uiState.isHovering && !isBrowsing) ? contrastBlur * 0.20 : contrastBlur
                        let rowScale: CGFloat = (isCurrent || isBrowsing || reduceMotion) ? 1.0 : (dist == 1 && !isBeforeFocus ? 0.97 : 0.95)

                        EquatableView(content: LyricRowView(
                            line: line,
                            isCurrent: isCurrent,
                            nearViewport: nearViewport,
                            isLyricsVisible: isLyricsVisible,
                            opacity: rowOpacity,
                            blurRadius: effectiveBlur,
                            scale: rowScale,
                            baseFont: baseFont,
                            readingMode: settings.readingMode,
                            showTranslation: settings.showTranslation,
                            isJapaneseTrack: coordinator.isJapaneseTrack,
                            reduceMotion: reduceMotion,
                            isSynced: coordinator.isSynced,
                            isPlaying: coordinator.track.isPlaying,
                            timeOffset: coordinator.timeOffset,
                            musicMonitor: musicMonitor,
                            onTap: {
                                uiState.returnToCurrentLine()
                                if coordinator.isSynced {
                                    coordinator.seekToLine(line)
                                }
                            }
                        ))
                        .background {
                            if isCurrent {
                                GeometryReader { geo in
                                    Color.clear.preference(
                                        key: ActiveRowFrameKey.self,
                                        value: geo.frame(in: .named("lyricsContent"))
                                    )
                                }
                            }
                        }
                    }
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
                    forceAnimated: (reduceMotion || !isLyricsVisible) ? false : nil
                )
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.28), value: activeInterlude?.afterLineIndex)
            .onChange(of: coordinator.activeLineIndex) { _ in
                guard !uiState.isUserScrolling else { return }
                DispatchQueue.main.async {
                    guard !uiState.isUserScrolling else { return }
                    let canAnimate = !reduceMotion && uiState.isPanelVisible && !uiState.isLyricsHidden
                    uiState.scrollController.scrollToCurrentRow(
                        trackKey: coordinator.track.trackKey,
                        anchorY: anchorY,
                        safeTopRatio: disableFadeMask ? 0.0 : topFadeEnd,
                        animated: canAnimate
                    )
                }
            }
            .onChange(of: coordinator.activeInterlude?.afterLineIndex) { _ in
                guard !uiState.isUserScrolling else { return }
                DispatchQueue.main.async {
                    guard !uiState.isUserScrolling else { return }
                    let canAnimate = !reduceMotion && uiState.isPanelVisible && !uiState.isLyricsHidden
                    uiState.scrollController.scrollToCurrentRow(
                        trackKey: coordinator.track.trackKey,
                        anchorY: anchorY,
                        safeTopRatio: disableFadeMask ? 0.0 : topFadeEnd,
                        animated: canAnimate
                    )
                }
            }
            .onChange(of: uiState.scrollToCurrentToken) { _ in
                let canAnimate = !reduceMotion && uiState.isPanelVisible && !uiState.isLyricsHidden
                uiState.scrollController.scrollToCurrentRow(
                    trackKey: coordinator.track.trackKey,
                    anchorY: anchorY,
                    safeTopRatio: disableFadeMask ? 0.0 : topFadeEnd,
                    animated: canAnimate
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
        .modifier(
            OptionalScrollFadeMaskModifier(
                disabled: disableFadeMask,
                isTiny: isTiny,
                topFadeEnd: topFadeEnd,
                bottomFadeStart: bottomFadeStart
            )
        )
    }
}

private struct OptionalScrollFadeMaskModifier: ViewModifier {
    let disabled: Bool
    let isTiny: Bool
    let topFadeEnd: CGFloat
    let bottomFadeStart: CGFloat

    func body(content: Content) -> some View {
        if disabled {
            content
        } else {
            content.mask(
                LinearGradient(
                    stops: isTiny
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
                        ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
        }
    }
}

private enum LyricsDisplayRowID: Hashable {
    case lyric(Int)
    case interlude(Int)
}

private enum LyricsDisplayRow: Identifiable {
    case lyric(index: Int, line: LyricLine)
    case interlude(LyricInterlude)

    var id: LyricsDisplayRowID {
        switch self {
        case .lyric(_, let line): return .lyric(line.id)
        case .interlude(let interlude): return .interlude(interlude.afterLineIndex)
        }
    }
}

/// Zero-allocation collection that inserts the single active interlude at its exact slot,
/// avoiding N per-row conditional `InterludeDotsRowView` subtrees in SwiftUI's attribute graph.
private struct LyricsDisplayCollection: RandomAccessCollection {
    let lines: [LyricLine]
    let activeInterlude: LyricInterlude?
    private let interludeInsertIndex: Int?

    init(lines: [LyricLine], activeInterlude: LyricInterlude?) {
        self.lines = lines
        self.activeInterlude = activeInterlude
        if let interlude = activeInterlude,
           interlude.afterLineIndex >= -1,
           interlude.afterLineIndex < lines.count {
            self.interludeInsertIndex = interlude.afterLineIndex + 1
        } else {
            self.interludeInsertIndex = nil
        }
    }

    var startIndex: Int { 0 }
    var endIndex: Int { lines.count + (interludeInsertIndex != nil ? 1 : 0) }

    subscript(position: Int) -> LyricsDisplayRow {
        if let insertIdx = interludeInsertIndex, let interlude = activeInterlude {
            if position == insertIdx {
                return .interlude(interlude)
            }
            let lineIdx = position > insertIdx ? position - 1 : position
            return .lyric(index: lineIdx, line: lines[lineIdx])
        }
        return .lyric(index: position, line: lines[position])
    }
}

private struct ActiveRowFrameKey: PreferenceKey {
    static let defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next.height > 0 {
            value = next
        }
    }
}

private struct LyricsContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 {
            value = next
        }
    }
}

/// Persistently attaches the underlying `NSScrollView` to `SmoothScrollController` via
/// both `viewDidMoveToWindow`/`viewDidMoveToSuperview` and `updateNSView` so newly created
/// ScrollViews after track changes always attach immediately even without a high-FPS karaoke row.
private final class ScrollViewFinderNSView: NSView {
    weak var controller: SmoothScrollController?

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        attachIfPossible()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        attachIfPossible()
    }

    func attachIfPossible() {
        guard let controller else { return }
        if let sv = enclosingScrollView, !controller.isAttached(to: sv) {
            Task { @MainActor [weak self, weak controller] in
                guard let self, let controller else { return }
                if let liveSV = self.enclosingScrollView, !controller.isAttached(to: liveSV) {
                    controller.attach(scrollView: liveSV)
                }
            }
        }
    }
}

private struct ScrollViewFinder: NSViewRepresentable {
    let controller: SmoothScrollController

    func makeNSView(context: Context) -> ScrollViewFinderNSView {
        let v = ScrollViewFinderNSView(frame: .zero)
        v.isHidden = true
        v.controller = controller
        return v
    }

    func updateNSView(_ nsView: ScrollViewFinderNSView, context: Context) {
        nsView.controller = controller
        if let sv = nsView.enclosingScrollView, controller.isAttached(to: sv) {
            return
        }
        nsView.attachIfPossible()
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
        // Adaptive scrim: keep misty Apple Music translucency on bright/gray covers while keeping text legible
        let brightBoost = min(0.20, max(0.0, (musicMonitor.ambientLuminance - 0.45) * 0.46))
        let contrastBoost = increasedContrast ? 0.14 : 0.0
        let scrimOpacity = min(0.68, max(0.14, backgroundOpacity * 0.40) + brightBoost + contrastBoost)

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
                        .interpolation(.medium)
                        .scaledToFill()
                        .frame(width: panelSize.width, height: panelSize.height)
                        .clipped()
                        .scaleEffect(1.22)
                        .opacity(0.92)
                        .id(ObjectIdentifier(art))
                        .transition(.opacity)
                }

                // Soft Apple Music-style luminous frosted glass sheen + gentle depth gradient
                LinearGradient(
                    colors: [
                        Color.white.opacity(0.12),
                        Color.white.opacity(0.03),
                        Color.black.opacity(0.10)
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
    let topRightHover: TopRightHoverState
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
        let metaSmallFullW: CGFloat = max(48, contentW - smallArtSize - 12)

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
            ArtworkCoverCardView(
                artworkImage: musicMonitor.artworkImage,
                artSize: artSize,
                cornerRadius: artCorner,
                shadowRadius: shadowRadius,
                shadowY: isCoverOnly ? 6 : 4,
                pauseScale: pauseScale,
                isExpanded: isArtworkExpanded,
                reduceMotion: reduceMotion
            )
            .equatable()
            .offset(x: artX, y: artY)
            .animation(morphAnim, value: isCoverOnly)
            .onTapGesture {
                uiState.isLyricsHidden.toggle()
            }
            .help(isCoverOnly ? "点击封面返回歌词显示模式" : "点击封面切换纯封面模式")

            // 3. Single persistent Title & Artist view that glides between header and above progress bar
            PortraitTrackHeaderView(
                topRightHover: topRightHover,
                trackName: hasTrack ? track.name : "等待播放",
                trackArtist: hasTrack ? track.artist : "",
                isCoverOnly: isCoverOnly,
                clickThroughLocked: settings.clickThroughLocked,
                contentW: contentW,
                metaSmallFullW: metaSmallFullW,
                reduceMotion: reduceMotion
            )
            .offset(x: metaX, y: metaY)
            .animation(morphAnim, value: isCoverOnly)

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

private struct PortraitTrackHeaderView: View {
    @ObservedObject var topRightHover: TopRightHoverState
    let trackName: String
    let trackArtist: String
    let isCoverOnly: Bool
    let clickThroughLocked: Bool
    let contentW: CGFloat
    let metaSmallFullW: CGFloat
    let reduceMotion: Bool

    var body: some View {
        let reserveTopPillW: CGFloat = (!isCoverOnly && topRightHover.isNearTopRightCorner && !clickThroughLocked) ? 100 : 0
        let metaW = isCoverOnly ? contentW : max(48, metaSmallFullW - reserveTopPillW)

        VStack(alignment: .leading, spacing: 2) {
            Text(trackName)
                .font(.system(size: isCoverOnly ? 17.5 : 14.5, weight: .bold))
                .foregroundColor(.white.opacity(0.95))
                .lineLimit(1)
                .truncationMode(.tail)

            if !trackArtist.isEmpty {
                Text(trackArtist)
                    .font(.system(size: isCoverOnly ? 14.0 : 12.5, weight: .regular))
                    .foregroundColor(.white.opacity(0.74))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .frame(width: metaW, alignment: .leading)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: topRightHover.isNearTopRightCorner)
    }
}

/// Swap a single glyph at the smallest point, without cross-fading two symbols.
private struct PlaybackSymbol: View {
    let isPlaying: Bool
    let size: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var displayed: Bool?
    @State private var scale: CGFloat = 1

    var body: some View {
        Image(systemName: (displayed ?? isPlaying) ? "pause.fill" : "play.fill")
            .font(.system(size: size, weight: .bold))
            .contentTransition(.identity)
            .transaction { $0.animation = nil }
            .scaleEffect(scale)
            .task(id: isPlaying) {
                guard !reduceMotion, let displayed, displayed != isPlaying else {
                    self.displayed = isPlaying
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) { scale = 1 }
                    return
                }
                withAnimation(.easeIn(duration: 0.075)) { scale = 0.78 }
                try? await Task.sleep(nanoseconds: 75_000_000)
                guard !Task.isCancelled else { return }
                self.displayed = isPlaying
                withAnimation(.spring(response: 0.24, dampingFraction: 0.76)) { scale = 1 }
            }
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
                    musicMonitor.togglePlayPause()
                } label: {
                    PlaybackSymbol(isPlaying: isPlaying, size: 26)
                        .frame(width: 40, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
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

/// Isolated, GPU-composited album artwork card.
/// Keeps the artwork crossfade scoped strictly inside the clipped image layer and keeps shadow
/// radius static inside a rasterized compositing group so play/pause `.scaleEffect` runs as a
/// pure 120Hz WindowServer transform with zero per-frame shadow re-blurring or nested animation conflicts.
private struct ArtworkCoverCardView: View, Equatable {
    let artworkImage: NSImage?
    let artSize: CGFloat
    let cornerRadius: CGFloat
    let shadowRadius: CGFloat
    let shadowY: CGFloat
    let pauseScale: CGFloat
    let isExpanded: Bool
    let reduceMotion: Bool

    nonisolated static func == (lhs: ArtworkCoverCardView, rhs: ArtworkCoverCardView) -> Bool {
        lhs.artworkImage === rhs.artworkImage
            && abs(lhs.artSize - rhs.artSize) < 0.25
            && abs(lhs.cornerRadius - rhs.cornerRadius) < 0.25
            && abs(lhs.shadowRadius - rhs.shadowRadius) < 0.25
            && abs(lhs.shadowY - rhs.shadowY) < 0.25
            && abs(lhs.pauseScale - rhs.pauseScale) < 0.001
            && lhs.isExpanded == rhs.isExpanded
            && lhs.reduceMotion == rhs.reduceMotion
    }

    var body: some View {
        ZStack {
            if let art = artworkImage {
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
                        .font(.system(size: max(16, artSize * 0.30), weight: .medium))
                        .foregroundColor(.white.opacity(0.55))
                )
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.35), value: artworkImage.map(ObjectIdentifier.init))
        .frame(width: artSize, height: artSize)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .shadow(
            color: .black.opacity(0.24),
            radius: shadowRadius,
            y: shadowY
        )
        .compositingGroup()
        .scaleEffect(pauseScale)
        .animation(reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.78), value: isExpanded)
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

    private struct LayoutMetrics {
        let artSize: CGFloat
        let showMeta: Bool
        let showProgress: Bool
        let showControls: Bool
        let metaHeight: CGFloat
        let progressHeight: CGFloat
        let controlsHeight: CGFloat
        let metaGap: CGFloat
        let progressGap: CGFloat
        let controlsGap: CGFloat
    }

    private static func computeMetrics(
        w: CGFloat,
        h: CGFloat,
        outerPadV: CGFloat,
        hasTrack: Bool,
        trackDuration: TimeInterval,
        showPlaybackControls: Bool,
        isCoverOnly: Bool
    ) -> LayoutMetrics {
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

        return LayoutMetrics(
            artSize: artSize,
            showMeta: showMeta,
            showProgress: showProgress,
            showControls: showControls,
            metaHeight: metaHeight,
            progressHeight: progressHeight,
            controlsHeight: controlsHeight,
            metaGap: metaGap,
            progressGap: progressGap,
            controlsGap: controlsGap
        )
    }

    static func computedArtSize(
        w: CGFloat,
        h: CGFloat,
        outerPadV: CGFloat,
        hasTrack: Bool,
        trackDuration: TimeInterval,
        showPlaybackControls: Bool,
        isCoverOnly: Bool
    ) -> CGFloat {
        computeMetrics(
            w: w,
            h: h,
            outerPadV: outerPadV,
            hasTrack: hasTrack,
            trackDuration: trackDuration,
            showPlaybackControls: showPlaybackControls,
            isCoverOnly: isCoverOnly
        ).artSize
    }

    var body: some View {
        let w = uiState.panelSize.width
        let h = uiState.panelSize.height
        let track = musicMonitor.currentTrack
        let hasTrack = !track.isEmpty

        let m = Self.computeMetrics(
            w: w,
            h: h,
            outerPadV: outerPadV,
            hasTrack: hasTrack,
            trackDuration: track.duration,
            showPlaybackControls: settings.showPlaybackControls,
            isCoverOnly: isCoverOnly
        )
        let artSize = m.artSize
        let showMeta = m.showMeta
        let showProgress = m.showProgress
        let showControls = m.showControls
        let metaHeight = m.metaHeight
        let progressHeight = m.progressHeight
        let controlsHeight = m.controlsHeight
        let metaGap = m.metaGap
        let progressGap = m.progressGap
        let controlsGap = m.controlsGap
        let cornerRadius = min(16, max(8, artSize * 0.075))

        let isArtworkExpanded = !hasTrack || track.isPlaying
        let artworkScale: CGFloat = (reduceMotion || isArtworkExpanded) ? 1.0 : 0.86
        let shadowRadius = min(16, max(6, artSize * 0.06))

        VStack(alignment: .leading, spacing: 0) {
            ArtworkCoverCardView(
                artworkImage: musicMonitor.artworkImage,
                artSize: artSize,
                cornerRadius: cornerRadius,
                shadowRadius: shadowRadius,
                shadowY: 4,
                pauseScale: artworkScale,
                isExpanded: isArtworkExpanded,
                reduceMotion: reduceMotion
            )
            .equatable()
            .onTapGesture {
                uiState.isLyricsHidden.toggle()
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
                        musicMonitor.togglePlayPause()
                    } label: {
                        PlaybackSymbol(isPlaying: isPlaying, size: playIconSize)
                            .frame(width: playSlot, height: max(22, controlsHeight))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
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
        let barHeight: CGFloat = isEngaged ? 6.0 : 3.8
        let fillW = max(barHeight, width * CGFloat(activeRatio))

        VStack(spacing: 3) {
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(isEngaged ? 0.28 : 0.20))
                    .frame(width: width, height: barHeight)

                Capsule()
                    .fill(Color.white.opacity(isEngaged ? 0.94 : 0.72))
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
            .onDisappear {
                uiState.isHoveringProgressBar = false
                if progressModel.isHoveringBar {
                    progressModel.isHoveringBar = false
                }
                if progressModel.scrubRatio != nil {
                    progressModel.scrubRatio = nil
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
                        let target = frac * dur
                        progressModel.commitSeek(to: target)
                        onSeek(target)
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
            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
            .foregroundColor(.white.opacity(isEngaged ? 0.88 : 0.56))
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
        let quickTogglesVisible = showQuickToggles && uiState.isHovering && !resizeState.activeResizeEdges.isAny

        ZStack {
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
            } else if quickTogglesVisible {
                let translationOn = settings.showTranslation
                let readingOn = settings.readingMode != .none

                HStack(spacing: 4) {
                    Button {
                        settings.showTranslation.toggle()
                    } label: {
                        translateIcon
                            .foregroundColor(translationOn ? Color.black.opacity(0.84) : Color.white.opacity(0.84))
                            .frame(width: 22, height: 22)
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
                                .font(.system(size: 10.5, weight: .bold, design: .rounded))
                                .foregroundColor(readingOn ? Color.black.opacity(0.84) : Color.white.opacity(0.84))
                                .frame(width: 22, height: 22)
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
                // Equal 2.5pt inset on all edges: single button forms a 27x27 true concentric circle (r=13.5),
                // double buttons form a 53x27 capsule (r=13.5), matching 20pt panel radius with 6.5pt inset (13.5+6.5=20).
                .padding(2.5)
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
                .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: translationOn)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: settings.readingMode)
                .transition(reduceMotion ? .identity : .opacity)
            } else if !showQuickToggles && uiState.isHovering && !resizeState.activeResizeEdges.isAny {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 9))
                    .foregroundColor(.white.opacity(0.45))
                    .padding(10)
                    .allowsHitTesting(false)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: quickTogglesVisible)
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
    let reduceMotion: Bool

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
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: edges)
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

/// Apple Music-style 3-dot intro & instrumental interlude countdown indicator.
/// Strictly active only during visible intros/interludes; zero wakeups during vocals, pause, or hidden panel.
private struct InterludeDotsRowView: View {
    let interlude: LyricInterlude
    let baseFont: CGFloat
    let isPlaying: Bool
    let isLyricsVisible: Bool
    let timeOffset: TimeInterval
    let reduceMotion: Bool
    let musicMonitor: MusicMonitor

    var body: some View {
        let dotSize = max(8.5, min(13.5, baseFont * 0.58))
        let dotSpacing = max(7.0, dotSize * 0.78)
        let verticalPad = max(4.0, baseFont * 0.24)

        Group {
            if reduceMotion {
                HStack(spacing: dotSpacing) {
                    ForEach(0..<3, id: \.self) { _ in
                        Circle()
                            .fill(Color.white.opacity(0.60))
                            .frame(width: dotSize, height: dotSize)
                    }
                }
                .padding(.vertical, verticalPad)
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                TimelineView(.animation(minimumInterval: nil, paused: !isPlaying || !isLyricsVisible)) { context in
                    let currentTime = musicMonitor.livePosition(at: context.date) + timeOffset + 0.10
                    let span = max(0.5, interlude.endTime - interlude.startTime)
                    let elapsed = max(0.0, currentTime - interlude.startTime)
                    let remaining = max(0.0, interlude.endTime - currentTime)
                    let overall = min(1.0, max(0.0, elapsed / span))

                    // Smooth fade/shrink out in the final 0.5s before vocals enter
                    let exitFactor: Double = remaining < 0.50 ? max(0.0, remaining / 0.50) : 1.0
                    let exitScale = CGFloat(0.76 + 0.24 * exitFactor)
                    // Subtle breathing pulse on the group while waiting
                    let breathe = CGFloat(1.0 + 0.028 * sin(elapsed * 2.2))

                    HStack(spacing: dotSpacing) {
                        ForEach(0..<3, id: \.self) { idx in
                            let segStart = Double(idx) / 3.0 * 0.90
                            let segSpan = 0.90 / 3.0
                            let rawDot = min(1.0, max(0.0, (overall - segStart) / segSpan))
                            let easedDot = rawDot * rawDot * (3.0 - 2.0 * rawDot)
                            let dotOpacity = 0.26 + 0.69 * easedDot
                            let dotScale = CGFloat(0.88 + 0.16 * easedDot)

                            Circle()
                                .fill(Color.white.opacity(dotOpacity))
                                .frame(width: dotSize, height: dotSize)
                                .scaleEffect(dotScale * breathe)
                        }
                    }
                    .padding(.vertical, verticalPad)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .scaleEffect(exitScale, anchor: .leading)
                    .opacity(exitFactor)
                }
            }
        }
        .accessibilityHidden(true)
    }
}

@available(macOS 15.0, *)
private struct KaraokeWordAttribute: TextAttribute {
    let start: TimeInterval
    let duration: TimeInterval
}

@available(macOS 15.0, *)
private struct KaraokeTextRenderer: TextRenderer {
    var currentTime: TimeInterval
    var reduceMotion: Bool

    private static let litOpacity: Double = 0.94
    private static let dimOpacity: Double = 0.38

    func draw(layout: Text.Layout, in ctx: inout GraphicsContext) {
        for line in layout {
            for run in line {
                guard let attr = run[KaraokeWordAttribute.self] else {
                    ctx.draw(run)
                    continue
                }

                let dur = max(0.06, attr.duration)
                let raw = (currentTime - attr.start) / dur

                if raw <= 0.0 {
                    var dimCtx = ctx
                    dimCtx.opacity = Self.dimOpacity
                    dimCtx.draw(run)
                } else if raw >= 1.0 {
                    var litCtx = ctx
                    litCtx.opacity = Self.litOpacity
                    litCtx.addFilter(.shadow(color: .black.opacity(0.18), radius: 1.8, x: 0, y: 0.8))
                    litCtx.draw(run)
                } else {
                    // Continuous linear horizontal sweep with a single-pass feathered opacity mask:
                    // no vertical bounce, no white bloom, and seamless 0.94 -> 0.38 Apple Music transition.
                    let t = min(1.0, max(0.0, raw))
                    let rect = run.typographicBounds.rect
                    let feather = min(32.0, max(14.0, rect.width * 0.55))
                    let totalSpan = rect.width + feather * 2.0
                    let leadCenter = (rect.width * t + feather) / max(1.0, totalSpan)
                    let halfFeatherFrac = (feather * 0.65) / max(1.0, totalSpan)
                    let stopStart = max(0.0, min(1.0, leadCenter - halfFeatherFrac))
                    let stopEnd = max(stopStart + 0.001, min(1.0, leadCenter + halfFeatherFrac))

                    var runCtx = ctx
                    runCtx.addFilter(.shadow(color: .black.opacity(0.16), radius: 1.6, x: 0, y: 0.7))
                    runCtx.drawLayer { layer in
                        layer.draw(run)
                        layer.blendMode = .destinationIn
                        let maskRect = CGRect(
                            x: rect.minX - feather - 8,
                            y: rect.minY - 8,
                            width: rect.width + feather * 2 + 16,
                            height: rect.height + 16
                        )
                        layer.fill(
                            Path(maskRect),
                            with: .linearGradient(
                                Gradient(stops: [
                                    .init(color: .white.opacity(Self.litOpacity), location: 0.0),
                                    .init(color: .white.opacity(Self.litOpacity), location: stopStart),
                                    .init(color: .white.opacity(Self.dimOpacity), location: stopEnd),
                                    .init(color: .white.opacity(Self.dimOpacity), location: 1.0)
                                ]),
                                startPoint: CGPoint(x: rect.minX - feather, y: rect.midY),
                                endPoint: CGPoint(x: rect.maxX + feather, y: rect.midY)
                            )
                        )
                    }
                }
            }
        }
    }
}

private struct ActiveKaraokeLineText: View {
    let words: [LyricWord]
    let baseFont: CGFloat
    let isPlaying: Bool
    let isLyricsVisible: Bool
    let timeOffset: TimeInterval
    let reduceMotion: Bool
    let musicMonitor: MusicMonitor

    var body: some View {
        let paused = !isPlaying || reduceMotion || !isLyricsVisible
        if #available(macOS 15.0, *) {
            // Build attributed run Text ONCE per line outside TimelineView (avoiding 120Hz AST rebuilds)
            let attributedRunText = buildAttributedRunText()
            TimelineView(.animation(minimumInterval: nil, paused: paused)) { context in
                let currentTime = musicMonitor.livePosition(at: context.date) + timeOffset + 0.10
                attributedRunText
                    .font(.system(size: baseFont, weight: .bold))
                    .foregroundColor(.white)
                    .lineSpacing(3.5)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .textRenderer(KaraokeTextRenderer(currentTime: currentTime, reduceMotion: reduceMotion))
            }
        } else {
            TimelineView(.animation(minimumInterval: nil, paused: paused)) { context in
                let currentTime = musicMonitor.livePosition(at: context.date) + timeOffset + 0.10
                Text(buildFallbackAttributedString(at: currentTime))
                    .font(.system(size: baseFont, weight: .bold))
                    .lineSpacing(3.5)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .shadow(color: .black.opacity(0.18), radius: 1.8, y: 0.8)
            }
        }
    }

    @available(macOS 15.0, *)
    private func buildAttributedRunText() -> Text {
        words.reduce(Text("")) { partial, w in
            partial + Text(w.text).customAttribute(
                KaraokeWordAttribute(start: w.start, duration: max(0.06, w.duration))
            )
        }
    }

    private func buildFallbackAttributedString(at currentTime: TimeInterval) -> AttributedString {
        var result = AttributedString()
        for w in words {
            let dur = max(0.06, w.duration)
            let rawProgress = min(1.0, max(0.0, (currentTime - w.start) / dur))
            if rawProgress > 0.0 && rawProgress < 1.0 && w.text.count > 1 {
                let chars = Array(w.text)
                let n = Double(chars.count)
                let feather = 0.70 / n
                for (idx, ch) in chars.enumerated() {
                    let charStart = Double(idx) / n
                    let charSpan = (1.0 / n) + feather
                    let charProg = min(1.0, max(0.0, (rawProgress - charStart + feather * 0.35) / max(0.01, charSpan)))
                    var seg = AttributedString(String(ch))
                    seg.foregroundColor = .white.opacity(0.38 + 0.56 * charProg)
                    result.append(seg)
                }
            } else {
                var seg = AttributedString(w.text)
                seg.foregroundColor = .white.opacity(0.38 + 0.56 * rawProgress)
                result.append(seg)
            }
        }
        return result
    }
}

private struct RowVisualAnimationState: Equatable {
    let opacity: Double
    let blurRadius: CGFloat
    let scale: CGFloat
}

private struct ActiveShadowModifier: ViewModifier {
    let isActive: Bool
    let radius: CGFloat

    func body(content: Content) -> some View {
        if isActive {
            content.shadow(color: .black.opacity(0.24), radius: radius, y: 1)
        } else {
            content
        }
    }
}

private struct NearViewportEffectsModifier: ViewModifier {
    let nearViewport: Bool
    let opacity: Double
    let blurRadius: CGFloat
    let scale: CGFloat
    let reduceMotion: Bool

    func body(content: Content) -> some View {
        if nearViewport {
            let state = RowVisualAnimationState(opacity: opacity, blurRadius: blurRadius, scale: scale)
            if reduceMotion {
                content
                    .opacity(opacity)
                    .scaleEffect(scale, anchor: .leading)
            } else {
                content
                    .opacity(opacity)
                    .blur(radius: blurRadius)
                    .scaleEffect(scale, anchor: .leading)
                    .animation(.easeOut(duration: 0.30), value: state)
            }
        } else {
            // Far-offscreen rows omit _BlurEffect, _ScaleEffect, and _AnimationModifier completely
            // so CoreAnimation never allocates offscreen CA::Render::Image / CIGaussianBlur layers for them.
            content
                .opacity(opacity)
        }
    }
}

/// Equatable lyric row with authentic Apple Music progressive optical depth-of-field blur
/// on near-viewport rows only, word-by-word karaoke glow when syllable timing exists, and smooth GPU transitions.
private struct LyricRowView: View, Equatable {
    let line: LyricLine
    let isCurrent: Bool
    let nearViewport: Bool
    let isLyricsVisible: Bool
    let opacity: Double
    let blurRadius: CGFloat
    let scale: CGFloat
    let baseFont: CGFloat
    let readingMode: ReadingMode
    let showTranslation: Bool
    let isJapaneseTrack: Bool
    let reduceMotion: Bool
    let isSynced: Bool
    let isPlaying: Bool
    let timeOffset: TimeInterval
    let musicMonitor: MusicMonitor
    let onTap: () -> Void

    nonisolated static func == (lhs: LyricRowView, rhs: LyricRowView) -> Bool {
        guard lhs.line == rhs.line
            && lhs.isCurrent == rhs.isCurrent
            && lhs.nearViewport == rhs.nearViewport
            && abs(lhs.opacity - rhs.opacity) < 0.005
            && abs(lhs.blurRadius - rhs.blurRadius) < 0.05
            && abs(lhs.scale - rhs.scale) < 0.001
            && lhs.baseFont == rhs.baseFont
            && lhs.readingMode == rhs.readingMode
            && lhs.showTranslation == rhs.showTranslation
            && lhs.isJapaneseTrack == rhs.isJapaneseTrack
            && lhs.reduceMotion == rhs.reduceMotion
            && lhs.isSynced == rhs.isSynced else {
            return false
        }
        // Only the active karaoke row depends on playback/visibility/offset clock state;
        // skipping these for inactive rows prevents invalidating 50+ rows on play/pause or offset tweaks.
        if lhs.isCurrent {
            return lhs.isPlaying == rhs.isPlaying
                && lhs.isLyricsVisible == rhs.isLyricsVisible
                && abs(lhs.timeOffset - rhs.timeOffset) < 0.01
        }
        return true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4.5) {
            if isCurrent, !reduceMotion, let words = line.words, !words.isEmpty {
                ActiveKaraokeLineText(
                    words: words,
                    baseFont: baseFont,
                    isPlaying: isPlaying,
                    isLyricsVisible: isLyricsVisible,
                    timeOffset: timeOffset,
                    reduceMotion: reduceMotion,
                    musicMonitor: musicMonitor
                )
            } else {
                Text(line.original)
                    .font(.system(size: baseFont, weight: .bold))
                    .foregroundColor(.white)
                    .lineSpacing(3.5)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .modifier(ActiveShadowModifier(isActive: isCurrent, radius: 2.5))
            }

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
                    .modifier(ActiveShadowModifier(isActive: isCurrent, radius: 2.0))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(
            NearViewportEffectsModifier(
                nearViewport: nearViewport,
                opacity: opacity,
                blurRadius: blurRadius,
                scale: scale,
                reduceMotion: reduceMotion
            )
        )
        .contentShape(Rectangle())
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


private final class PanelObserver {
    var token: NSObjectProtocol? {
        willSet {
            if let token { NotificationCenter.default.removeObserver(token) }
        }
    }

    deinit {
        if let token { NotificationCenter.default.removeObserver(token) }
    }
}
