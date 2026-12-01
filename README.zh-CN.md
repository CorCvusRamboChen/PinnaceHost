# Pinnace Host

[English](README.md) | 简体中文

[Pinnace](https://pinnace.app) 的 Mac 端。Pinnace 让 iPhone 远程控制 Mac。Pinnace Host 是一个菜单栏 app：它给配对的
iPhone 建一块独立的虚拟显示器，把这块屏幕串流到手机，再把手机上的触摸、键盘和指针操作传回 Mac。它还能把手机的摄像头
变成 Mac 上的一个摄像头。

这个仓库包括 Mac 端 app、线上协议（规范、共用测试向量、Swift 实现和 Rust 核心）以及摄像头扩展。iPhone app 不在这里。

## 环境要求

- Apple 芯片的 Mac，macOS 26 或更新。Rust 核心只编译 `aarch64-apple-darwin`。
- Xcode 27.2 或更新（Swift 6.2 工具链）。
- 用 [rustup](https://rustup.rs) 装的 Rust stable，加上核心要编的 Apple 目标：

  ```sh
  rustup target add aarch64-apple-darwin aarch64-apple-ios aarch64-apple-ios-sim
  ```

  要 iOS 目标，是因为同一个 `PinnaceCore` 包也给 iPhone app 用。

## 编译

app 通过 `PinnaceCore` 包链接 Rust 核心。这个包里的二进制和生成的 Swift 是编译产物，不在 git 里。新 checkout 第一次打开
Xcode 之前要先编一次，以后改了 `Core/` 也要重编：

```sh
Core/ffi/build-apple.sh            # release 版；传 debug 编调试版
```

然后打开 `PinnaceHost.xcodeproj`，或者用脚本：

```sh
scripts/install.sh                 # 编译，替换 /Applications/PinnaceHost.app 并打开
scripts/package.sh                 # Developer ID 签名并公证的 DMG，放在 .build/
```

两个脚本都会自己先跑 `Core/ffi/build-apple.sh`。`install.sh` 不改签名，所以屏幕录制和辅助功能权限装完不用重新授予。

如果 `xcode-select` 指向 Command Line Tools，Xcode 和 SwiftPM 命令前面要加上
`DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`，脚本里已经加了。

### 签名

`Config/PinnaceHost.xcconfig` 里只有占位值：没有 team、bundle id 前缀是 `com.example`、没有 entitlements、没有 Cloudflare
客户端。要用自己的 Apple team 签名，新建 `Config/Local.xcconfig`（已 gitignore）：

```
DEVELOPMENT_TEAM = ABCDE12345
PINNACE_BUNDLE_ID_PREFIX = com.yourname
PINNACE_HOST_ENTITLEMENTS = $(SRCROOT)/Config/Local.entitlements
```

`PINNACE_HOST_ENTITLEMENTS` 可以不填。不填也能运行，只是没有摄像头，也只信任在这台 Mac 上配对过的手机。可以放进去的
entitlements：

- `com.apple.developer.system-extension.install`：激活摄像头扩展（见下文）。
- 一个开了 CloudKit 的 iCloud 容器（`com.apple.developer.icloud-container-identifiers` 和
  `com.apple.developer.icloud-services`）：同一个 iCloud 账号下的设备不用配对就被信任。Mac 端从自己的签名里读出容器名，
  手机端要用同一个容器。

`PINNACE_CLOUDFLARE_CLIENT_ID` 打开经 Cloudflare 的远程连接，值是你自己 Cloudflare 账号下的一个 OAuth 客户端；这个客户端
需要哪些设置，写在 `Config/PinnaceHost.xcconfig` 里。

## 测试

```sh
(cd Packages/PinnaceProtocol && swift test)      # Swift 协议和 Cloudflare 客户端
(cd Core && cargo test)                          # Rust 核心，用同一份测试向量
```

## 权限

设置窗口第一次打开时会请求这几项：

- **辅助功能**：移动指针、打字、读菜单和 Touch Bar、摆放窗口。
- **屏幕录制**：串流手机那块屏幕、截取窗口预览。
- **音频录制**：把 Mac 的声音传到手机。没有公开 API 能请求这项权限，所以走 TCC 的私有调用，见
  `PinnaceHost/Permissions/HostPermissions.swift`。

## 摄像头扩展

`PinnaceCamera/` 是一个 Core Media I/O 摄像头扩展，作为系统扩展打包在 app 里。激活以后，FaceTime、Zoom 等所有用摄像头的
App 里都会出现 “Pinnace 摄像头”。Mac 端把手机摄像头的画面写进扩展的 sink 流；没有手机在发画面时，扩展显示一张占位图。

激活有几个条件：

- app 必须从 `/Applications` 运行。`scripts/install.sh` 会把它装到那里；从 DerivedData 直接运行的版本激活不了扩展。
- app 要有 `com.apple.developer.system-extension.install` entitlement，所以需要付费的 Apple Developer team，并且描述文件
  里带 System Extension 能力。`install.sh` 带了 `-allowProvisioningUpdates`，Xcode 会自动加上。
- 第一次激活时，macOS 会请你到系统设置（通用 > 登录项与扩展）里允许它。
- macOS 只会用不同版本号的扩展替换正在运行的扩展，所以 `install.sh` 每次编译都给一个新的 `CURRENT_PROJECT_VERSION`。
  被替换或删除的扩展可能要等 Mac 重启后才真正卸载。

`systemextensionsctl list` 能看到装了哪些扩展。扩展的日志在“控制台”里看，Xcode 里看不到。

## 协议

[`Protocol/v1.md`](Protocol/v1.md) 是手机和 Mac 之间的线上协议，以它为准：实现和规范不一致时，规范说了算。手机和 Mac
在 5988 端口上用 TLS 1.3 或 QUIC 通信，用设备密钥互相认证，控制消息用 CBOR 编码，和视频、音频、输入通道并行。

[`Protocol/vectors/v1.json`](Protocol/vectors/v1.json) 由 Swift 编码器生成
（`PINNACE_WRITE_VECTORS=1 swift test --filter vectorsFileIsWhatTheSwiftEncodersWrite`），Swift 包和 Rust 核心都会读回来
校验，两边不会悄悄走样。Rust 核心的说明见 [`Core/README.md`](Core/README.md)。

## 目录结构

```
PinnaceHost.xcodeproj         菜单栏 app 的工程
PinnaceHost/                  app 源码
  App/                        app 的场景：菜单栏面板和设置窗口
  Session/                    HostModel 管理会话；StageWindows、StagePointer、FrontAppFeed 负责手机那块屏幕上的事：
                              窗口、指针、菜单、Touch Bar、文本焦点
  Relay/                      5988 端口的监听，每台连上的手机一个 RelaySession
  Remote/                     经 Cloudflare 的远程连接
  Camera/                     激活摄像头扩展，把手机摄像头的画面喂给它
  Trust/                      哪些手机能连、配对、登录密码校验、本机名称和地址
  Permissions/                辅助功能、屏幕录制和音频录制权限的状态
  Views/                      菜单栏面板、配对和设置界面
PinnaceCamera/                摄像头扩展
Packages/PinnaceProtocol/     手机和 Mac 之间线上格式的 Swift 实现，带测试
  PinnaceProtocol/            传输、消息、配对、身份，以及消息携带的数据模型
  PinnaceCloudflare/          远程连接用到的 Cloudflare 账号、信箱和 TURN 凭据
Packages/PinnaceCore/         Rust 核心的 Swift 包，由 Core/ffi/build-apple.sh 生成
Packages/PinnaceHostKit/      Mac 端能力，不含界面
  Display/                    虚拟显示器、隐私屏、锁屏
  Capture/                    ScreenCaptureKit 采集、HEVC 和 AAC-ELD 编码、系统声音、预览
  Input/                      指针、按键、键盘布局
  Windows/                    列出 app 和窗口、把窗口移到手机那块屏幕、窗口服务器事件
  Accessibility/              焦点、焦点文本、菜单栏
  TouchBar/                   读取 app 的 Touch Bar
  System/                     日志，以及集中在一处的私有系统调用
Core/                         pinnace-core，协议的 Rust 实现：帧、消息、密钥、配对和各种载体（流上的 TLS、QUIC、ICE）；
                              vendor/ 里是两个打过补丁的 crate，见 Core/Cargo.toml
Protocol/                     线上协议 v1：规范和共用测试向量
Config/                       编译设置、Info.plist 和 entitlements；签名占位值
scripts/                      install.sh、package.sh、forget-displays.swift
```

依赖方向只有一条：app 用这些包，`PinnaceHostKit` 用 `PinnaceProtocol`，`PinnaceProtocol` 只用 Apple 的框架，所以客户端
可以只依赖它。

## 私有系统接口

Mac 端用到了几个 macOS 没有公开的接口，所以不能沙盒化，也不能上 Mac App Store。它们声明在
`Packages/PinnaceHostKit/Sources/CGVirtualDisplay` 和 `Packages/PinnaceHostKit/Sources/PinnaceHostKit/System/PrivateAPI.swift`
里，或者在用到的地方按名字加载：

- `CGVirtualDisplay`（CoreGraphics）：手机那块虚拟屏幕。
- SkyLight 的窗口通知、窗口查询和屏幕外窗口截取。
- `_AXUIElementGetWindow`：判断一个辅助功能元素属于哪个窗口。
- `TCCAccessPreflight` 和 `TCCAccessRequest`（TCC）：音频录制权限。
- `DFRTouchBarSimulatorCreate`（DFRFoundation）：让没有 Touch Bar 的 Mac 上的 app 也生成 Touch Bar。

每块虚拟显示器都用四个固定序列号之一。ColorSync 会给每个新序列号永久登记一台设备，残留几十个以后，app 切到前台时会卡上
好几秒；`sudo swift scripts/forget-displays.swift` 可以清掉其他工具留下的残留。

## 许可证

Apache License 2.0，见 [LICENSE](LICENSE)。`Core/vendor/` 下的第三方 crate 保留各自的许可证。
