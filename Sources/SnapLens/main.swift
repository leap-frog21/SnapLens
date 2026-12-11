import AppKit
import Carbon
import Foundation

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var windowMenuItem: NSMenuItem?
    private var regionMenuItem: NSMenuItem?
    private var activeOverlay: OverlayWindowController?
    private var regionSelector: RegionSelectorController?
    private var pinnedCards: [UUID: PinnedCardController] = [:]
    private var lastExternalAppPID: pid_t?
    private var isCapturing: Bool = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 单实例运行保护：防止多进程同时写缓存/日志或重复注册热键
        if let bundleID = Bundle.main.bundleIdentifier {
            let myPID = ProcessInfo.processInfo.processIdentifier
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .filter { $0.processIdentifier != myPID }
            if !others.isEmpty {
                NSApp.terminate(nil)
                return
            }
        }

        NSApp.setActivationPolicy(.accessory)

        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            lastExternalAppPID = front.processIdentifier
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
                return
            }
            Task { @MainActor in
                self?.lastExternalAppPID = app.processIdentifier
            }
        }

        setupMenuBar()
        setupGlobalHotKeys()

        NotificationCenter.default.addObserver(
            forName: .snapLensHotKeysChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refreshHotKeyMenuLabels()
            }
        }
    }

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let btn = statusItem.button {
            if let img = NSImage(systemSymbolName: "text.viewfinder", accessibilityDescription: "译镜") {
                let cfg = NSImage.SymbolConfiguration(pointSize: 14.5, weight: .medium)
                let configured = img.withSymbolConfiguration(cfg) ?? img
                configured.isTemplate = true
                btn.image = configured
            } else {
                btn.title = "译"
            }
            btn.toolTip = "译镜"
        }

        let menu = NSMenu()

        let windowItem = NSMenuItem(
            title: "一键汉化当前窗口",
            action: #selector(handleTranslateActiveWindow),
            keyEquivalent: ""
        )
        windowItem.target = self
        HotKeyFormatter.applyToMenuItem(windowItem, binding: ConfigStore.shared.config.windowHotKey)
        menu.addItem(windowItem)
        self.windowMenuItem = windowItem

        let regionItem = NSMenuItem(
            title: "框选区域翻译",
            action: #selector(handleCaptureRegion),
            keyEquivalent: ""
        )
        regionItem.target = self
        HotKeyFormatter.applyToMenuItem(regionItem, binding: ConfigStore.shared.config.regionHotKey)
        menu.addItem(regionItem)
        self.regionMenuItem = regionItem

        menu.addItem(.separator())

        let settingsItem = NSMenuItem(
            title: "快捷键设置…",
            action: #selector(handleOpenSettings),
            keyEquivalent: ","
        )
        settingsItem.target = self
        menu.addItem(settingsItem)

        let quitItem = NSMenuItem(
            title: "退出译镜",
            action: #selector(handleQuit),
            keyEquivalent: "q"
        )
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    private func refreshHotKeyMenuLabels() {
        let cfg = ConfigStore.shared.config
        if let w = windowMenuItem {
            HotKeyFormatter.applyToMenuItem(w, binding: cfg.windowHotKey)
        }
        if let r = regionMenuItem {
            HotKeyFormatter.applyToMenuItem(r, binding: cfg.regionHotKey)
        }
    }

    private func setupGlobalHotKeys() {
        HotKeyManager.shared.configureHandlers(
            onWindowTranslate: { [weak self] in
                Task { @MainActor in
                    guard let self else { return }
                    if let existing = self.activeOverlay {
                        existing.close()
                    } else {
                        self.handleTranslateActiveWindow()
                    }
                }
            },
            onRegionTranslate: { [weak self] in
                Task { @MainActor in
                    self?.handleCaptureRegion()
                }
            }
        )

        let cfg = ConfigStore.shared.config
        _ = HotKeyManager.shared.applyMainPair(window: cfg.windowHotKey, region: cfg.regionHotKey)
    }

    private var ownOverlayWindowNumbers: Set<Int> {
        var nums = activeOverlay?.windowNumbers ?? []
        for card in pinnedCards.values where card.windowNumber > 0 {
            nums.insert(card.windowNumber)
        }
        return nums
    }

    @objc private func handleTranslateActiveWindow() {
        guard !isCapturing else { return }
        activeOverlay?.close()
        isCapturing = true

        let targetPID = lastExternalAppPID
        let excluded = ownOverlayWindowNumbers

        Task { @MainActor [weak self] in
            guard let self else { return }
            let snap: CapturedSnapshot
            do {
                try? await Task.sleep(nanoseconds: 80_000_000)
                snap = try await CaptureAndOCR.captureActiveWindow(
                    preferredPID: targetPID,
                    excludingWindowNumbers: excluded
                )
                // 截图阶段完成即刻释放抓屏锁，不阻塞用户在加载中途关闭并重新发起截图
                self.isCapturing = false
            } catch {
                self.isCapturing = false
                self.showPermissionOrErrorAlert(error)
                return
            }

            let overlay = OverlayWindowController(
                snapshot: snap,
                blocks: [],
                onClose: { [weak self] closedID in
                    if self?.activeOverlay?.id == closedID {
                        self?.activeOverlay = nil
                    }
                }
            )
            self.activeOverlay = overlay
            overlay.show()
            overlay.updateBlocks([], isLoading: true)

            overlay.translationTask = Task { @MainActor [weak overlay] in
                var blocks = await CaptureAndOCR.recognizeUIBlocks(in: snap.cgImage, pointSize: snap.pointSize)
                guard !Task.isCancelled else { return }
                let translations = await TranslationService.shared.translateBlocks(blocks.map(\.originalText))
                guard !Task.isCancelled else { return }
                for i in blocks.indices where i < translations.count {
                    blocks[i].translatedText = translations[i]
                }
                overlay?.updateBlocks(blocks, isLoading: false)
            }
        }
    }

    @objc private func handleCaptureRegion() {
        guard !isCapturing, regionSelector == nil else { return }
        isCapturing = true
        let excluded = ownOverlayWindowNumbers

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try? await Task.sleep(nanoseconds: 60_000_000)
                let screenSnap = try await CaptureAndOCR.captureDisplayUnderMouse(excludingWindowNumbers: excluded)
                self.isCapturing = false

                let selector = RegionSelectorController(screenSnapshot: screenSnap) { [weak self] cropped in
                    guard let self else { return }
                    self.regionSelector = nil
                    if let cropped {
                        self.openTranslatedCard(snapshot: cropped)
                    }
                }
                self.regionSelector = selector
                selector.show()
            } catch {
                self.isCapturing = false
                self.showPermissionOrErrorAlert(error)
            }
        }
    }

    private func openTranslatedCard(snapshot: CapturedSnapshot) {
        let card = PinnedCardController(snapshot: snapshot, isLoading: true) { [weak self] id in
            self?.pinnedCards.removeValue(forKey: id)
        }
        pinnedCards[card.id] = card
        card.show()

        card.translationTask = Task { @MainActor [weak card] in
            var blocks = await CaptureAndOCR.recognizeUIBlocks(in: snapshot.cgImage, pointSize: snapshot.pointSize)
            guard !Task.isCancelled else { return }
            let translations = await TranslationService.shared.translateBlocks(blocks.map(\.originalText))
            guard !Task.isCancelled else { return }
            for i in blocks.indices where i < translations.count {
                blocks[i].translatedText = translations[i]
            }
            card?.updateBlocks(blocks, isLoading: false)
        }
    }

    @objc private func handleOpenSettings() {
        SettingsWindowController.shared.show()
    }

    @objc private func handleQuit() {
        NSApp.terminate(nil)
    }

    private func showPermissionOrErrorAlert(_ error: Error) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "无法捕获屏幕画面"
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: "打开屏幕录制设置")
        alert.addButton(withTitle: "取消")
        if alert.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
