import AppKit
import SwiftUI

/// 功能二：极简框选区域翻译悬浮卡（无边框卡片，按图片内容区原位对齐选区，仅在作为键窗口时响应本地 Esc）
@MainActor
final class PinnedCardController: NSObject {
    let id = UUID()
    private var panel: CleanFloatingPanel?
    var translationTask: Task<Void, Never>?
    private var isClosed: Bool = false
    private let snapshot: CapturedSnapshot
    private let model: PinnedCardViewModel
    private let onCloseCallback: (UUID) -> Void

    var windowNumber: Int {
        panel?.windowNumber ?? -1
    }

    init(
        snapshot: CapturedSnapshot,
        isLoading: Bool = true,
        onClose: @escaping (UUID) -> Void
    ) {
        self.snapshot = snapshot
        self.model = PinnedCardViewModel(snapshot: snapshot, isLoading: isLoading)
        self.onCloseCallback = onClose
        super.init()
    }

    func show() {
        guard !isClosed else { return }

        let targetScreen = NSScreen.screens.first(where: { $0.frame.intersects(snapshot.cocoaScreenFrame) }) ?? NSScreen.main
        let visibleFrame = targetScreen?.visibleFrame ?? snapshot.cocoaScreenFrame.insetBy(dx: -40, dy: -40)

        let headerH: CGFloat = 30
        let pad: CGFloat = 10
        let fitScale = computeInitialFitScale(for: snapshot.pointSize, visibleFrame: visibleFrame, headerH: headerH, pad: pad)
        model.scale = fitScale

        let imgW = snapshot.pointSize.width * fitScale
        let imgH = snapshot.pointSize.height * fitScale
        let cardW = max(220, imgW + pad * 2)
        let bodyH = max(44, imgH)
        let cardH = bodyH + pad * 2 + headerH

        // 以内部图片内容区的中心对齐屏幕原选区中心，让框选松手后译文正好落在原位置
        let imageCenterOffsetY = pad + bodyH * 0.5
        var frame = CGRect(
            x: snapshot.cocoaScreenFrame.midX - cardW * 0.5,
            y: snapshot.cocoaScreenFrame.midY - imageCenterOffsetY,
            width: cardW,
            height: cardH
        )

        frame.origin.x = min(max(visibleFrame.minX + 6, frame.origin.x), max(visibleFrame.minX + 6, visibleFrame.maxX - frame.width - 6))
        frame.origin.y = min(max(visibleFrame.minY + 6, frame.origin.y), max(visibleFrame.minY + 6, visibleFrame.maxY - frame.height - 6))

        let p = CleanFloatingPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.onEscape = { [weak self] in self?.close() }
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.isMovableByWindowBackground = true
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let rootView = MinimalTranslationCardView(
            model: model,
            imgSize: CGSize(width: imgW, height: imgH),
            onCopy: { [weak self] in self?.copyTranslatedImage() },
            onClose: { [weak self] in self?.close() }
        )

        p.contentView = NSHostingView(rootView: rootView)
        p.makeKeyAndOrderFront(nil)
        self.panel = p
    }

    func updateBlocks(_ blocks: [OCRBlock], isLoading: Bool) {
        guard !isClosed else { return }
        model.blocks = blocks
        model.isLoading = isLoading
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        translationTask?.cancel()
        translationTask = nil
        panel?.orderOut(nil)
        panel = nil
        onCloseCallback(id)
    }

    private func computeInitialFitScale(for size: CGSize, visibleFrame: CGRect, headerH: CGFloat, pad: CGFloat) -> CGFloat {
        let maxW = max(200, visibleFrame.width * 0.85 - pad * 2)
        let maxH = max(120, visibleFrame.height * 0.82 - headerH - pad * 2)
        return max(0.5, min(1.0, min(maxW / max(1, size.width), maxH / max(1, size.height))))
    }

    private func copyTranslatedImage() {
        let img = CanvasRenderer.renderCompositeImage(
            snapshot: snapshot,
            blocks: model.blocks,
            showTranslation: model.showTranslation
        )
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([img])
        model.copiedToast = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_100_000_000)
            self?.model.copiedToast = false
        }
    }
}

private final class CleanFloatingPanel: NSPanel {
    var onEscape: (() -> Void)?

    override var canBecomeKey: Bool { true }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onEscape?()
        } else {
            super.keyDown(with: event)
        }
    }
}

@MainActor
final class PinnedCardViewModel: ObservableObject {
    let snapshot: CapturedSnapshot
    @Published var blocks: [OCRBlock] = []
    @Published var isLoading: Bool
    @Published var showTranslation: Bool = true
    @Published var scale: CGFloat = 1.0
    @Published var copiedToast: Bool = false

    init(snapshot: CapturedSnapshot, isLoading: Bool) {
        self.snapshot = snapshot
        self.isLoading = isLoading
    }
}

private struct MinimalTranslationCardView: View {
    @ObservedObject var model: PinnedCardViewModel
    let imgSize: CGSize
    let onCopy: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Circle()
                    .fill(model.isLoading ? Color.orange : Color.teal)
                    .frame(width: 6.5, height: 6.5)

                Text(statusLabel)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
                    .lineLimit(1)

                Spacer(minLength: 8)

                Button {
                    model.showTranslation.toggle()
                } label: {
                    Text(model.showTranslation ? "原图" : "译文")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(HUDChipStyle(active: !model.showTranslation))
                .keyboardShortcut("t", modifiers: [])

                Button(action: onCopy) {
                    Text(model.copiedToast ? "已复制" : "复制")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(HUDChipStyle(active: model.copiedToast))
                .keyboardShortcut("c", modifiers: [.command])

                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .bold))
                }
                .buttonStyle(HUDChipStyle())
                .keyboardShortcut(.escape, modifiers: [])
            }
            .padding(.horizontal, 10)
            .frame(height: 30)

            TranslatedSnippetNSViewRepresentable(model: model)
                .frame(width: imgSize.width, height: imgSize.height)
                .clipShape(RoundedRectangle(cornerRadius: 5))
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        }
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(nsColor: NSColor(calibratedWhite: 0.13, alpha: 0.95)))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(Color.white.opacity(0.15), lineWidth: 0.8)
                )
        )
    }

    private var statusLabel: String {
        if model.isLoading {
            return "正在翻译…"
        }
        return model.blocks.isEmpty ? "未识别到英文" : "已译 \(model.blocks.count) 处"
    }
}

private struct TranslatedSnippetNSViewRepresentable: NSViewRepresentable {
    @ObservedObject var model: PinnedCardViewModel

    func makeNSView(context: Context) -> TranslatedSnippetNSView {
        let v = TranslatedSnippetNSView()
        v.model = model
        return v
    }

    func updateNSView(_ nsView: TranslatedSnippetNSView, context: Context) {
        nsView.model = model
        nsView.needsDisplay = true
    }
}

private final class TranslatedSnippetNSView: NSView {
    weak var model: PinnedCardViewModel?

    override var isFlipped: Bool { true }

    override func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let model, let cg = NSGraphicsContext.current?.cgContext else { return }
        cg.saveGState()
        cg.scaleBy(x: model.scale, y: model.scale)

        let imgRect = CGRect(origin: .zero, size: model.snapshot.pointSize)
        model.snapshot.nsImage.draw(in: imgRect)

        if model.showTranslation {
            CanvasRenderer.drawTranslatedBlocks(model.blocks, canvasWidth: model.snapshot.pointSize.width)
        }
        cg.restoreGState()
    }
}
