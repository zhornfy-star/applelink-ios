# AppleLink iOS 客户端构建与无 Mac 云端打包说明

本目录基于 MIT 开源项目 `wsvn53/scrcpy-mobile`（内核 `scrcpy v4.0 + SDL3 + FFmpeg 8.1`）增量构建，并已将 AppleLink 模块自动纳入 Xcode 16 `PBXFileSystemSynchronizedRootGroup` 编译与 `MainContentView` 首页首个 Tab（`互联`）。

## 已集成的 AppleLink iOS 模块
- `scrcpy-app/Scrcpy Remote/AppleLink/AppleLinkDiscoveryManager.swift`
  - 原生 `NWBrowser` (Bonjour/mDNS) 自动发现 `_adb-tls-connect._tcp` 与 `_applelink._tcp`，支持 HTTPS/HTTP 自签证书自适应拉取 `/api/applelink/v1/synergy`，一键以 1080p 60fps H.265 + Opus 音频 + 独立虚拟屏拉起安卓端桌面或指定应用。
- `scrcpy-app/Scrcpy Remote/AppleLink/LocalSendClientV2.swift`
  - LocalSend v2.1 互通：支持多文件预选队列（无在线设备时也可先选文件）、`https`/`http` 双协议回退、`/api/localsend/v2/register` 手动加 IP、`cancel` 会话释放以及 `/api/applelink/v1/clipboard` 剪贴板推送。
- `scrcpy-app/Scrcpy Remote/AppleLink/HyperSynergyHubView.swift`
  - iOS 15+ 原生 SwiftUI 协同中心视图，已挂载为 `MainContentView.swift` 首个 `互联` Tab。
- `.github/workflows/build-ios-ipa.yml`
  - 免 Mac 云端编译工作流（`macos-15` + Xcode 16 + `CODE_SIGNING_ALLOWED=NO`），自动编译依赖库并输出可自签的 `AppleLink-iOS-unsigned.ipa`。

## 免 Mac 云端编译与 Windows 装机步骤
1. 在 GitHub 创建一个**你自己的仓库**（建议 Private 或 Public Fork），将 `applelink-ios/` 目录内容推送到该仓库 `main` 分支（注意保留 `.gitmodules` 与 `.github/workflows/build-ios-ipa.yml`）。
2. 打开 GitHub 仓库的 **Actions** 页面，选择 **Build AppleLink iOS IPA** 并点击 **Run workflow**（默认开启 `strip_widget_extension=true`，去掉桌面灵动岛扩展以兼容免费 Apple ID 的 App ID 数量限制）。
3. 等待构建完成后，在 Workflow Artifacts 下载 **`AppleLink-iOS-unsigned.ipa`** 到 Windows 电脑。
4. 在 Windows 上使用 **SideStore / AltServer / Sideloadly** 登录你的免费 Apple ID，签名安装到 iPhone 即可（首次安装需在 iPhone `设置 -> 通用 -> VPN与设备管理` 中信任证书）。
