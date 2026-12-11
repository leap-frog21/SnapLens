import AppKit
import CoreGraphics
import Foundation

/// 屏幕冻结框选窗口：通过窗口自身响应链处理 Esc（不使用全局/本地宽泛监听器），裁剪后拷贝至独立紧凑位图释放整屏内存
@MainActor
final class RegionSelectorController {
    private var window: KeyableBorderlessWindow?
    private var isFinished: Bool = false
    private let screenSnapshot: CapturedSnapshot
    private let onComplete: (CapturedSnapshot?) -> Void

    init(screenSnapshot: CapturedSnapshot, onComplete: @escaping (CapturedSnapshot?) -> Void) {
        self.screenSnapshot = screenSnapshot
        self.onComplete = onComplete
    }

    func show() {
        let win = KeyableBorderlessWindow(
            contentRect: screenSnapshot.cocoaScreenFrame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.onCancel = { [weak self] in
            self?.finish(with: nil)
        }
        win.isOpaque = true
        win.level = .screenSaver
        win.hasShadow = false
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let selectorView = RegionSelectorView(
            frame: CGRect(origin: .zero, size: screenSnapshot.pointSize),
            snapshot: screenSnapshot,
            onFinish: { [weak self] cropped in
                self?.finish(with: cropped)
            }
        )
        win.contentView = selectorView
        self.window = win

        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
        win.makeFirstResponder(selectorView)
        NSCursor.crosshair.push()
    }

    private func finish(with result: CapturedSnapshot?) {
        guard !isFinished else { return }
        isFinished = true
        NSCursor.pop()
        window?.orderOut(nil)
        window = nil
        onComplete(result)
    }
}

private final class KeyableBorderlessWindow: NSWindow {
    var onCancel: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onCancel?()
        } else {
            super.keyDown(with: event)
        }
    }
}

private final class RegionSelectorView: NSView {
    private let snapshot: CapturedSnapshot
    private let onFinish: (CapturedSnapshot?) -> Void

    private var startPoint: CGPoint?
    private var currentPoint: CGPoint?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    init(frame: NSRect, snapshot: CapturedSnapshot, onFinish: @escaping (CapturedSnapshot?) -> Void) {
        self.snapshot = snapshot
        self.onFinish = onFinish
        super.init(frame: frame)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onFinish(nil)
        } else {
            super.keyDown(with: event)
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        onFinish(nil)
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        startPoint = p
        currentPoint = p
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        currentPoint = convert(event.locationInWindow, from: nil)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard let s = startPoint else {
            onFinish(nil)
            return
        }
        let e = convert(event.locationInWindow, from: nil)
        let sel = CGRect(
            x: min(s.x, e.x),
            y: min(s.y, e.y),
            width: abs(e.x - s.x),
            height: abs(e.y - s.y)
        ).intersection(bounds)

        guard sel.width >= 18, sel.height >= 14 else {
            onFinish(nil)
            return
        }

        let imgW = snapshot.cgImage.width
        let imgH = snapshot.cgImage.height
        let scaleX = CGFloat(imgW) / max(1.0, snapshot.pointSize.width)
        let scaleY = CGFloat(imgH) / max(1.0, snapshot.pointSize.height)

        // 两端点分别取整并夹取到真实像素网格，消除边缘 1px 偏移
        let pxMinX = max(0, min(imgW - 1, Int((sel.minX * scaleX).rounded())))
        let pxMaxX = max(pxMinX + 1, min(imgW, Int((sel.maxX * scaleX).rounded())))
        let pxMinY = max(0, min(imgH - 1, Int((sel.minY * scaleY).rounded())))
        let pxMaxY = max(pxMinY + 1, min(imgH, Int((sel.maxY * scaleY).rounded())))

        let cropPx = CGRect(x: pxMinX, y: pxMinY, width: pxMaxX - pxMinX, height: pxMaxY - pxMinY)
        guard let subCG = snapshot.cgImage.cropping(to: cropPx),
              let compactCG = Self.copyIntoStandaloneBuffer(subCG) else {
            onFinish(nil)
            return
        }

        let alignedSel = CGRect(
            x: CGFloat(pxMinX) / scaleX,
            y: CGFloat(pxMinY) / scaleY,
            width: CGFloat(cropPx.width) / scaleX,
            height: CGFloat(cropPx.height) / scaleY
        )

        let cocoaScreen = snapshot.cocoaScreenFrame
        let newCocoa = CGRect(
            x: cocoaScreen.minX + alignedSel.minX,
            y: cocoaScreen.maxY - alignedSel.maxY,
            width: alignedSel.width,
            height: alignedSel.height
        )

        let croppedSnap = CapturedSnapshot(
            cgImage: compactCG,
            nsImage: NSImage(cgImage: compactCG, size: alignedSel.size),
            pointSize: alignedSel.size,
            cocoaScreenFrame: newCocoa,
            scaleFactor: scaleX
        )
        onFinish(croppedSnap)
    }

    /// 将裁剪块复制到独立紧凑的位图缓冲，立即释放整屏几十 MB 原始大图引用
    private static func copyIntoStandaloneBuffer(_ source: CGImage) -> CGImage? {
        let w = source.width
        let h = source.height
        guard w > 0, h > 0,
              let ctx = CGContext(
                data: nil,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: source.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return source
        }
        ctx.draw(source, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage() ?? source
    }

    override func draw(_ dirtyRect: NSRect) {
        snapshot.nsImage.draw(in: bounds)

        let maskPath = NSBezierPath(rect: bounds)
        var selectionRect: CGRect?
        if let s = startPoint, let c = currentPoint {
            let r = CGRect(x: min(s.x, c.x), y: min(s.y, c.y), width: abs(c.x - s.x), height: abs(c.y - s.y))
            if r.width > 1, r.height > 1 {
                selectionRect = r
                maskPath.appendRect(r)
                maskPath.windingRule = .evenOdd
            }
        }
        NSColor.black.withAlphaComponent(0.32).setFill()
        maskPath.fill()

        if let sel = selectionRect {
            let border = NSBezierPath(rect: sel)
            NSColor.systemTeal.setStroke()
            border.lineWidth = 1.8
            border.stroke()

            let label = "\(Int(sel.width)) × \(Int(sel.height))  · 松手即翻译 (Esc 取消)"
            drawTipBadge(text: label, at: CGPoint(x: sel.minX, y: max(8, sel.minY - 28)))
        } else {
            drawTipBadge(
                text: "拖拽框选要翻译的区域（右键或 Esc 取消）",
                at: CGPoint(x: bounds.midX - 150, y: 36)
            )
        }
    }

    private func drawTipBadge(text: String, at point: CGPoint) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        let sz = (text as NSString).size(withAttributes: attrs)
        let box = CGRect(x: point.x, y: point.y, width: sz.width + 18, height: sz.height + 10)
        let path = NSBezierPath(roundedRect: box, xRadius: 7, yRadius: 7)
        NSColor(calibratedWhite: 0.10, alpha: 0.86).setFill()
        path.fill()
        (text as NSString).draw(at: CGPoint(x: box.minX + 9, y: box.minY + 5), withAttributes: attrs)
    }
}
