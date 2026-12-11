import AppKit
import SwiftUI

enum RecordingTarget {
    case windowTranslate
    case regionTranslate
}

@MainActor
final class SettingsViewModel: ObservableObject {
    @Published var windowHotKey: HotKeyBinding = ConfigStore.shared.config.windowHotKey
    @Published var regionHotKey: HotKeyBinding = ConfigStore.shared.config.regionHotKey
    @Published var recordingTarget: RecordingTarget? = nil
    @Published var autoDismiss: Bool = ConfigStore.shared.config.autoDismissOverlayOnClick
    @Published var statusMsg: String = ""
    @Published var statusIsError: Bool = false

    weak var hostWindow: NSWindow?
    private var keyMonitor: Any?

    func startRecording(for target: RecordingTarget) {
        stopRecording()
        recordingTarget = target
        HotKeyManager.shared.suspendAll()
        statusIsError = false
        statusMsg = "请按下新组合键或 F1~F12（Esc 取消）"

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            // 严格限定仅拦截发往当前设置窗口的按键事件
            guard let host = self.hostWindow, event.window === host else {
                return event
            }
            if event.keyCode == 53 {
                self.stopRecording()
                self.statusMsg = ""
                return nil
            }
            guard let newBinding = HotKeyFormatter.binding(from: event) else {
                NSSound.beep()
                self.statusIsError = true
                self.statusMsg = "普通字母键需搭配 ⌘/⌥/⌃/⇧ 之一（或直接按 F1~F12）"
                return nil
            }
            self.tryCommitBinding(newBinding, for: target)
            return nil
        }
    }

    func stopRecording() {
        if let m = keyMonitor {
            NSEvent.removeMonitor(m)
            keyMonitor = nil
        }
        recordingTarget = nil
        HotKeyManager.shared.resumeAll()
    }

    func tryCommitBinding(_ newBinding: HotKeyBinding, for target: RecordingTarget) {
        let candidateWin = (target == .windowTranslate) ? newBinding : windowHotKey
        let candidateReg = (target == .regionTranslate) ? newBinding : regionHotKey

        switch HotKeyManager.shared.applyMainPair(window: candidateWin, region: candidateReg) {
        case .success:
            windowHotKey = candidateWin
            regionHotKey = candidateReg
            var c = ConfigStore.shared.config
            c.windowHotKey = candidateWin
            c.regionHotKey = candidateReg
            ConfigStore.shared.config = c
            stopRecording()
            NotificationCenter.default.post(name: .snapLensHotKeysChanged, object: nil)
            statusIsError = false
            statusMsg = "已更新为 \(HotKeyFormatter.displayString(for: newBinding))"
        case .failure(let err):
            NSSound.beep()
            stopRecording()
            statusIsError = true
            statusMsg = err.localizedDescription
        }
    }

    func applyHotKeyPair(win: HotKeyBinding, reg: HotKeyBinding) {
        stopRecording()
        switch HotKeyManager.shared.applyMainPair(window: win, region: reg) {
        case .success:
            windowHotKey = win
            regionHotKey = reg
            var c = ConfigStore.shared.config
            c.windowHotKey = win
            c.regionHotKey = reg
            ConfigStore.shared.config = c
            NotificationCenter.default.post(name: .snapLensHotKeysChanged, object: nil)
            statusIsError = false
            statusMsg = "已切换为 \(HotKeyFormatter.displayString(for: win)) / \(HotKeyFormatter.displayString(for: reg))"
        case .failure(let err):
            NSSound.beep()
            statusIsError = true
            statusMsg = err.localizedDescription
        }
    }
}

@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    static let shared = SettingsWindowController()
    private var window: NSWindow?
    private let viewModel = SettingsViewModel()

    func show() {
        if let win = window {
            viewModel.windowHotKey = ConfigStore.shared.config.windowHotKey
            viewModel.regionHotKey = ConfigStore.shared.config.regionHotKey
            viewModel.autoDismiss = ConfigStore.shared.config.autoDismissOverlayOnClick
            NSApp.activate(ignoringOtherApps: true)
            win.makeKeyAndOrderFront(nil)
            return
        }

        let win = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 430, height: 250),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = "译镜 · 快捷键设置"
        win.center()
        win.isReleasedWhenClosed = false
        win.delegate = self
        viewModel.hostWindow = win
        win.contentView = NSHostingView(rootView: SettingsView(model: viewModel))

        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
        self.window = win
    }

    func windowWillClose(_ notification: Notification) {
        viewModel.stopRecording()
    }

    func windowDidResignKey(_ notification: Notification) {
        if viewModel.recordingTarget != nil {
            viewModel.stopRecording()
            viewModel.statusMsg = ""
        }
    }
}

private struct SettingsView: View {
    @ObservedObject var model: SettingsViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            GroupBox("全局快捷键（点击按键框后直接按下新快捷键）") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("一键汉化当前软件窗口：")
                        Spacer()
                        shortcutButton(for: .windowTranslate, binding: model.windowHotKey)
                    }

                    HStack {
                        Text("框选区域截图翻译：")
                        Spacer()
                        shortcutButton(for: .regionTranslate, binding: model.regionHotKey)
                    }

                    HStack(spacing: 6) {
                        Text("快捷预设：")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                        Button("⌥Z / ⌥X") {
                            model.applyHotKeyPair(win: .presetOptionZ, reg: .presetOptionX)
                        }
                        .controlSize(.small)

                        Button("F1 / F2") {
                            model.applyHotKeyPair(win: .presetF1, reg: .presetF2)
                        }
                        .controlSize(.small)

                        Button("恢复默认") {
                            model.applyHotKeyPair(win: .defaultWindow, reg: .defaultRegion)
                        }
                        .controlSize(.small)
                    }

                    Divider()

                    Toggle("整窗汉化时，点击底层软件按钮后自动收起汉化层", isOn: $model.autoDismiss)
                        .onChange(of: model.autoDismiss) { _, newVal in
                            ConfigStore.shared.config.autoDismissOverlayOnClick = newVal
                        }
                }
                .font(.system(size: 12.5))
                .padding(8)
            }

            HStack {
                if !model.statusMsg.isEmpty {
                    Text(model.statusMsg)
                        .font(.system(size: 11.5))
                        .foregroundStyle(model.statusIsError ? .red : .teal)
                        .lineLimit(1)
                }
                Spacer()
                Button("清空翻译缓存") {
                    Task {
                        await TranslationService.shared.clearCache()
                        model.statusIsError = false
                        model.statusMsg = "本地翻译缓存已清空"
                    }
                }
                .controlSize(.small)
            }
        }
        .padding(16)
        .frame(width: 430)
    }

    @ViewBuilder
    private func shortcutButton(for target: RecordingTarget, binding: HotKeyBinding) -> some View {
        let isRec = (model.recordingTarget == target)
        Button {
            if isRec {
                model.stopRecording()
            } else {
                model.startRecording(for: target)
            }
        } label: {
            Text(isRec ? "请按键… (Esc 取消)" : HotKeyFormatter.displayString(for: binding))
                .font(.system(size: 12, weight: .semibold, design: isRec ? .default : .monospaced))
                .foregroundStyle(isRec ? .white : .primary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .frame(minWidth: 126)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(isRec ? Color.teal : Color.secondary.opacity(0.15))
                )
        }
        .buttonStyle(.plain)
    }
}
