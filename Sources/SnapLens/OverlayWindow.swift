import AppKit
import SwiftUI

/// 功能一：一键当前软件窗口「中文透视镜」（1:1 原位覆盖 + 鼠标点击完全穿透到底层真软件）
@MainActor
final class OverlayWindowController {
    let id = UUID()
    private var canvasPanel: NSPanel?
    private var hudPanel: NSPanel?
    private var globalClickMonitor: Any?
    private var dismissTask: Task<Void, Never>?
    var translationTask: Task<Void, Never>?
    private var isClosed: Bool = false

    private let snapshot: CapturedSnapshot
    private var blocks: [OCRBlock]
    private var showTranslation: Bool = true
    private var autoDismissOnClick: Bool
    private let onClose: (UUID) -> Void

    private weak var canvasView: PassthroughOverlayView?

    var windowNumbers: Set<Int> {
        var s = Set<Int>()
        if let n = canvasPanel?.windowNumber, n > 0 { s.insert(n) }
        if let n = hudPanel?.windowNumber, n > 0 { s.insert(n) }
        return s
    }

    init(
        snapshot: CapturedSnapshot,
        blocks: [OCRBlock],
        onClose: @escaping (UUID) -> Void
    ) {
        self.snapshot = snapshot
        self.blocks = blocks
        self.autoDismissOnClick = ConfigStore.shared.config.autoDismissOverlayOnClick
        self.onClose = onClose
    }

    func show() {
        guard !isClosed else { return }
        let panel = NSPanel(
            contentRect: snapshot.cocoaScreenFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

        let view = PassthroughOverlayView(frame: CGRect(origin: .zero, size: snapshot.pointSize))
        view.blocks = blocks
        view.showTranslation = showTranslation
        panel.contentView = view
        panel.orderFrontRegardless()

        self.canvasPanel = panel
        self.canvasView = view

        setupHUDControlBar()
        installEventMonitors()
    }

    func updateBlocks(_ newBlocks: [OCRBlock], isLoading: Bool = false) {
        guard !isClosed else { return }
        self.blocks = newBlocks
        canvasView?.blocks = newBlocks
        canvasView?.isLoading = isLoading
        canvasView?.needsDisplay = true
        refreshHUD(isLoading: isLoading)
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true

        dismissTask?.cancel()
        dismissTask = nil
        translationTask?.cancel()
        translationTask = nil

        removeEventMonitors()
        canvasPanel?.orderOut(nil)
        hudPanel?.orderOut(nil)
        canvasPanel = nil
        hudPanel = nil
        onClose(id)
    }

    private func setupHUDControlBar() {
        let hudW: CGFloat = 330
        let hudH: CGFloat = 34
        let winFrame = snapshot.cocoaScreenFrame
        let screenFrame = NSScreen.screens.first(where: { $0.frame.intersects(winFrame) })?.visibleFrame ?? NSScreen.main?.visibleFrame ?? winFrame

        let x = winFrame.midX - hudW * 0.5
        var y = winFrame.maxY + 6
        if y + hudH > screenFrame.maxY {
            y = winFrame.maxY - hudH - 8
        }

        let hud = OverlayHUDPanel(
            contentRect: CGRect(x: x, y: y, width: hudW, height: hudH),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        hud.onEscape = { [weak self] in self?.close() }
        hud.isOpaque = false
        hud.backgroundColor = .clear
        hud.hasShadow = true
        hud.level = .statusBar
        hud.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        self.hudPanel = hud
        refreshHUD(isLoading: blocks.isEmpty)
        hud.orderFrontRegardless()
    }

    private func refreshHUD(isLoading: Bool) {
        guard let hud = hudPanel else { return }
        let bar = OverlayHUDBarView(
            count: blocks.count,
            isLoading: isLoading,
            showTranslation: showTranslation,
            autoDismissOnClick: autoDismissOnClick,
            onToggleTranslation: { [weak self] in
                guard let self, !self.isClosed else { return }
                self.showTranslation.toggle()
                self.canvasView?.showTranslation = self.showTranslation
                self.canvasView?.needsDisplay = true
                self.refreshHUD(isLoading: false)
            },
            onToggleAutoDismiss: { [weak self] in
                guard let self, !self.isClosed else { return }
                self.autoDismissOnClick.toggle()
                ConfigStore.shared.config.autoDismissOverlayOnClick = self.autoDismissOnClick
                self.refreshHUD(isLoading: false)
            },
            onClose: { [weak self] in
                self?.close()
            }
        )
        hud.contentView = NSHostingView(rootView: bar)
    }

    private func installEventMonitors() {
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isClosed, self.autoDismissOnClick else { return }
                let mouse = NSEvent.mouseLocation
                if let hudFrame = self.hudPanel?.frame, hudFrame.contains(mouse) {
                    return
                }
                self.dismissTask?.cancel()
                self.dismissTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    guard !Task.isCancelled else { return }
                    self?.close()
                }
            }
        }

        let ownerID = id
        HotKeyManager.shared.registerOverlayEscape(ownerID: ownerID) { [weak self] in
            Task { @MainActor in
                self?.close()
            }
        }
    }

    private func removeEventMonitors() {
        HotKeyManager.shared.unregisterOverlayEscape(ownerID: id)
        if let m = globalClickMonitor { NSEvent.removeMonitor(m); globalClickMonitor = nil }
    }
}

private final class OverlayHUDPanel: NSPanel {
    var onEscape: (() -> Void)?

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }
}

private final class PassthroughOverlayView: NSView {
    var blocks: [OCRBlock] = []
    var showTranslation: Bool = true
    var isLoading: Bool = false

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        let border = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 10, yRadius: 10)
        NSColor.systemTeal.withAlphaComponent(0.55).setStroke()
        border.lineWidth = 2.0
        border.stroke()

        guard showTranslation, !isLoading else { return }
        CanvasRenderer.drawTranslatedBlocks(blocks, canvasWidth: bounds.width)
    }
}

private struct OverlayHUDBarView: View {
    let count: Int
    let isLoading: Bool
    let showTranslation: Bool
    let autoDismissOnClick: Bool
    let onToggleTranslation: () -> Void
    let onToggleAutoDismiss: () -> Void
    let onClose: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                Circle()
                    .fill(isLoading ? Color.orange : Color.teal)
                    .frame(width: 7, height: 7)
                Text(isLoading ? "正在汉化…" : "已汉化 \(count) 处")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
            }

            Divider().frame(height: 13).background(Color.white.opacity(0.25))

            Button(action: onToggleTranslation) {
                Text(showTranslation ? "看原文" : "看中文")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .buttonStyle(HUDChipStyle(active: !showTranslation))

            Button(action: onToggleAutoDismiss) {
                Text(autoDismissOnClick ? "点击即隐" : "常驻")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .buttonStyle(HUDChipStyle(active: !autoDismissOnClick))

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
            }
            .buttonStyle(HUDChipStyle(active: false))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(
            Capsule()
                .fill(Color(nsColor: NSColor(calibratedWhite: 0.11, alpha: 0.90)))
                .overlay(Capsule().stroke(Color.white.opacity(0.16), lineWidth: 0.8))
        )
    }
}

struct HUDChipStyle: ButtonStyle {
    var active: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(active
                          ? Color.teal.opacity(0.75)
                          : Color.white.opacity(configuration.isPressed ? 0.25 : 0.13))
            )
    }
}
