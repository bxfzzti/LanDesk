# LanDesk — 开源免费的 Mac 局域网原生远程桌面（支持 Mac & Windows 主控）

官方网站与下载地址：**[https://desk.dayai.vip](https://desk.dayai.vip)**

零登录、零广告、零第三方服务器中转。专为局域网低延迟控制 Mac 打造：被控端支持 **macOS 14+（Universal: Apple Silicon + Intel）**，主控端现已同时支持 **macOS 11+（Universal）** 与 **Windows 10/11 64 位（1.13 MB 绿色单文件 `LanDeskClient.exe`）**，老款 Intel Mac 与普通 Windows 笔记本都能满帧硬件解码顺畅控制。

---

## 核心特性

- **原生 Windows 客户端连 Mac（`LanDeskClient.exe`）**：仅 **1.13 MB** 绿色单文件免安装、零外部 DLL 依赖；内置 Direct3D 11 + Media Foundation H.264 硬解、WASAPI 声音同步、mDNS 局域网自动发现、**默认 `Ctrl ↔ ⌘` 键位互换**（直接用 `Ctrl+C / V / Z` 操作 Mac）、拖拽传文件以及 Tailscale IP 外网直连。
- **VideoToolbox H.264 零 B 帧硬编 + IOSurface 零缓冲直出**：被控端 `ScreenCaptureKit` + `VideoToolbox` 硬件编码；Mac 主控端 `VTDecompressionSession` → `420v NV12 IOSurface` → `CALayer.contents` 零拷贝直出（支持「❄️ 清凉」1080p/30fps/10M 一键降温模式），彻底消除拖窗虚影与队列堆积。
- **局域网端到端 TLS 加密**：基于苹果原生 `Network.framework` TLS 1.2 (`TLS_PSK_WITH_AES_128_GCM_SHA256`)，无需任何付费开发者证书，画面、键盘输入、剪贴板与文件全程加密传输。
- **自适应 1:1 Retina 虚拟屏**：自动按主控 Mac 真实屏幕像素比例（16:10 / 16:9 / 刘海屏）动态创建虚拟显示器并镜像桌面，解决「无显示器 Mac mini」或「比例不一致黑边/发虚」问题；也支持在多台物理显示器之间一键切换。
- **类似 AirDrop 的信任设备弹窗**：新设备接入可在被控端弹窗选择 **「允许一次 / 始终信任 / 拒绝」**；或通过 6 位配对码连接并保存设备信任令牌，下次免密秒连。
- **原生触摸板手势 & 快捷键穿透**：支持双指高帧率惯性滚动、捏合缩放（`⌘+` / `⌘-`）、双指轻扫前进后退，以及 `⌘⇥` / `⌘Space` 快捷键穿透（`Ctrl+Option+Cmd+G` 一键切回本机）。
- **48kHz 系统声音 + 双向剪贴板 + 拖拽传文件 + 内置局域网快传下载**：文件或文件夹拖入远程桌面即自动校验 SHA-256 并保存到对方 `~/Downloads/LanDesk Transfers`；Host 菜单栏支持一键开启局域网 HTTP 分享页（`47891` 端口）方便同 Wi-Fi 的另一台 Mac 浏览器直接下载客户端。

---

## 快速安装与使用

### 1. 下载安装包
前往 **[https://desk.dayai.vip](https://desk.dayai.vip)** 或本仓库 **[Releases 页面](https://github.com/bxfzzti/LanDesk/releases)** 下载：
- `LanDesk-v2.0.0-macOS.dmg`（Mac 双端完整镜像，含「首次打开修复.command」）
- `LanDeskHost-macOS14+-Universal.zip`（仅 Mac 被控端）
- `LanDeskClient-macOS11+-Universal.zip`（仅 Mac 主控端）
- `LanDeskClient-Windows-x64.zip`（**Windows 10/11 64 位主控端**，1.1 MB 绿色单文件免装运行库，支持 Direct3D 11 + Media Foundation 硬解、WASAPI 声音、Ctrl↔⌘ 互换、拖拽传文件与 mDNS 自动发现）

> **关于未公证开源应用首次打开提示：**  
> 将 App 拖入「应用程序」文件夹后，可双击镜像内的 `首次打开修复.command`，或右键 App → 打开，或在终端执行：
> ```bash
> xattr -cr /Applications/LanDeskHost.app /Applications/LanDeskClient.app
> ```

### 2. 被控端授权（首次 2 步）
打开 `LanDeskHost.app`，首次引导窗口会提示依次开启：
1. **屏幕录制**（`隐私与安全性 → 屏幕录制` 勾选 `LanDeskHost`）
2. **辅助功能**（`隐私与安全性 → 辅助功能` 勾选 `LanDeskHost`）

### 3. 主控端连接
在另一台 Mac 打开 `LanDeskClient.app`，局域网列表会自动发现主机；输入 6 位配对码连接，或留空后直接在被控端弹窗点击「允许」。鼠标移到远程窗口顶部边缘即可呼出悬浮工具栏。

---

## 源码编译与自动化测试

系统需安装 Xcode Command Line Tools (`xcode-select --install`)：

```bash
# 本地编译（若钥匙串存在 "LanDesk Local Dev" 证书会自动签名以保留系统权限）
bash scripts/build.sh

# 发布版构建（Ad-hoc 签名并打包 .dmg 与 Universal .zip）
bash scripts/build.sh --release

# 运行全套验证（Universal 架构校验、vtool 兼容检查、codesign、DMG 校验与 TLS 1.2 闭环测试）
bash scripts/test.sh --release
```

Windows 客户端构建与单元测试（Windows 10/11 + Visual Studio / MSVC + CMake）：

```powershell
cmake -S WindowsClient -B build-win -G Ninja -DCMAKE_BUILD_TYPE=Release
cmake --build build-win --parallel
.\build-win\LanDeskClientTests.exe
```

---

## 开源协议

本项目基于 [MIT License](LICENSE) 开源。
