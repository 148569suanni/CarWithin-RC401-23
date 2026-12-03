# 豪爵 UFR150 VVL 适配记录（实验）

实测车型：2025 款 UFR150 VVL，5 寸 TFT 仪表，EasyConn/PXC 方案（与本大洲本田 NS150GX 同源）。
本记录只写结论与必要的协议细节；调试过程的版本对照不保留在仓库里。

## 状态

| 项 | 结论 |
|---|---|
| CarPlay 投屏 | 可用，800×384 H.264 @30，4 Mbit/s |
| 媒体 102 声道 | 本机同机 CarPlay 场景不可用，已停止适配，见下文 |
| 车把按键 | 仪表不通过 PXC 转发，已停止 |
| CarPlay 音频能力 | 关闭（与 NS150GX 档一致）：不协商 100/101/102，导航声由 iPhone 自己出 |

## UFR 参数

| 项 | 值 |
|---|---|
| 菜单项 | 豪爵 UFR150 VVL（实验），`rawValue = 49`，接在已持久化的 48 之后 |
| PXC 变体 | `PxcConnection.Variant.ufr150` |
| 探测/身份包名 | `com.steelmate.hjcnmoto` |
| 画面 | 800×384 @30，4 Mbit/s（以 `configCapture` 协商为准） |
| 帧调度 | 逐帧拉取即回帧，无新帧时回 4 字节空包 |
| 首次重连 | 输出失败后 1.5 / 3 / 5 秒退避，累计 180 秒放弃 |

## 协议修复

1. **通用应答**：SN 校验后仪表会先发 `0x107a0`、`0x10630`，要先回一个 `cmd+1` 空确认才会发
   `0x0010` 媒体配置。由车型显式开启 `acksUnknownCommands`，默认关闭——否则会改变春风等
   已验证车型的应答集合。
2. **包名**：`PxcProfile.packageOverride`，UFR 用 `com.steelmate.hjcnmoto`。
3. **帧调度**：UFR 由仪表逐帧拉取驱动，`respondsToEveryPull` + `waivesPullDelay` 让每次拉取
   立刻拿到当前最新帧，不再按 30 fps 墙钟节流；解码侧只保留最新帧（与上游 `CfmotoOutput`
   一致），积压时直接换帧，不清空整个队列、也不重新请求 IDR——那会退化成关键帧风暴。

## 为什么媒体 102 不可用

本机 CarPlay 的同机接收模式下，音频只能二选一：

| 会话类别 | 102 媒体流 | 物理扬声器 |
|---|---|---|
| `.playback` | 可维持（路由到虚拟 CarAudio） | 无声 |
| `.playAndRecord` + speaker | 被 iOS 立即拆除 | 有声 |

实测四组组合（playback 开关 × 是否禁语音识别麦克风）都验证了这个二分：要么 102 活但没声音，
要么有声音但 102 秒拆。没有第三条路由，因此媒体声道分离、媒体滑杆、duck 在本机场景不成立，
相关实验开关与角色代码已移除。

## 为什么不做车把按键

回显 `supportFunction=2` 后按上/下/右/左，PXC 控制通道仍没有任何 `0x0003xxxx` 帧——仪表把车把
键留在本地，不通过 PXC 暴露给手机。没有官方 App 的抓包与协议文档时无法接管。

## 编译与测试

```sh
xcodebuild -project TDSCarKit.xcodeproj -target TDSCarKit \
  -configuration Release -sdk iphoneos \
  SYMROOT=$PWD/.build/ios-rel OBJROOT=$PWD/.build/ios-rel/obj \
  SUPPORTED_PLATFORMS=iphoneos ARCHS=arm64 ONLY_ACTIVE_ARCH=NO \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" build
```

本机测试包用 `PlistBuddy` 改包内 `Info.plist` 的版本号后打成 IPA，便于在真机上区分新旧构建；
仓库的 `App/Info.plist` 不跟随改动，版本号由维护者在发布时决定。

`App/BundledIdentity/` 里的身份文件不进仓库（`*.x963` 已被 `.gitignore` 忽略），
`Tools/generate_project.py` 会把该目录下的文件当资源打进 bundle，所以公开仓库里不应出现该目录。
`App/TDSCarKit.entitlements` 含受限能力 `com.apple.developer.networking.wifi-info`，个人免费
账号的描述文件不具备该能力，签名需使用开通了该 Capability 的 Team。
