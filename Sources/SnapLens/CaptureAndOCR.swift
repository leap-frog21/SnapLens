import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit
import Vision

/// Quartz 全局坐标（主屏左上角 0,0，Y 向下）与 Cocoa 全局坐标（主屏左下角 0,0，Y 向上）互转
enum CoordinateConverter {
    static var primaryScreenHeight: CGFloat {
        NSScreen.screens.first?.frame.height ?? 900
    }

    static func quartzToCocoa(_ qRect: CGRect) -> CGRect {
        let h0 = primaryScreenHeight
        return CGRect(
            x: qRect.origin.x,
            y: h0 - qRect.origin.y - qRect.height,
            width: qRect.width,
            height: qRect.height
        )
    }

    static func cocoaToQuartz(_ cRect: CGRect) -> CGRect {
        let h0 = primaryScreenHeight
        return CGRect(
            x: cRect.origin.x,
            y: h0 - cRect.origin.y - cRect.height,
            width: cRect.width,
            height: cRect.height
        )
    }

    static func screen(forDisplayID displayID: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { screen in
            (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == displayID
        }
    }
}

enum CaptureError: LocalizedError {
    case permissionDenied
    case noTargetWindow
    case captureFailed(String)

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "尚未开启「屏幕录制」权限，请在系统设置 -> 隐私与安全性 -> 录屏与系统录音中允许「译镜」。"
        case .noTargetWindow:
            return "未找到可识别的前台软件窗口。"
        case .captureFailed(let msg):
            return "屏幕捕获失败：\(msg)"
        }
    }
}

enum CaptureAndOCR {

    // MARK: - 屏幕与窗口捕获

    private struct WindowTarget {
        let windowID: CGWindowID
        let ownerPID: pid_t
        let quartzFrame: CGRect
    }

    /// 捕获目标应用最前窗口：仅包含该目标应用自身窗口与悬浮提示气泡，彻底隔离其他应用遮挡弹窗，并支持跨双显示器窗口
    static func captureActiveWindow(preferredPID: pid_t?, excludingWindowNumbers: Set<Int>) async throws -> CapturedSnapshot {
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        } catch {
            throw CaptureError.permissionDenied
        }

        let myPID = ProcessInfo.processInfo.processIdentifier
        let windowInfoList = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []

        func findTarget(matchingPID: pid_t?) -> WindowTarget? {
            for info in windowInfoList {
                guard let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t,
                      ownerPID != myPID,
                      (matchingPID == nil || ownerPID == matchingPID),
                      let layer = info[kCGWindowLayer as String] as? Int,
                      layer == 0,
                      let winNum = info[kCGWindowNumber as String] as? UInt32,
                      let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                      let rect = CGRect(dictionaryRepresentation: boundsDict),
                      rect.width >= 160, rect.height >= 100 else {
                    continue
                }
                return WindowTarget(windowID: winNum, ownerPID: ownerPID, quartzFrame: rect)
            }
            return nil
        }

        let target = (preferredPID != nil && preferredPID != myPID ? findTarget(matchingPID: preferredPID) : nil)
            ?? findTarget(matchingPID: nil)

        guard let target else {
            throw CaptureError.noTargetWindow
        }

        // 若窗口完整落在单块显示器内：用显示器裁剪但排除所有非目标应用窗口（既保留目标应用自身的悬停 Tooltip/菜单，又杜绝其他应用通知遮挡泄密）
        if let containingDisplay = content.displays.first(where: { $0.frame.insetBy(dx: -1, dy: -1).contains(target.quartzFrame) }) {
            let excluded = content.windows.filter { win in
                let pid = win.owningApplication?.processID
                return pid != target.ownerPID || pid == myPID || excludingWindowNumbers.contains(Int(win.windowID))
            }
            return try await captureDisplaySlice(
                qRect: target.quartzFrame,
                display: containingDisplay,
                excludedWindows: excluded
            )
        }

        // 若窗口横跨多块显示器：直接按 SCWindow 独立捕获完整窗口，不丢失副屏半边
        if let scWindow = content.windows.first(where: { $0.windowID == target.windowID }) {
            return try await captureIndependentWindow(scWindow)
        }

        guard let bestDisplay = content.displays.max(by: {
            $0.frame.intersection(target.quartzFrame).area < $1.frame.intersection(target.quartzFrame).area
        }) else {
            throw CaptureError.captureFailed("未找到对应显示器")
        }

        let excluded = content.windows.filter { win in
            let pid = win.owningApplication?.processID
            return pid != target.ownerPID || pid == myPID || excludingWindowNumbers.contains(Int(win.windowID))
        }
        return try await captureDisplaySlice(qRect: target.quartzFrame, display: bestDisplay, excludedWindows: excluded)
    }

    /// 捕获鼠标所在显示器的完整冻结画面（用于框选区域翻译）
    static func captureDisplayUnderMouse(excludingWindowNumbers: Set<Int>) async throws -> CapturedSnapshot {
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            throw CaptureError.permissionDenied
        }

        let myPID = ProcessInfo.processInfo.processIdentifier
        let mouseCocoa = NSEvent.mouseLocation
        let targetScreen = NSScreen.screens.first(where: { NSMouseInRect(mouseCocoa, $0.frame, false) }) ?? NSScreen.main ?? NSScreen.screens.first!
        let qRect = CoordinateConverter.cocoaToQuartz(targetScreen.frame)

        let screenDisplayID = targetScreen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        let display = content.displays.first(where: { $0.displayID == screenDisplayID })
            ?? content.displays.max(by: { $0.frame.intersection(qRect).area < $1.frame.intersection(qRect).area })

        guard let display else {
            throw CaptureError.captureFailed("未找到对应显示器")
        }

        let excluded = content.windows.filter { win in
            win.owningApplication?.processID == myPID || excludingWindowNumbers.contains(Int(win.windowID))
        }

        return try await captureDisplaySlice(qRect: display.frame, display: display, excludedWindows: excluded)
    }

    private static func captureIndependentWindow(_ scWindow: SCWindow) async throws -> CapturedSnapshot {
        let filter = SCContentFilter(desktopIndependentWindow: scWindow)
        let cocoaFrame = CoordinateConverter.quartzToCocoa(scWindow.frame)
        let scale = max(1.0, CGFloat(filter.pointPixelScale))

        let config = SCStreamConfiguration()
        config.width = max(1, Int((scWindow.frame.width * scale).rounded()))
        config.height = max(1, Int((scWindow.frame.height * scale).rounded()))
        config.scalesToFit = false
        config.showsCursor = false
        config.capturesAudio = false

        let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        let ptSize = scWindow.frame.size
        let actualScale = CGFloat(cgImage.width) / max(1.0, ptSize.width)

        return CapturedSnapshot(
            cgImage: cgImage,
            nsImage: NSImage(cgImage: cgImage, size: ptSize),
            pointSize: ptSize,
            cocoaScreenFrame: cocoaFrame,
            scaleFactor: actualScale
        )
    }

    private static func captureDisplaySlice(
        qRect: CGRect,
        display: SCDisplay,
        excludedWindows: [SCWindow]
    ) async throws -> CapturedSnapshot {
        let clippedQuartz = qRect.intersection(display.frame)
        guard clippedQuartz.width > 10, clippedQuartz.height > 10 else {
            throw CaptureError.captureFailed("目标区域不在可见屏幕范围内")
        }

        let filter = SCContentFilter(display: display, excludingWindows: excludedWindows)
        let cocoaFrame = CoordinateConverter.quartzToCocoa(clippedQuartz)
        let matchedScreen = CoordinateConverter.screen(forDisplayID: display.displayID)
        let scale = max(1.0, matchedScreen?.backingScaleFactor ?? CGFloat(filter.pointPixelScale))

        let localRect = CGRect(
            x: clippedQuartz.origin.x - display.frame.origin.x,
            y: clippedQuartz.origin.y - display.frame.origin.y,
            width: clippedQuartz.width,
            height: clippedQuartz.height
        )

        let config = SCStreamConfiguration()
        config.sourceRect = localRect
        config.width = max(1, Int((localRect.width * scale).rounded()))
        config.height = max(1, Int((localRect.height * scale).rounded()))
        config.scalesToFit = false
        config.showsCursor = false
        config.capturesAudio = false

        let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        let pointSize = CGSize(width: localRect.width, height: localRect.height)
        let actualScale = CGFloat(cgImage.width) / max(1.0, pointSize.width)

        return CapturedSnapshot(
            cgImage: cgImage,
            nsImage: NSImage(cgImage: cgImage, size: pointSize),
            pointSize: pointSize,
            cocoaScreenFrame: cocoaFrame,
            scaleFactor: actualScale
        )
    }

    // MARK: - Vision OCR 与软件界面控件智能切分

    private struct RawPiece {
        var rect: CGRect
        var text: String
        var lineHeight: CGFloat
    }

    private struct WordSpan {
        var text: String
        var rect: CGRect
    }

    static func recognizeUIBlocks(in cgImage: CGImage, pointSize: CGSize) async -> [OCRBlock] {
        guard !Task.isCancelled else { return [] }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                if Task.isCancelled {
                    continuation.resume(returning: [])
                    return
                }

                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.usesLanguageCorrection = true
                request.recognitionLanguages = ["zh-Hans", "en-US"]

                let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
                do {
                    try handler.perform([request])
                } catch {
                    continuation.resume(returning: [])
                    return
                }

                guard !Task.isCancelled, let observations = request.results, !observations.isEmpty else {
                    continuation.resume(returning: [])
                    return
                }

                let imageBounds = CGRect(origin: .zero, size: pointSize)
                var rawPieces: [RawPiece] = []
                for obs in observations {
                    guard let top = obs.topCandidates(1).first else { continue }
                    let pieces = splitHorizontalColumnsIfNeeded(
                        candidate: top,
                        observationBox: obs.boundingBox,
                        pointSize: pointSize,
                        imageBounds: imageBounds
                    )
                    rawPieces.append(contentsOf: pieces)
                }

                let filtered = rawPieces.filter { shouldTranslateUIString($0.text) }
                let sampler = ImageColorSampler(cgImage: cgImage, pointSize: pointSize)
                let clustered = clusterParagraphs(filtered, sampler: sampler)

                let blocks: [OCRBlock] = clustered.map { item in
                    let (bg, fg) = sampler.sampleBackgroundAndForeground(for: item.rect, isSecondaryText: item.isSecondaryInk)
                    return OCRBlock(
                        rect: item.rect,
                        originalText: item.text,
                        bgColor: bg,
                        fgColor: fg,
                        isParagraph: item.isParagraph,
                        estimatedLineHeight: item.lineHeight
                    )
                }

                continuation.resume(returning: blocks)
            }
        }
    }

    /// 按任意空白符（空格、制表符、不换行空格）提取每个词的真实区间与坐标框，检测横向大间距并剥离前导图标/末尾快捷键
    private static func splitHorizontalColumnsIfNeeded(
        candidate: VNRecognizedText,
        observationBox: CGRect,
        pointSize: CGSize,
        imageBounds: CGRect
    ) -> [RawPiece] {
        let raw = candidate.string
        let full = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !full.isEmpty,
              let fullRect = sanitizedRect(visionBoxToTopLeftPointRect(observationBox, pointSize: pointSize), within: imageBounds) else {
            return []
        }
        let lineH = max(10, fullRect.height)

        var tokenRanges: [Range<String.Index>] = []
        var idx = raw.startIndex
        while idx < raw.endIndex {
            while idx < raw.endIndex && raw[idx].isWhitespace {
                idx = raw.index(after: idx)
            }
            let start = idx
            while idx < raw.endIndex && !raw[idx].isWhitespace {
                idx = raw.index(after: idx)
            }
            if start < idx {
                tokenRanges.append(start..<idx)
            }
        }

        guard tokenRanges.count >= 2 else {
            return [RawPiece(rect: fullRect, text: full, lineHeight: lineH)]
        }

        var spans: [WordSpan] = []
        for range in tokenRanges {
            let word = String(raw[range])
            if let box = try? candidate.boundingBox(for: range)?.boundingBox,
               box.width > 0,
               let r = sanitizedRect(visionBoxToTopLeftPointRect(box, pointSize: pointSize), within: imageBounds) {
                spans.append(WordSpan(text: word, rect: r))
            } else {
                return [RawPiece(rect: fullRect, text: full, lineHeight: lineH)]
            }
        }

        var groups: [[WordSpan]] = [[spans[0]]]
        for i in 1..<spans.count {
            let prev = spans[i - 1]
            let curr = spans[i]
            let gap = curr.rect.minX - prev.rect.maxX
            if gap > lineH * 1.45 {
                groups.append([curr])
            } else {
                groups[groups.count - 1].append(curr)
            }
        }

        return groups.compactMap { g -> RawPiece? in
            let cleaned = trimIconAndShortcutSpans(g)
            guard !cleaned.isEmpty else { return nil }
            let text = cleaned.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            let unionRect = cleaned.dropFirst().reduce(cleaned[0].rect) { $0.union($1.rect) }
            return RawPiece(rect: unionRect, text: text, lineHeight: max(10, unionRect.height))
        }
    }

    private static func sanitizedRect(_ rect: CGRect, within bounds: CGRect) -> CGRect? {
        guard rect.origin.x.isFinite, rect.origin.y.isFinite, rect.width.isFinite, rect.height.isFinite else {
            return nil
        }
        let clipped = rect.intersection(bounds)
        guard !clipped.isNull, !clipped.isEmpty, clipped.width >= 1, clipped.height >= 1 else {
            return nil
        }
        return clipped
    }

    private static func trimIconAndShortcutSpans(_ spans: [WordSpan]) -> [WordSpan] {
        var out = spans

        while out.count >= 2 {
            let first = out[0].text
            let asciiLetters = first.unicodeScalars.filter {
                ($0.value >= 65 && $0.value <= 90) || ($0.value >= 97 && $0.value <= 122)
            }.count
            let nextStartsWithUpper = out[1].text.first?.isUppercase == true
            let isMisreadCapitalIcon = (first == "A" || first == "I") && nextStartsWithUpper
            let isLeadingIconNoise = (first.count <= 3 && asciiLetters == 0)
                || (first.count == 1 && first != "A" && first != "a" && first != "I")
                || isMisreadCapitalIcon
            if isLeadingIconNoise {
                out.removeFirst()
            } else {
                break
            }
        }

        if out.count >= 2, let last = out.last?.text {
            let shortcutSymbols = CharacterSet(charactersIn: "⌘⌥⌃⇧↩⌫⇥⎋")
            let hasShortcutGlyph = last.count <= 6 && last.unicodeScalars.contains(where: { shortcutSymbols.contains($0) })
            let isMisreadCmdKey = last.range(of: #"^(96|88)[A-Z0-9]$"#, options: .regularExpression) != nil
            if hasShortcutGlyph || isMisreadCmdKey {
                out.removeLast()
            }
        }

        return out
    }

    private static func visionBoxToTopLeftPointRect(_ box: CGRect, pointSize: CGSize) -> CGRect {
        let x = box.minX * pointSize.width
        let y = (1.0 - box.maxY) * pointSize.height
        let w = box.width * pointSize.width
        let h = box.height * pointSize.height
        return CGRect(x: x, y: y, width: w, height: h)
    }

    private static func shouldTranslateUIString(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else { return false }

        var asciiLetters = 0
        var cjkChars = 0
        for scalar in trimmed.unicodeScalars {
            if (scalar.value >= 65 && scalar.value <= 90) || (scalar.value >= 97 && scalar.value <= 122) {
                asciiLetters += 1
            } else if scalar.value >= 0x4E00 && scalar.value <= 0x9FFF {
                cjkChars += 1
            }
        }

        return asciiLetters >= 2 && cjkChars <= asciiLetters
    }

    private struct ClusteredBlock {
        var rect: CGRect
        var text: String
        var lineHeight: CGFloat
        var isParagraph: Bool
        var inkLuma: CGFloat
        var isSecondaryInk: Bool
    }

    /// 严格传递的两阶段视觉行排序（先按 Y 严格排序后按锚点分行，行内按 X 严格排序），再合并连续多行说明段落
    private static func clusterParagraphs(_ pieces: [RawPiece], sampler: ImageColorSampler) -> [ClusteredBlock] {
        guard !pieces.isEmpty else { return [] }

        let byY = pieces.sorted { a, b in
            if a.rect.minY != b.rect.minY { return a.rect.minY < b.rect.minY }
            return a.rect.minX < b.rect.minX
        }

        var rows: [[RawPiece]] = []
        var rowAnchorY: CGFloat = -10_000
        for p in byY {
            if rows.isEmpty || (p.rect.minY - rowAnchorY) > 4.0 {
                rows.append([p])
                rowAnchorY = p.rect.minY
            } else {
                rows[rows.count - 1].append(p)
            }
        }

        let sorted: [RawPiece] = rows.flatMap { row in
            row.sorted { a, b in
                if a.rect.minX != b.rect.minX { return a.rect.minX < b.rect.minX }
                return a.rect.minY < b.rect.minY
            }
        }

        var results: [ClusteredBlock] = []

        for piece in sorted {
            let pieceInkLuma = sampler.sampleInkLuminance(for: piece.rect)
            var merged = false

            if !results.isEmpty {
                for idx in stride(from: results.count - 1, through: max(0, results.count - 4), by: -1) {
                    let prev = results[idx]
                    let vGap = piece.rect.minY - prev.rect.maxY
                    let hRatio = piece.lineHeight / max(1, prev.lineHeight)
                    let leftDiff = abs(piece.rect.minX - prev.rect.minX)
                    let inkDiff = abs(pieceInkLuma - prev.inkLuma)

                    let looksLikeProseLine = prev.text.count >= 34 || prev.text.split(whereSeparator: \.isWhitespace).count >= 6
                    if vGap >= -3,
                       vGap <= prev.lineHeight * 0.68,
                       leftDiff <= prev.lineHeight * 1.25,
                       hRatio >= 0.62, hRatio <= 1.45,
                       inkDiff <= 0.18,
                       looksLikeProseLine {
                        results[idx].rect = prev.rect.union(piece.rect)
                        results[idx].text = prev.text + " " + piece.text
                        results[idx].isParagraph = true
                        merged = true
                        break
                    }
                }
            }

            if !merged {
                results.append(ClusteredBlock(
                    rect: piece.rect,
                    text: piece.text,
                    lineHeight: piece.lineHeight,
                    isParagraph: false,
                    inkLuma: pieceInkLuma,
                    isSecondaryInk: pieceInkLuma > 0.34
                ))
            }
        }

        return results
    }
}

private extension CGRect {
    var area: CGFloat {
        isNull || isEmpty ? 0 : width * height
    }
}

/// 从截图像素中安全采样文本块周边底色与笔迹明度（含非有限值防护与大缓冲上限保护）
private struct ImageColorSampler {
    let width: Int
    let height: Int
    let scaleX: CGFloat
    let scaleY: CGFloat
    let rgbaBytes: [UInt8]

    init(cgImage: CGImage, pointSize: CGSize) {
        // 超高分辨率图像降采样到不超过 4096px 宽做色彩采样，大幅节省采样峰值内存
        let maxDim = 4096
        let rawW = max(1, cgImage.width)
        let rawH = max(1, cgImage.height)
        let downscale = min(1.0, Double(maxDim) / Double(max(rawW, rawH)))
        let w = max(1, Int((Double(rawW) * downscale).rounded()))
        let h = max(1, Int((Double(rawH) * downscale).rounded()))

        self.width = w
        self.height = h
        self.scaleX = CGFloat(w) / max(1, pointSize.width)
        self.scaleY = CGFloat(h) / max(1, pointSize.height)

        var buffer = [UInt8](repeating: 255, count: max(4, w * h * 4))
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        if let ctx = CGContext(
            data: &buffer,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) {
            ctx.interpolationQuality = .low
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        self.rgbaBytes = buffer
    }

    private func clampedPixelBounds(for pointRect: CGRect, insetDX: CGFloat = 0, insetDY: CGFloat = 0) -> (Int, Int, Int, Int)? {
        guard width > 2, height > 2,
              pointRect.origin.x.isFinite, pointRect.origin.y.isFinite,
              pointRect.width.isFinite, pointRect.height.isFinite else {
            return nil
        }
        let pxRect = CGRect(
            x: pointRect.minX * scaleX,
            y: pointRect.minY * scaleY,
            width: pointRect.width * scaleX,
            height: pointRect.height * scaleY
        ).insetBy(dx: insetDX, dy: insetDY)

        guard pxRect.minX.isFinite, pxRect.maxX.isFinite, pxRect.minY.isFinite, pxRect.maxY.isFinite else {
            return nil
        }

        let minX = max(0, min(width - 1, Int(pxRect.minX.rounded(.down))))
        let maxX = max(minX, min(width - 1, Int(pxRect.maxX.rounded(.up))))
        let minY = max(0, min(height - 1, Int(pxRect.minY.rounded(.down))))
        let maxY = max(minY, min(height - 1, Int(pxRect.maxY.rounded(.up))))
        return (minX, maxX, minY, maxY)
    }

    func sampleInkLuminance(for pointRect: CGRect) -> CGFloat {
        guard let (minX, maxX, minY, maxY) = clampedPixelBounds(for: pointRect) else { return 0.15 }

        var lumas: [CGFloat] = []
        let stepX = max(1, (maxX - minX) / 24)
        let stepY = max(1, (maxY - minY) / 8)
        for y in stride(from: minY, through: maxY, by: stepY) {
            for x in stride(from: minX, through: maxX, by: stepX) {
                let idx = (y * width + x) * 4
                let r = CGFloat(rgbaBytes[idx]) / 255.0
                let g = CGFloat(rgbaBytes[idx + 1]) / 255.0
                let b = CGFloat(rgbaBytes[idx + 2]) / 255.0
                lumas.append(0.2126 * r + 0.7152 * g + 0.0722 * b)
            }
        }
        guard !lumas.isEmpty else { return 0.15 }
        lumas.sort()
        let take = max(1, lumas.count / 7)
        return lumas.prefix(take).reduce(0, +) / CGFloat(take)
    }

    func sampleBackgroundAndForeground(for pointRect: CGRect, isSecondaryText: Bool = false) -> (NSColor, NSColor) {
        guard let (minX, maxX, minY, maxY) = clampedPixelBounds(for: pointRect, insetDX: -3, insetDY: -2) else {
            return (.white, NSColor(calibratedWhite: 0.12, alpha: 1))
        }

        var rs: [Int] = []
        var gs: [Int] = []
        var bs: [Int] = []

        let steps = 8
        for i in 0...steps {
            let t = Double(i) / Double(steps)
            let x = minX + Int(Double(maxX - minX) * t)
            let y = minY + Int(Double(maxY - minY) * t)
            appendPixel(x: x, y: minY, rs: &rs, gs: &gs, bs: &bs)
            appendPixel(x: x, y: maxY, rs: &rs, gs: &gs, bs: &bs)
            appendPixel(x: minX, y: y, rs: &rs, gs: &gs, bs: &bs)
            appendPixel(x: maxX, y: y, rs: &rs, gs: &gs, bs: &bs)
        }

        guard !rs.isEmpty else {
            return (.white, NSColor(calibratedWhite: 0.12, alpha: 1))
        }

        rs.sort()
        gs.sort()
        bs.sort()
        let mid = rs.count / 2
        let r = CGFloat(rs[mid]) / 255.0
        let g = CGFloat(gs[mid]) / 255.0
        let b = CGFloat(bs[mid]) / 255.0

        let bg = NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
        let luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let fg: NSColor
        if luminance < 0.53 {
            fg = NSColor(srgbRed: 0.98, green: 0.99, blue: 1.0, alpha: 1.0)
        } else if isSecondaryText {
            fg = NSColor(srgbRed: 0.33, green: 0.36, blue: 0.41, alpha: 1.0)
        } else {
            fg = NSColor(srgbRed: 0.10, green: 0.12, blue: 0.15, alpha: 1.0)
        }

        return (bg, fg)
    }

    private func appendPixel(x: Int, y: Int, rs: inout [Int], gs: inout [Int], bs: inout [Int]) {
        guard x >= 0, x < width, y >= 0, y < height else { return }
        let idx = (y * width + x) * 4
        rs.append(Int(rgbaBytes[idx]))
        gs.append(Int(rgbaBytes[idx + 1]))
        bs.append(Int(rgbaBytes[idx + 2]))
    }
}
