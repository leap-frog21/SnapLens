import AppKit
import Foundation

/// 负责在「整窗透视层」与「框选区域翻译卡」上绘制原位汉化块与导出图片
enum CanvasRenderer {

    /// 在已翻转坐标系（左上角为 0,0，isFlipped = true）的图形上下文中绘制原位汉化块
    static func drawTranslatedBlocks(
        _ blocks: [OCRBlock],
        canvasWidth: CGFloat
    ) {
        for (idx, block) in blocks.enumerated() {
            guard !block.translatedText.isEmpty, block.translatedText != block.originalText else {
                continue
            }

            let text = block.displayText
            let drawRect = computeAdaptivePillRect(for: block, index: idx, allBlocks: blocks, canvasWidth: canvasWidth)
            let pillPath = NSBezierPath(roundedRect: drawRect, xRadius: 4, yRadius: 4)

            block.bgColor.setFill()
            pillPath.fill()

            drawFittedText(
                text,
                in: drawRect.insetBy(dx: 3.5, dy: 1.5),
                fgColor: block.fgColor,
                isParagraph: block.isParagraph,
                baseLineHeight: block.estimatedLineHeight
            )
        }
    }

    /// 将底图 + 原位汉化层合成为高清 Retina NSImage，用于一键复制
    static func renderCompositeImage(
        snapshot: CapturedSnapshot,
        blocks: [OCRBlock],
        showTranslation: Bool
    ) -> NSImage {
        let scale = max(2.0, snapshot.scaleFactor)
        let pxW = Int((snapshot.pointSize.width * scale).rounded())
        let pxH = Int((snapshot.pointSize.height * scale).rounded())

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: max(1, pxW),
            pixelsHigh: max(1, pxH),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            return snapshot.nsImage
        }
        rep.size = snapshot.pointSize

        NSGraphicsContext.saveGraphicsState()
        if let baseCtx = NSGraphicsContext(bitmapImageRep: rep) {
            let cg = baseCtx.cgContext
            cg.draw(snapshot.cgImage, in: CGRect(origin: .zero, size: snapshot.pointSize))

            cg.translateBy(x: 0, y: snapshot.pointSize.height)
            cg.scaleBy(x: 1, y: -1)
            NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: true)

            if showTranslation {
                drawTranslatedBlocks(blocks, canvasWidth: snapshot.pointSize.width)
            }
        }
        NSGraphicsContext.restoreGraphicsState()

        let out = NSImage(size: snapshot.pointSize)
        out.addRepresentation(rep)
        return out
    }

    private static func computeAdaptivePillRect(
        for block: OCRBlock,
        index: Int,
        allBlocks: [OCRBlock],
        canvasWidth: CGFloat
    ) -> CGRect {
        var base = block.rect.insetBy(dx: -3.5, dy: -2.0)
        guard !block.isParagraph else { return base }

        let fontSize = min(17, max(10.5, block.estimatedLineHeight * 0.84))
        let font = NSFont.systemFont(ofSize: fontSize, weight: .medium)
        let measuredW = (block.displayText as NSString).size(withAttributes: [.font: font]).width + 9

        if measuredW > base.width {
            var rightLimit = canvasWidth - 4
            for (j, other) in allBlocks.enumerated() where j != index {
                let verticalOverlap = min(base.maxY, other.rect.maxY) - max(base.minY, other.rect.minY)
                if verticalOverlap > 3 && other.rect.minX > base.minX {
                    rightLimit = min(rightLimit, other.rect.minX - 6)
                }
            }
            let maxAvailW = max(base.width, rightLimit - base.minX)
            base.size.width = min(measuredW, maxAvailW)
        }

        return base
    }

    private static func drawFittedText(
        _ text: String,
        in rect: CGRect,
        fgColor: NSColor,
        isParagraph: Bool,
        baseLineHeight: CGFloat
    ) {
        guard rect.width > 4, rect.height > 4 else { return }

        let weight: NSFont.Weight = isParagraph ? .regular : .medium
        var fontSize = min(18.0, max(10.0, baseLineHeight * (isParagraph ? 0.80 : 0.84)))
        let minFontSize: CGFloat = 9.0

        let style = NSMutableParagraphStyle()
        style.lineBreakMode = isParagraph ? .byWordWrapping : .byTruncatingTail
        style.lineSpacing = isParagraph ? 1.5 : 0
        style.alignment = .left

        var attrs: [NSAttributedString.Key: Any] = [
            .foregroundColor: fgColor,
            .paragraphStyle: style
        ]

        while fontSize > minFontSize {
            let font = NSFont.systemFont(ofSize: fontSize, weight: weight)
            attrs[.font] = font
            if isParagraph {
                let bound = (text as NSString).boundingRect(
                    with: CGSize(width: rect.width, height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading],
                    attributes: attrs
                )
                if bound.height <= rect.height + 4 {
                    break
                }
            } else {
                let singleSize = (text as NSString).size(withAttributes: attrs)
                if singleSize.width <= rect.width + 2 && singleSize.height <= rect.height + 3 {
                    break
                }
            }
            fontSize -= 0.75
        }

        attrs[.font] = NSFont.systemFont(ofSize: max(minFontSize, fontSize), weight: weight)

        if isParagraph {
            (text as NSString).draw(
                with: CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height + 6),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: attrs
            )
        } else {
            let sz = (text as NSString).size(withAttributes: attrs)
            let centeredY = rect.minY + max(0, (rect.height - sz.height) * 0.5)
            (text as NSString).draw(
                in: CGRect(x: rect.minX, y: centeredY, width: rect.width, height: sz.height + 2),
                withAttributes: attrs
            )
        }
    }
}
