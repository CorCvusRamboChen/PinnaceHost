<div align="center">

<img src=".github/icon.png" width="128" height="128" alt="Pinnace Host 图标">

# Pinnace Host

**专为掌上触控重塑的远程桌面：[Pinnace](https://pinnace.app) 的 Mac 端。**

[English](README.md) | 简体中文

[![License](https://img.shields.io/badge/license-Apache%202.0-blue)](LICENSE)
![macOS 26+](https://img.shields.io/badge/macOS-26%2B-black?logo=apple)
![Apple silicon](https://img.shields.io/badge/Apple%20silicon-arm64-555)
![Swift 6.2](https://img.shields.io/badge/Swift-6.2-F05138?logo=swift&logoColor=white)
![Rust](https://img.shields.io/badge/Rust-stable-B7410E?logo=rust)

</div>

Pinnace Host 是一个菜单栏 app。它不把 Mac 的屏幕缩小塞进手机，而是给每台配对的手机一块专属的显示器，大小按手机来，
推流过去，再把手机上的触摸、键盘和指针操作传回 Mac。你的 app 窗口可以挪到这块显示器上，菜单和 Touch Bar 也会变成
适合触控的样子一起过去。

这个仓库包含 Mac 端、它使用的线上协议（规范、测试向量、Swift 实现和 Rust 核心）以及摄像头扩展。
**手机客户端请到 [pinnace.app](https://pinnace.app) 下载。**

## 功能

- **手机专属显示器。** 一块和手机尺寸、比例一致的虚拟显示器，用 HEVC 推流；任意窗口都能挪上去，也能直接在上面打开
  app。
- **原生菜单、键盘和 Touch Bar。** 通过辅助功能读取前台 app 的菜单栏和 Touch Bar，以触控控件的形式显示；打字直接输入到
  当前的文本框，键盘布局也一并照顾到。
- **声音。** Mac 本机的声音用 AAC-ELD 编码后在手机上播放。
- **从手机解锁。** 知道登录密码的手机可以解锁一台锁屏的 Mac。
- **隐私屏幕。** 手机使用 Mac 时，Mac 自己的显示器会被遮住，坐在电脑前的人看不到会话内容。
- **iPhone 当摄像头。** 可选的摄像头扩展会在 FaceTime、Zoom 等所有摄像头 app 里加入「Pinnace 摄像头」，画面来自手机。
- **随处连接。** 在局域网内手机通过 Bonjour 找到 Mac；在外面两端直接打洞穿透 NAT，失败时退回到你自己 Cloudflare
  账号里的中继。

## 安装

### 环境要求

- Apple 芯片的 Mac，macOS 26 或更高版本。
- Xcode 27.2 或更高版本。
- 通过 [rustup](https://rustup.rs) 安装的 Rust stable，以及这些 Apple 目标：

  ```sh
  rustup target add aarch64-apple-darwin aarch64-apple-ios aarch64-apple-ios-sim
  ```

  需要 iOS 目标，是因为同一个 `PinnaceCore` 包也给手机 app 用。

### 从源码构建

```sh
git clone https://github.com/hiouttime/PinnaceHost.git
cd PinnaceHost
scripts/install.sh
```

`install.sh` 会编译 Rust 核心和 app，放到 `/Applications/PinnaceHost.app` 并打开。再次运行会原地替换并保持签名不变，
已经授予的权限不用重新给。想在 `.build/` 里得到 Developer ID 签名并公证过的 DMG，运行 `scripts/package.sh`。

要在 Xcode 里开发，先运行一次 `Core/ffi/build-apple.sh`（改了 `Core/` 之后也要重新运行）：`PinnaceCore` 包的二进制
和生成的 Swift 是构建产物，不在 git 里。然后打开 `PinnaceHost.xcodeproj`。

如果 `xcode-select` 指向 Command Line Tools，Xcode 和 SwiftPM 命令前要加上
`DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`；脚本里已经加了。

### 签名

`Config/PinnaceHost.xcconfig` 里只有占位值：没有 team、bundle id 前缀是 `com.example`、没有 entitlements，也没有
Cloudflare 客户端。要用自己的 Apple team 签名，新建 `Config/Local.xcconfig`（已被 gitignore）：

```
DEVELOPMENT_TEAM = ABCDE12345
PINNACE_BUNDLE_ID_PREFIX = com.yourname
PINNACE_HOST_ENTITLEMENTS = $(SRCROOT)/Config/Local.entitlements
```

`PINNACE_HOST_ENTITLEMENTS` 是可选的。不设置的话 Mac 端照样能运行，只是没有摄像头，也只信任在这台 Mac 上配对过的
手机。可能需要写进去的 entitlements：

- `com.apple.developer.system-extension.install`，用于摄像头扩展。需要付费的 Apple Developer team，并且描述文件包含
  System Extension 能力；`install.sh` 带了 `-allowProvisioningUpdates`，Xcode 可以自动加上。
- 带 CloudKit 的 iCloud 容器（`com.apple.developer.icloud-container-identifiers` 和
  `com.apple.developer.icloud-services`），用于不经配对直接信任同一 iCloud 账号下的设备。Mac 端从自己的签名里读出
  容器，手机端必须使用同一个容器。

`PINNACE_CLOUDFLARE_CLIENT_ID` 用于开启远程连接，填你自己 Cloudflare 账号里的 OAuth 客户端；客户端需要什么配置，见
`Config/PinnaceHost.xcconfig`。

## 快速开始

第一次打开 Pinnace Host 时，设置窗口会带你完成三步：

1. **授予权限。**
   - **辅助功能**：用于点击、滚动和打字，读取菜单和 Touch Bar，以及摆放窗口。
   - **屏幕录制**：用于推流手机的显示器和显示窗口预览。
   - **录制音频**：用于把 Mac 的声音传到手机上。

   如果没有弹出授权窗口，请在「系统设置」›「隐私与安全性」里手动添加 Pinnace Host。
   这一步还可以安装**可选的摄像头扩展**：点「安装」，然后在「系统设置」›「通用」›「登录项与扩展」里允许它。
2. **添加客户端。** 在手机上从 [pinnace.app](https://pinnace.app) 安装 Pinnace，与这台 Mac 配对。手机只需输入一次
   Mac 的登录密码；登录了同一 iCloud 账号的手机无需配对即被信任。
3. **配置连接方式。** 局域网开箱即用。要从别处连接，登录你的 Cloudflare 账号；登录之前，Mac 端会先告诉你它会在账号里
   创建哪些资源。

之后 Pinnace Host 常驻菜单栏，你可以在那里看到连接情况、配对新手机或重新打开设置。

## 隐私保护

Pinnace Host 没有账号体系、没有统计分析、没有遥测，中间也没有任何 Pinnace 的服务器。

- **端到端加密。** 手机和 Mac 在 5988 端口上用 TLS 1.3 或 QUIC 通信，只凭配对时固定下来的设备密钥互相认可。屏幕、
  声音、输入和摄像头的每个字节都在这条加密通道里传输，经不经中继都一样。
- **密码只在你的设备之间。** 手机在加密通道里把 Mac 的登录密码发送一次，以便之后解锁 Mac；Mac 像登录窗口那样校验它，
  不会保存。只有输入了 Mac 上显示的配对码、或在同一 iCloud 账号下的手机才能走到这一步，并且每 15 分钟最多接受三次
  错误密码。
- **你自己的 iCloud。** 受信任的设备列表存放在你 iCloud 账号的 CloudKit **私有**数据库中，只有你能读取。
- **你自己的 Cloudflare。** 远程连接使用的是**你**的 Cloudflare 账号里的资源（一个作为连接请求信箱的 D1 数据库，
  以及一个 Realtime TURN 密钥），通过 OAuth 和 PKCE 登录，令牌保存在 Mac 的钥匙串里。寻找直连路径时，还会向公共
  STUN 服务器查询 Mac 的公网地址。
- **摄像头只在使用时开启。** 只有 Mac 上有 app 正在使用「Pinnace 摄像头」时，手机的摄像头才会打开。
- **Mac 前不藏事。** 手机连接期间，隐私屏幕会遮住 Mac 自己的显示器并提示它正在被远程使用，菜单栏也会显示有几台设备
  已连接。

一切都在这个仓库里：读代码、自己编译、亲自验证。

## 开发

### 测试

```sh
(cd Packages/PinnaceProtocol && swift test)      # Swift 协议和 Cloudflare 客户端
(cd Packages/PinnaceHostKit && swift test)       # Mac 端的各项能力
(cd Core && cargo test)                          # Rust 核心，使用同一套测试向量
```

### 协议

[`Protocol/v1.md`](Protocol/v1.md) 是手机和 Mac 之间的线上协议，以它为准：实现和规范不一致时，以规范为准。控制消息
用 CBOR 编码，和视频、音频、输入通道并列。

[`Protocol/vectors/v1.json`](Protocol/vectors/v1.json) 由 Swift 编码器写出
（`PINNACE_WRITE_VECTORS=1 swift test --filter vectorsFileIsWhatTheSwiftEncodersWrite`），Swift 包和 Rust 核心都会
读回来校验，两边不会悄悄跑偏。Rust 核心的说明见 [`Core/README.md`](Core/README.md)。

### 摄像头扩展

`PinnaceCamera/` 是一个 Core Media I/O 摄像头扩展，作为系统扩展打包在 app 里。Mac 端通过它的 sink 流把手机的画面
送进去；没有手机在发送时显示占位画面。它只在你要求时从设置窗口安装，并且：

- app 必须从 `/Applications` 运行（`install.sh` 会放到那里；DerivedData 里的构建装不上扩展）；
- macOS 只会用不同版本号替换已安装的扩展，所以 `install.sh` 给每次构建一个新的 `CURRENT_PROJECT_VERSION`。被替换或
  移除的扩展可能要等 Mac 重启后才会卸载。

`systemextensionsctl list` 可以查看已安装的扩展。扩展的日志在「控制台」里，不在 Xcode 里。

### 目录结构

```
PinnaceHost.xcodeproj         菜单栏 app 的工程
PinnaceHost/                  app 源码
  App/                        app 的场景：菜单栏面板和设置窗口
  Session/                    HostModel 管理会话；StageWindows、StagePointer、FrontAppFeed 负责手机显示器上的
                              事情：窗口、指针、菜单、Touch Bar、文本焦点
  Relay/                      5988 端口的监听，以及每台已连接手机的 RelaySession
  Remote/                     经由 Cloudflare 的远程连接
  Camera/                     安装摄像头扩展，并把手机的画面送进去
  Trust/                      哪些手机可以连接、配对、登录密码校验、本机名称和地址
  Permissions/                辅助功能、屏幕录制和录制音频权限的当前状态
  Views/                      菜单栏面板、配对和设置界面
PinnaceCamera/                摄像头扩展
Packages/PinnaceProtocol/     手机和 Mac 之间的线上格式（Swift），附带测试
  PinnaceProtocol/            传输、消息、配对、身份，以及消息携带的模型
  PinnaceCloudflare/          远程连接用到的 Cloudflare 账号、信箱和 TURN 凭据
Packages/PinnaceCore/         Rust 核心的 Swift 包，由 Core/ffi/build-apple.sh 构建
Packages/PinnaceHostKit/      Mac 端在系统上做的事，不含界面
  Display/                    虚拟显示器、隐私屏幕、锁屏
  Capture/                    ScreenCaptureKit 采集、HEVC 和 AAC-ELD 编码、系统声音、预览
  Input/                      指针、按键、键盘布局
  Windows/                    列出 app 和窗口、把窗口挪到手机显示器、窗口服务器事件
  Accessibility/              焦点、焦点文本、菜单栏
  TouchBar/                   读取 app 的 Touch Bar
  System/                     日志，以及集中在一处的私有系统调用
Core/                         pinnace-core，协议的 Rust 实现：帧、消息、密钥、配对，以及各种承载方式
                              （基于流的 TLS、QUIC、ICE）；vendor/ 里是两个打过补丁的 crate，见 Core/Cargo.toml
Protocol/                     线上协议 v1：规范和共用的测试向量
Config/                       构建设置、Info.plist 和 entitlements；签名占位值
scripts/                      install.sh、package.sh、forget-displays.swift
```

依赖只有一个方向：app 使用这些包，`PinnaceHostKit` 使用 `PinnaceProtocol`，`PinnaceProtocol` 只依赖 Apple 的框架，
所以客户端可以只依赖它。

### 私有系统接口

Mac 端用到了几个 macOS 未公开的接口，因此不能沙盒化，也不能上架 Mac App Store。它们声明在
`Packages/PinnaceHostKit/Sources/CGVirtualDisplay` 和
`Packages/PinnaceHostKit/Sources/PinnaceHostKit/System/PrivateAPI.swift` 里，或在使用处按名字加载：

- `CGVirtualDisplay`（CoreGraphics），用于手机的显示器。
- SkyLight 的窗口通知、窗口查询和屏幕外窗口截取。
- `_AXUIElementGetWindow`，用于判断一个辅助功能元素属于哪个窗口。
- `TCCAccessPreflight` 和 `TCCAccessRequest`（TCC），用于录制音频权限。
- `DFRTouchBarSimulatorCreate`（DFRFoundation），让没有 Touch Bar 的 Mac 上的 app 也会构建 Touch Bar。

每块虚拟显示器都使用四个固定序列号之一。ColorSync 会为每个新序列号永久登记一个设备，残留几十个之后，app 切到前台时
会卡上好几秒；`sudo swift scripts/forget-displays.swift` 可以清掉其他工具留下的残留。

## 参与贡献

欢迎提交问题反馈、想法和 pull request。动手前请先读 [CONTRIBUTING.md](CONTRIBUTING.md)，简单来说：

- 较大的改动请先开一个 [issue](https://github.com/hiouttime/PinnaceHost/issues)，先就做法达成一致。
- 改线上协议要从 `Protocol/v1.md` 开始，并在同一个 pull request 里更新测试向量和两种实现。
- 提交前运行上面的测试。

## 贡献者

感谢每一位帮助打造 Pinnace Host 的人。

<a href="https://github.com/hiouttime/PinnaceHost/graphs/contributors">
  <img src="https://contrib.rocks/image?repo=hiouttime/PinnaceHost" alt="贡献者">
</a>

## 许可证

Apache License 2.0，见 [LICENSE](LICENSE)。`Core/vendor/` 下引入的 crate 保留各自的许可证。
