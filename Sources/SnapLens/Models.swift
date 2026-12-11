import AppKit
import Foundation

/// 捕获的图像与坐标系信息（统一以图像左上角为 (0,0)，单位为屏幕 Point）
struct CapturedSnapshot {
    let cgImage: CGImage
    let nsImage: NSImage
    /// 图像在屏幕上的点尺寸（Points）
    let pointSize: CGSize
    /// 对应屏幕的 Cocoa 全局坐标矩形（左下角原点，用于直接定位 NSWindow）
    let cocoaScreenFrame: CGRect
    /// 像素与点的缩放比例（Retina 通常为 2.0）
    let scaleFactor: CGFloat
}

/// 识别并按 UI 控件切分后的文本块（坐标以图像左上角为原点，单位为 Point）
struct OCRBlock: Identifiable {
    let id: UUID
    /// 相对于截图左上角的 Point 矩形
    var rect: CGRect
    var originalText: String
    var translatedText: String
    /// 自动采样的原控件底色
    var bgColor: NSColor
    /// 根据底色明度自动计算的高对比文字色
    var fgColor: NSColor
    /// 是否为多行说明段落
    var isParagraph: Bool
    /// 估计单行高度（用于字号匹配）
    var estimatedLineHeight: CGFloat

    init(
        id: UUID = UUID(),
        rect: CGRect,
        originalText: String,
        translatedText: String = "",
        bgColor: NSColor = .white,
        fgColor: NSColor = .black,
        isParagraph: Bool = false,
        estimatedLineHeight: CGFloat = 14
    ) {
        self.id = id
        self.rect = rect
        self.originalText = originalText
        self.translatedText = translatedText
        self.bgColor = bgColor
        self.fgColor = fgColor
        self.isParagraph = isParagraph
        self.estimatedLineHeight = estimatedLineHeight
    }

    var displayText: String {
        translatedText.isEmpty ? originalText : translatedText
    }
}

/// 全局快捷键绑定（Carbon 虚拟键码 + Carbon 修饰键掩码）
struct HotKeyBinding: Codable, Equatable {
    var keyCode: UInt32
    var carbonModifiers: UInt32

    // cmdKey = 256, shiftKey = 512, optionKey = 2048, controlKey = 4096
    static let defaultWindow = HotKeyBinding(keyCode: 17, carbonModifiers: 2048 | 256) // ⌥⌘T
    static let defaultRegion = HotKeyBinding(keyCode: 0, carbonModifiers: 4096 | 2048) // ⌃⌥A
    static let presetOptionZ = HotKeyBinding(keyCode: 6, carbonModifiers: 2048)        // ⌥Z
    static let presetOptionX = HotKeyBinding(keyCode: 7, carbonModifiers: 2048)        // ⌥X
    static let presetF1 = HotKeyBinding(keyCode: 122, carbonModifiers: 0)              // F1
    static let presetF2 = HotKeyBinding(keyCode: 120, carbonModifiers: 0)              // F2
}

extension Notification.Name {
    static let snapLensHotKeysChanged = Notification.Name("SnapLensHotKeysChanged")
}

/// 应用持久化配置
struct AppConfig: Codable {
    var autoDismissOverlayOnClick: Bool = true
    var windowHotKey: HotKeyBinding = .defaultWindow
    var regionHotKey: HotKeyBinding = .defaultRegion

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.autoDismissOverlayOnClick = try c.decodeIfPresent(Bool.self, forKey: .autoDismissOverlayOnClick) ?? true
        self.windowHotKey = try c.decodeIfPresent(HotKeyBinding.self, forKey: .windowHotKey) ?? .defaultWindow
        self.regionHotKey = try c.decodeIfPresent(HotKeyBinding.self, forKey: .regionHotKey) ?? .defaultRegion
    }
}

final class ConfigStore {
    static let shared = ConfigStore()

    let appSupportDir: URL
    let configURL: URL
    let cacheURL: URL

    var config: AppConfig {
        didSet { saveConfig() }
    }

    private init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        self.appSupportDir = base.appendingPathComponent("SnapLens", isDirectory: true)
        try? FileManager.default.createDirectory(at: appSupportDir, withIntermediateDirectories: true)
        self.configURL = appSupportDir.appendingPathComponent("config.json")
        self.cacheURL = appSupportDir.appendingPathComponent("translation_cache.json")

        if let data = try? Data(contentsOf: configURL),
           let decoded = try? JSONDecoder().decode(AppConfig.self, from: data) {
            self.config = decoded
        } else {
            self.config = AppConfig()
        }
    }

    func saveConfig() {
        if let data = try? JSONEncoder().encode(config) {
            try? data.write(to: configURL, options: .atomic)
        }
    }
}
