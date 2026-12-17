import Foundation
import Translation

actor TranslationService {
    static let shared = TranslationService()

    private var diskCache: [String: String] = [:]
    private var cacheEpoch: UInt64 = 0
    private let maxCacheEntries: Int = 2000

    /// 常见英文桌面软件高频 UI 术语词表（0 延迟、避免生硬机翻）
    private let builtInUIGlossary: [String: String] = [
        "settings": "设置",
        "preferences": "偏好设置",
        "general": "通用",
        "appearance": "外观",
        "advanced": "高级",
        "account": "账号",
        "accounts": "账号",
        "plugins": "插件",
        "extensions": "扩展",
        "automations": "自动化任务",
        "automation": "自动化",
        "projects": "项目",
        "workspace": "工作区",
        "workspaces": "工作区",
        "shortcuts": "快捷键",
        "keybindings": "快捷键绑定",
        "toggle sidebar": "切换侧边栏",
        "new conversation": "新建对话",
        "new chat": "新建对话",
        "new thread": "新建会话",
        "create with prompt": "用提示词创建",
        "set up in chat": "在聊天中设置",
        "no automations yet": "暂无自动化任务",
        "new": "新建",
        "create": "创建",
        "connect": "连接",
        "disconnect": "断开连接",
        "sign in": "登录",
        "log in": "登录",
        "sign out": "退出登录",
        "log out": "退出登录",
        "cancel": "取消",
        "confirm": "确认",
        "apply": "应用",
        "save": "保存",
        "close": "关闭",
        "delete": "删除",
        "remove": "移除",
        "edit": "编辑",
        "rename": "重命名",
        "copy": "复制",
        "paste": "粘贴",
        "search": "搜索",
        "filter": "筛选",
        "history": "历史记录",
        "refresh": "刷新",
        "reload": "重新加载",
        "retry": "重试",
        "continue": "继续",
        "back": "返回",
        "next": "下一步",
        "done": "完成",
        "open": "打开",
        "import": "导入",
        "export": "导出",
        "update": "更新",
        "check for updates": "检查更新",
        "help": "帮助",
        "about": "关于",
        "now": "刚刚",
        "models": "模型",
        "agents": "智能体",
        "tools": "工具",
        "notifications": "通知",
        "privacy": "隐私",
        "permissions": "权限",
        "enabled": "已启用",
        "disabled": "已禁用"
    ]

    private init() {
        let url = ConfigStore.shared.cacheURL
        if let data = try? Data(contentsOf: url),
           let loaded = try? JSONDecoder().decode([String: String].self, from: data) {
            self.diskCache = loaded
        }
    }

    func clearCache() {
        cacheEpoch &+= 1
        diskCache.removeAll()
        try? FileManager.default.removeItem(at: ConfigStore.shared.cacheURL)
    }

    func cacheCount() -> Int {
        diskCache.count
    }

    /// 批量翻译一组软件界面文本块，自动剥离/还原前导符号与末尾快捷键徽标（如 `Toggle Sidebar ⌘B`、`+ New`）
    func translateBlocks(_ texts: [String], allowOnline: Bool = true) async -> [String] {
        guard !texts.isEmpty else { return [] }

        struct ParsedItem {
            let prefix: String
            let core: String
            let suffix: String
            let normKey: String
        }

        let parsed: [ParsedItem] = texts.map { raw in
            let (p, c, s) = Self.splitDecorations(raw)
            let key = c.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            return ParsedItem(prefix: p, core: c, suffix: s, normKey: key)
        }

        var results = Array(repeating: "", count: texts.count)
        var pendingIndicesByKey: [String: [Int]] = [:]
        var pendingOriginals: [String] = []
        var pendingKeys: [String] = []

        for (i, item) in parsed.enumerated() {
            if item.core.isEmpty {
                results[i] = texts[i]
                continue
            }
            if let hit = builtInUIGlossary[item.normKey] {
                results[i] = item.prefix + hit + item.suffix
            } else if let cached = diskCache[item.normKey] {
                results[i] = item.prefix + cached + item.suffix
            } else {
                if pendingIndicesByKey[item.normKey] == nil {
                    pendingIndicesByKey[item.normKey] = []
                    pendingOriginals.append(item.core)
                    pendingKeys.append(item.normKey)
                }
                pendingIndicesByKey[item.normKey]?.append(i)
            }
        }

        guard !pendingOriginals.isEmpty, !Task.isCancelled else {
            return results
        }

        let startEpoch = cacheEpoch
        var translatedPending: [String]? = try? await translateWithAppleOfflineIfInstalled(pendingOriginals)

        if !Task.isCancelled, allowOnline, (translatedPending == nil || translatedPending?.count != pendingOriginals.count) {
            translatedPending = await translateWithFreeOnline(pendingOriginals)
        }

        guard !Task.isCancelled else { return texts }

        let finalPending = translatedPending ?? pendingOriginals
        let canWriteCache = (cacheEpoch == startEpoch)
        var cacheDirty = false

        for (kIdx, key) in pendingKeys.enumerated() {
            let tr = finalPending[kIdx].trimmingCharacters(in: .whitespacesAndNewlines)
            let effective = tr.isEmpty ? pendingOriginals[kIdx] : tr
            if canWriteCache && effective != pendingOriginals[kIdx] {
                if diskCache.count >= maxCacheEntries, let arbitraryKey = diskCache.keys.first {
                    diskCache.removeValue(forKey: arbitraryKey)
                }
                diskCache[key] = effective
                cacheDirty = true
            }
            for itemIdx in pendingIndicesByKey[key] ?? [] {
                let p = parsed[itemIdx]
                results[itemIdx] = p.prefix + effective + p.suffix
            }
        }

        if canWriteCache && cacheDirty {
            saveCacheToDisk()
        }

        return results
    }

    private func saveCacheToDisk() {
        if let data = try? JSONEncoder().encode(diskCache) {
            try? data.write(to: ConfigStore.shared.cacheURL, options: .atomic)
        }
    }

    /// 剥离前导图标/加号（如 `+ New`）及末尾快捷键标记（如 `Toggle Sidebar ⌘B`）
    private static func splitDecorations(_ raw: String) -> (prefix: String, core: String, suffix: String) {
        var working = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var prefix = ""
        var suffix = ""

        // 前导非字母符号，如 "+ ", "⚠️ ", "• "
        if let firstLetterIdx = working.firstIndex(where: { $0.isLetter || $0.isNumber }) {
            let lead = String(working[..<firstLetterIdx])
            if !lead.isEmpty && lead.count <= 4 {
                prefix = lead
                working = String(working[firstLetterIdx...])
            }
        }

        // 末尾快捷键徽标，例如 " ⌘B", " ⇧⌘P", " ⌥Space"
        let shortcutSymbols = CharacterSet(charactersIn: "⌘⌥⌃⇧↩⌫⇥⎋")
        if let lastSpace = working.lastIndex(of: " ") {
            let tail = String(working[working.index(after: lastSpace)...])
            if tail.count <= 6, tail.unicodeScalars.contains(where: { shortcutSymbols.contains($0) }) {
                suffix = " " + tail
                working = String(working[..<lastSpace])
            }
        }

        return (prefix, working, suffix)
    }

    // MARK: - 1. macOS 原生端侧离线神经网络翻译（若用户已在系统中下载英文->简中语言包，自动启用）

    private func translateWithAppleOfflineIfInstalled(_ items: [String]) async throws -> [String]? {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            let src = Locale.Language(identifier: "en")
            let tgt = Locale.Language(identifier: "zh-Hans")
            let avail = LanguageAvailability()
            let status = await avail.status(from: src, to: tgt)
            guard status == .installed else { return nil }

            let session = TranslationSession(installedSource: src, target: tgt)
            let requests = items.enumerated().map { idx, text in
                TranslationSession.Request(sourceText: text, clientIdentifier: "\(idx)")
            }
            let responses = try await session.translations(from: requests)
            guard responses.count == items.count else { return nil }

            var out = items
            for resp in responses {
                if let idStr = resp.clientIdentifier, let idx = Int(idStr), idx >= 0, idx < out.count {
                    out[idx] = resp.targetText
                }
            }
            return out
        }
        #endif
        return nil
    }

    // MARK: - 3. 免配置开箱即用在线快译（腾讯 TranSmart 原生数组批量直连 + 有道移动版 / Google 并发竞速兜底）

    private func translateWithFreeOnline(_ items: [String]) async -> [String] {
        let t0 = Date()

        // 1) 首选腾讯交互翻译 TranSmart 批量数组接口（国内直连无须代理，单次 POST 批量翻译整屏语句，~100ms）
        do {
            let tm = try await Self.tranSmartTranslateBatched(items)
            if tm.count == items.count, tm.contains(where: { !$0.isEmpty }) {
                Self.appendLog("TranSmart batch ok: \(items.count) items in \(Int(Date().timeIntervalSince(t0) * 1000))ms")
                return tm
            }
        } catch {
            Self.appendLog("TranSmart batch err: \(error.localizedDescription)")
        }

        guard !Task.isCancelled else { return items }

        // 2) 备选：限制最大并发数为 4，对每条语句发起「有道移动版国内直连 vs Google GTX」竞速
        let maxConcurrency = 4
        let raced = await withTaskGroup(of: (Int, String).self) { group in
            var nextIndex = 0
            let initialCount = min(maxConcurrency, items.count)
            while nextIndex < initialCount {
                let idx = nextIndex
                let text = items[idx]
                nextIndex += 1
                group.addTask {
                    guard !Task.isCancelled else { return (idx, text) }
                    return (idx, await Self.raceSingleOnline(text))
                }
            }

            var out = items
            for await (idx, tr) in group {
                out[idx] = tr
                if nextIndex < items.count && !Task.isCancelled {
                    let launchIdx = nextIndex
                    let text = items[launchIdx]
                    nextIndex += 1
                    group.addTask {
                        guard !Task.isCancelled else { return (launchIdx, text) }
                        return (launchIdx, await Self.raceSingleOnline(text))
                    }
                }
            }
            return out
        }
        Self.appendLog("Raced fallback finished: \(items.count) items in \(Int(Date().timeIntervalSince(t0) * 1000))ms")
        return raced
    }

    private static func appendLog(_ line: String) {
        let url = ConfigStore.shared.appSupportDir.appendingPathComponent("translate.log")
        let stamp = ISO8601DateFormatter().string(from: Date())
        let entry = "[\(stamp)] \(line)\n"
        guard let data = entry.data(using: .utf8) else { return }

        // 日志超过 256 KB 时自动滚动覆盖，避免长期增长
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? UInt64,
           size < 262_144,
           let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url, options: .atomic)
        }
    }

    /// 腾讯交互翻译 TranSmart 批量接口（原生支持 text_list 数组输入与等长 auto_translation 数组输出）
    private static func tranSmartTranslateBatched(_ items: [String]) async throws -> [String] {
        guard let url = URL(string: "https://transmart.qq.com/api/imt") else {
            throw URLError(.badURL)
        }
        let clientKey = "browser-chrome-122.0.0-Mac_OS-\(UUID().uuidString.lowercased())-\(Int(Date().timeIntervalSince1970 * 1000))"
        let payload: [String: Any] = [
            "header": [
                "fn": "auto_translation",
                "client_key": clientKey
            ],
            "type": "plain",
            "model_category": "normal",
            "text_domain": "general",
            "source": [
                "lang": "en",
                "text_list": items
            ],
            "target": [
                "lang": "zh"
            ]
        ]

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 3.2
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("https://transmart.qq.com", forHTTPHeaderField: "Origin")
        req.setValue("https://transmart.qq.com/zh-CN/index", forHTTPHeaderField: "Referer")
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36", forHTTPHeaderField: "User-Agent")
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["auto_translation"] as? [String],
              list.count == items.count else {
            throw URLError(.cannotParseResponse)
        }
        return list.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    /// 单条并发竞速：国内直连有道移动版与 Google GTX 同时起跑，首个有效译文立即胜出并取消慢请求
    private static func raceSingleOnline(_ text: String) async -> String {
        let winner: String? = await withTaskGroup(of: String?.self) { group in
            group.addTask {
                if let y = try? await youdaoMobileTranslateSingle(text), !y.isEmpty, y != text {
                    return y
                }
                return nil
            }
            group.addTask {
                if let g = try? await googleTranslateSingle(text), !g.isEmpty, g != text {
                    return g
                }
                return nil
            }
            for await candidate in group {
                if let valid = candidate {
                    group.cancelAll()
                    return valid
                }
            }
            return nil
        }

        if let winner { return winner }
        if let m = try? await myMemoryTranslateSingle(text), !m.isEmpty, m != text {
            return m
        }
        return text
    }

    /// 有道移动版直连网页翻译（免 Cookie / 免签名，校园网及国内网络直连稳定可用）
    private static func youdaoMobileTranslateSingle(_ text: String) async throws -> String {
        guard let url = URL(string: "https://m.youdao.com/translate") else {
            throw URLError(.badURL)
        }
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&+=?")
        let encoded = text.addingPercentEncoding(withAllowedCharacters: allowed) ?? text
        let bodyStr = "inputtext=\(encoded)&type=EN2ZH_CN"

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 3.0
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("https://m.youdao.com/translate", forHTTPHeaderField: "Referer")
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148", forHTTPHeaderField: "User-Agent")
        req.httpBody = bodyStr.data(using: .utf8)

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let html = String(data: data, encoding: .utf8) else {
            throw URLError(.cannotParseResponse)
        }

        // 提取 <ul id="translateResult"> 内第一个 <li>...</li>
        guard let ulRange = html.range(of: "id=\"translateResult\""),
              let liOpen = html.range(of: "<li>", range: ulRange.upperBound..<html.endIndex),
              let liClose = html.range(of: "</li>", range: liOpen.upperBound..<html.endIndex) else {
            throw URLError(.cannotParseResponse)
        }
        let raw = String(html[liOpen.upperBound..<liClose.lowerBound])
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { throw URLError(.cannotParseResponse) }
        return raw
    }

    private func googleTranslateBatched(_ items: [String]) async throws -> [String] {
        // 用不含歧义的换行分隔批量发送，避免拆行错位
        let sanitized = items.map { $0.replacingOccurrences(of: "\n", with: " ") }
        let joined = sanitized.joined(separator: "\n")
        let full = try await Self.googleTranslateSingle(joined)
        let lines = full.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard lines.count == items.count else {
            throw URLError(.cannotParseResponse)
        }
        return lines
    }

    private static func googleTranslateSingle(_ text: String) async throws -> String {
        var comps = URLComponents(string: "https://translate.googleapis.com/translate_a/single")!
        comps.queryItems = [
            URLQueryItem(name: "client", value: "gtx"),
            URLQueryItem(name: "sl", value: "en"),
            URLQueryItem(name: "tl", value: "zh-CN"),
            URLQueryItem(name: "dt", value: "t"),
            URLQueryItem(name: "q", value: text)
        ]
        guard let url = comps.url else { throw URLError(.badURL) }
        var req = URLRequest(url: url)
        req.timeoutInterval = 2.5
        req.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let arr = try JSONSerialization.jsonObject(with: data) as? [Any],
              let sentences = arr.first as? [[Any]] else {
            throw URLError(.cannotParseResponse)
        }

        var output = ""
        for seg in sentences {
            if let piece = seg.first as? String {
                output += piece
            }
        }
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func myMemoryTranslateSingle(_ text: String) async throws -> String {
        var comps = URLComponents(string: "https://api.mymemory.translated.net/get")!
        comps.queryItems = [
            URLQueryItem(name: "langpair", value: "en|zh-CN"),
            URLQueryItem(name: "q", value: text)
        ]
        guard let url = comps.url else { throw URLError(.badURL) }
        var req = URLRequest(url: url)
        req.timeoutInterval = 3.0

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let responseData = root["responseData"] as? [String: Any],
              let translated = responseData["translatedText"] as? String else {
            throw URLError(.cannotParseResponse)
        }
        return translated.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
