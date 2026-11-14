import SwiftUI
import AppKit

@MainActor
final class OverlayUIState: ObservableObject {
    @Published var isHovering = false
    @Published var panelSize: NSSize = NSSize(width: 420, height: 112)
}

final class HoverTrackingView: NSView {
    var onHoverChanged: ((Bool) -> Void)?
    private var trackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        onHoverChanged?(false)
    }
}

@MainActor
final class DraggableResizablePanel: NSPanel {
    private enum DragMode: Equatable {
        case none
        case move
        case resize(left: Bool, right: Bool, top: Bool, bottom: Bool)
    }

    private var dragMode: DragMode = .none
    private var initialMouseLocation: NSPoint = .zero
    private var initialWindowFrame: NSRect = .zero
    var onFrameChanged: ((NSRect) -> Void)?

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if ignoresMouseEvents {
            super.sendEvent(event)
            return
        }

        switch event.type {
        case .leftMouseDown:
            let loc = event.locationInWindow
            let size = frame.size
            // Allow clicks on top-right toolbar buttons while keeping rightmost 10pt edge resizable
            let inTopRightToolbar = loc.y > size.height - 32 && loc.x > size.width - 125 && loc.x < size.width - 10
            if inTopRightToolbar {
                dragMode = .none
                super.sendEvent(event)
                return
            }

            let edge: CGFloat = 14
            let onLeft = loc.x <= edge
            let onRight = loc.x >= size.width - edge
            let onBottom = loc.y <= edge
            let onTop = loc.y >= size.height - edge && (loc.x <= size.width - 125 || loc.x >= size.width - 10)

            initialMouseLocation = NSEvent.mouseLocation
            initialWindowFrame = frame
            if onLeft || onRight || onBottom || onTop {
                dragMode = .resize(left: onLeft, right: onRight, top: onTop, bottom: onBottom)
            } else {
                dragMode = .move
            }

        case .leftMouseDragged:
            switch dragMode {
            case .none:
                super.sendEvent(event)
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
            if dragMode != .none {
                UserDefaults.standard.set(frame.origin.x, forKey: "floatingPanelX")
                UserDefaults.standard.set(frame.origin.y, forKey: "floatingPanelY")
                UserDefaults.standard.set(frame.size.width, forKey: "floatingPanelW")
                UserDefaults.standard.set(frame.size.height, forKey: "floatingPanelH")
                dragMode = .none
                return
            }
            super.sendEvent(event)

        default:
            super.sendEvent(event)
        }
    }
}

@MainActor
final class FloatingLyricsPanelController: ObservableObject {
    private var panel: NSPanel?
    private var hostingView: NSHostingView<AnyView>?
    private let uiState = OverlayUIState()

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
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.isMovableByWindowBackground = true
        p.hidesOnDeactivate = false
        p.minSize = NSSize(width: 220, height: 72)
        p.maxSize = NSSize(width: 1600, height: 900)
        p.contentView = container
        p.onFrameChanged = { [weak uiState, weak hosting] newFrame in
            hosting?.frame = NSRect(origin: .zero, size: newFrame.size)
            uiState?.panelSize = newFrame.size
        }

        NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification,
            object: p,
            queue: .main
        ) { [weak p] _ in
            guard let frame = p?.frame else { return }
            UserDefaults.standard.set(frame.origin.x, forKey: "floatingPanelX")
            UserDefaults.standard.set(frame.origin.y, forKey: "floatingPanelY")
        }

        NotificationCenter.default.addObserver(
            forName: NSWindow.didResizeNotification,
            object: p,
            queue: .main
        ) { [weak p, weak uiState] _ in
            guard let frame = p?.frame else { return }
            UserDefaults.standard.set(frame.size.width, forKey: "floatingPanelW")
            UserDefaults.standard.set(frame.size.height, forKey: "floatingPanelH")
            Task { @MainActor in
                uiState?.panelSize = frame.size
            }
        }

        self.panel = p
        self.hostingView = hosting
        syncAppearance(settings: settings)
    }

    func syncAppearance(settings: AppSettings) {
        guard let panel else { return }
        panel.ignoresMouseEvents = settings.clickThroughLocked
        panel.isMovableByWindowBackground = !settings.clickThroughLocked

        if settings.showFloatingWindow {
            if !panel.isVisible {
                panel.orderFrontRegardless()
            }
        } else {
            panel.orderOut(nil)
        }
    }

    private func savedFrame(defaultSize: NSSize) -> NSRect {
        let defaults = UserDefaults.standard
        let savedW = defaults.double(forKey: "floatingPanelW")
        let savedH = defaults.double(forKey: "floatingPanelH")
        let size: NSSize
        if savedW >= 260 && savedW <= 500 && savedH >= 76 && savedH <= 220 {
            size = NSSize(width: savedW, height: savedH)
        } else {
            size = defaultSize
            defaults.set(defaultSize.width, forKey: "floatingPanelW")
            defaults.set(defaultSize.height, forKey: "floatingPanelH")
        }
        if defaults.object(forKey: "floatingPanelX") != nil && defaults.object(forKey: "floatingPanelY") != nil {
            let x = defaults.double(forKey: "floatingPanelX")
            let y = defaults.double(forKey: "floatingPanelY")
            return NSRect(origin: NSPoint(x: x, y: y), size: size)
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
                        .help("锁定穿透（可在菜单栏解锁）")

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
                    .help("隐藏悬浮窗（可在菜单栏重新打开）")
                }
                .foregroundColor(.white.opacity(0.85))
                .padding(.horizontal, 14)
                .padding(.top, 10)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if uiState.isHovering && !settings.clickThroughLocked {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 9))
                    .foregroundColor(.white.opacity(0.45))
                    .padding(10)
                    .allowsHitTesting(false)
            }
        }
        .background(ambientBackground)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.white.opacity(0.16), lineWidth: 1)
        )
        .contextMenu {
            Button("隐藏悬浮窗") {
                settings.showFloatingWindow = false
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
            }

            Color.black.opacity(max(0.22, settings.backgroundOpacity * 0.55))
        }
        .frame(width: uiState.panelSize.width, height: uiState.panelSize.height)
        .clipped()
    }

    @ViewBuilder
    private var albumArtworkView: some View {
        let artSize = min(140, max(52, uiState.panelSize.height - 28))
        Group {
            if let art = musicMonitor.artworkImage {
                Image(nsImage: art)
                    .resizable()
                    .scaledToFill()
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
            Text("等待 Apple Music 播放歌曲…")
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

        VStack(alignment: .leading, spacing: 6) {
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
    }

    @ViewBuilder
    private func lyricRowView(line: LyricLine, isCurrent: Bool, opacity: Double) -> some View {
        let baseFont = CGFloat(settings.fontSize)
        VStack(alignment: .leading, spacing: 3) {
            if isCurrent && coordinator.isJapaneseTrack {
                switch settings.readingMode {
                case .none:
                    EmptyView()
                case .kana:
                    if let kana = line.kana, !kana.isEmpty {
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
                    if let kana = line.kana, !kana.isEmpty {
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
        .scaleEffect(isCurrent ? 1.0 : 0.92, anchor: .leading)
    }
}
