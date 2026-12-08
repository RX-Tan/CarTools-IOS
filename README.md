# CarTools iOS 版（0.01）

车机调试工具的 iOS 移植版。功能与安卓版对齐：直连车机的 adbd（TCP 5555），
手机开热点、车机当客户端，本 App 通过 IPv6 地址连上去执行 shell 命令、装 APK。

Bundle ID：`com.rxtan.cartools`，版本 `0.01`（build 1）。

## 为什么仓库里没有 ipa

ipa 必须由 macOS + Xcode 编译产出，本机没有这些工具链，所以这里交付的是**完整
Xcode 工程源码 + GitHub Actions 工作流**，由 GitHub 的 macOS 机器编译出**未签名
ipa**，你再用自己的证书重签安装。

## 三步出 ipa

1. 把整个 `ios` 文件夹当成仓库根，推到 GitHub（注意 `.github` 必须跟着上传，
   它不在 `.gitignore` 里就会被 Actions 识别）。
2. 打开仓库的 **Actions → Build unsigned ipa → Run workflow**。
3. 跑完在本次运行的 **Artifacts** 里下载 `CarTools-unsigned-ipa`，解压得到
   `CarTools-unsigned.ipa`。

命令行等价操作（本机也能跑，只要有 Xcode）：

```
brew install xcodegen
xcodegen generate
xcodebuild -project CarTools.xcodeproj -scheme CarTools -configuration Release \
  -sdk iphoneos -derivedDataPath build \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" build
mkdir -p Payload && cp -R build/Build/Products/Release-iphoneos/CarTools.app Payload/
zip -qr CarTools-unsigned.ipa Payload
```

## 用爱思装到 iPhone

1. 手机连电脑，爱思助手识别设备。
2. 打开 ipa 时爱思会提示签名：选 **Apple ID 签名**（免费账号够用，有效期 7 天），
   或你自己的开发者证书。
3. 签名完成后安装。
4. 首次打开如果提示「不受信任的开发者」，去 **设置 → 通用 → VPN 与设备管理**
   信任对应描述文件。

免费签名账号的限制：7 天过期需重签，最多同时 3 个 App，Bundle ID 需要唯一
（本工程用的是 `com.rxtan.cartools`，如果和你已有的冲突，改 `project.yml`
里的 `PRODUCT_BUNDLE_IDENTIFIER` 即可）。

## 首次打开会弹的权限

- **本地网络**：连车机必需，必须点「允许」。误点拒绝后去
  **设置 → CarTools → 本地网络** 重新打开。
- **相机**：只在「拍照识别 IPv6」时请求。

## 功能对照

| 功能 | 说明 |
| --- | --- |
| 连接车机 | 用上次成功的地址重连，自动补 `fe80::` 的网卡 scope |
| 开启车机 ADB 开关 | 预设命令 `setprop persist.service.adb.button.visible ON`，写完回读校验，没生效会明确报失败 |
| 拍照识别 IPv6 | Vision 识别车机屏幕，一次提取多条地址（fe80 优先，再 2408 开头公网），逐条试连，只记住连上的那条 |
| 手动指令 | 在车机 shell 执行任意命令，输出打到日志区 |
| 手动地址 | 手输地址/端口，会记住下次预填 |
| 安装应用到车机 | 从「文件」里自己挑 apk，推到 `/data/local/tmp` 再 `pm install -r` |
| 运行日志 | 可复制全部、可一键清空 |

## 已知限制（和安卓版同源）

- iOS **无法枚举热点客户端**，自动发现做不到，只能拍照识别或手输地址。
- 只实现 ADB **明文 5555**。Android 11 的「无线调试」走 TLS + 配对码，本 App 不支持，
  需要车机侧是普通的 `adb tcpip 5555` 式 adbd。
- 首次连接车机会弹 RSA 授权框，必须点「允许」，这是 adb 协议强制行为。
- iOS 后台不允许长连接，切到后台连接会断，回来需重连。
- 免费 Apple ID 签名的 App 7 天失效。

## 目录

```
ios/
├── project.yml                       XcodeGen 工程定义
├── .github/workflows/build-ipa.yml   CI：编译 + 打包未签名 ipa
└── CarTools/
    ├── Resources/                    Info.plist、AppIcon
    └── Sources/
        ├── CarToolsApp.swift         App 入口
        ├── ADB/                      协议层（CNXN/AUTH/OPEN/WRTE/CLSE、sync）
        ├── OCR/                      Vision 文字识别 + IPv6 提取
        ├── Model/                    业务编排（连接、装包、接口扫描）
        └── UI/                       SwiftUI 主界面 + 相机
```

## 版本规则

- `MARKETING_VERSION` 首版 0.01，每次改动 +0.01。
- `CURRENT_PROJECT_VERSION` 递增 build 号。
