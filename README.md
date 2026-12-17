# 译镜 (SnapLens)

> Minimalist native macOS menu bar utility (Swift / AppKit / ScreenCaptureKit / Vision) for in-place click-through UI translation of English desktop apps and region-capture translation cards.

极简 macOS 原生菜单栏英文软件界面翻译小工具（Swift + AppKit + ScreenCaptureKit + Apple Vision），专门解决英文桌面软件的按钮、侧边栏、设置项与悬停提示无法划词翻译、截图翻译又丢失空间对应关系的问题。

## 核心功能

1. **一键汉化当前窗口**（默认 `⌥ ⌘ T`）：按目标应用隔离捕获前台英文软件窗口（保留自身悬停提示气泡与菜单，自动过滤其他软件的通知遮挡，支持跨双屏），本地 `Vision` 识别控件文字并采样原底色 1:1 原位覆盖中文；覆盖层鼠标穿透，看懂后可直接点击操作底层真实软件。
2. **框选区域翻译**（默认 `⌃ ⌥ A`）：按下瞬间定格当前屏幕，拖拽框选任意区域后生成纯无边框悬浮翻译小卡片，支持原图/译文切换（`T`）、一键复制（`⌘C`）与关闭（`Esc`）。
3. **自定义全局快捷键**：点击菜单栏图标 →「快捷键设置…」，支持直接按键录制组合键或 `F1–F12` 单键，也提供常用预设；基于 `Carbon` 热键实现，无需「辅助功能」或「输入监控」权限，冲突自动回滚。
4. **免配置多通道翻译**：内置常见桌面软件 UI 术语词表与本地持久化缓存；优先调用系统离线翻译（macOS 26+ 已下载英中翻译包时），默认国内直连免 API Key 翻译并带多路并发兜底。

## 下载与安装

前往本仓库的 [Releases](https://github.com/leap-frog21/SnapLens/releases) 页面下载最新版的 `SnapLens-*-macOS.zip`：

1. 解压后将 `译镜.app` 拖入 `/Applications`（应用程序）目录。
2. 由于未购买 Apple 付费公证，首次打开若系统提示“无法验证开发者”或“已损坏”，在终端运行以下命令后打开即可：

```zsh
xattr -cr '/Applications/译镜.app'
open '/Applications/译镜.app'
```

3. 首次触发翻译时，在「系统设置 → 隐私与安全性 → 录屏与系统录音」中勾选 **译镜** 即可（全软件仅需此 1 项权限）。

> 系统要求：macOS 15.0+（当前预编译包为 Apple Silicon `arm64`）。如需开机自启，可在「系统设置 → 通用 → 登录项」中添加 `译镜.app`。

## 从源码构建

在 macOS 15+（Xcode / Swift 6 工具链）下运行：

```zsh
./build_app.sh
open '/Applications/译镜.app'
```

- 默认使用无个人证书信息的本地签名（`SIGN_MODE=adhoc`）输出到 `/Applications/译镜.app`（可用 `APP_DIR=/path/to/译镜.app` 自定义），构建后自动校验 `TeamIdentifier=not set` 并清理 `.build/` 缓存。
- 本机自用时若希望升级重编后无需重新勾选录屏权限，可使用钥匙串中的 `Apple Development` 证书签名：`SIGN_MODE=development ./build_app.sh`。

## 隐私与网络说明

- **图像与 OCR 100% 本地完成**：屏幕捕获通过 macOS `ScreenCaptureKit` 进行，文字识别通过本地 `Apple Vision` 完成，**不会上传任何截图或图像数据**。
- **在线翻译仅发送纯文本片段**：优先命中本地持久化缓存与系统离线翻译（macOS 26+ 已下载英中翻译包时）；仅在离线通道不可用时，才会将 OCR 识别出的待翻译文字发往公共翻译接口兜底（`transmart.qq.com`、`m.youdao.com`、`translate.googleapis.com`、`api.mymemory.translated.net`）。
- **使用建议**：当屏幕上包含密码、API Key、隐私凭证或涉密内容时，请勿在离线翻译未启用状态下触发在线翻译。

## 卸载

1. 点击菜单栏图标退出 **译镜**。
2. 删除应用程序与本地配置/翻译缓存目录：

```zsh
rm -rf '/Applications/译镜.app'
rm -rf ~/Library/Application\ Support/SnapLens
```

3. 如需一并收回权限，在「系统设置 → 隐私与安全性 → 录屏与系统录音」中移除 **译镜** 即可。
