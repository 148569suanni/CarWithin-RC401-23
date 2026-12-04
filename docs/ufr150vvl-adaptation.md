# 豪爵 UFR150 VVL 适配记录（实验）

最后更新：2026-12-02 · 基线：上游 1.0.7 (19) + UFR 改动

仓库版本号保持上游 `1.0.7 (19)`；本地测试包的 `1.0.7 (20)` 只在打包时注入，
不写入 `App/Info.plist`，避免功能补丁替维护者决定发布版本。

## 状态

- CarPlay 投屏：可用（800×384 H.264，PXC EasyConn）。
- 导航 101 声道：可用。
- 媒体 102 声道：**本机同机 CarPlay 场景不可用，已停止继续适配**。
- 车把按键：**仪表不通过 PXC 转发，已停止**。

## UFR 参数

| 项 | 值 |
|---|---|
| 菜单 | 豪爵 UFR150 VVL（实验），`rawValue` 追加在末尾 |
| PXC 变体 | `.standard`（TailingIdentity / RSA2048） |
| 探测/身份包名 | `com.steelmate.hjcnmoto` |
| 画面 | 800×384 @30 FPS / 4 Mbit/s（以 `configCapture` 协商为准） |
| 音频能力 | 强制开启（`audioRequiredForInstrument`） |
| 声音输出 | 由 iPhone 输出 |

## 边界整理

- `PxcProfile` / `PxcVideoOutput` 为通用 EasyConn/PXC 类型；
- 春风 5 寸/6.2 寸预设移到 `CfmotoPresets`；
- UFR 不再修改“Cfmoto”命名类型，只通过 `MotorcycleProfile.pxcProfile` 提供参数。

## 已合入的协议修复

1. **PXC 通用应答**：SN 校验后 UFR 会发 `0x107a0`、`0x10630`；现在对非 NS150LA 的
   未知偶数命令回 `cmd+1` 空确认，仪表才会发 `0x0010` 媒体配置。
2. **包名**：`CfmotoProfile.clientPackage`，UFR 使用 `com.steelmate.hjcnmoto`。
3. **视频帧按序队列**：不再只保留最新一帧；最多缓存 6 帧，积压时清空并请求关键帧，
   避免 P 帧参考链断裂导致花屏；关键帧由 `H264Encoder` 自动拼 SPS/PPS。
4. **共享音频输出**：100/101/102 共用一套 `AVAudioEngine`/mixer/路由，避免每个流
   各自决定 session/route。CarPlay 的 `duckAudio` / `unduckAudio` 目前不处理。

## 媒体 102 为什么不可用

实测四组组合（playback / 禁 speechRecognition 麦克风）：

| playback | 禁语音麦克风 | 102 | 声音 |
|---|---|---|---|
| 关 | 关 | 秒拆 | 无 |
| 开 | 关 | 只有 1 个包 | 无 |
| 关 | 开 | 秒拆 | 无 |
| 开 | 开 | 持续收包 | 无，物理音量也无效 |

最后一组 102 能活，但路由是 `CarAudio`（本机 CarPlay 的虚拟路由），物理扬声器无声；
而 `.playAndRecord` + speaker 能让物理扬声器出声，却会被 iOS 秒拆 102。没有第三条
路由可选，因此**媒体声道分离、媒体滑杆、duck 在本机场景无法成立**。实验开关和
duck/角色代码均已移除。

## 车把按键为什么不做

回显 `supportFunction=2` 后按上/下/右/左，PXC 控制通道仍没有任何 `0x0003xxxx` 帧；
仪表把车把键留在本地，不通过 PXC 暴露给手机。没有官方 App 抓包/协议时无法接管。

## 测试包

- `.build/dist/CarWithin-1.0.7-UFR-test-unsigned.ipa`（本地测试包，不提交仓库）
- arm64，Xcode 26.3 / iOS SDK 26.2
- SHA-256：`bee781a0f3b6fbfc1ac91f85a4d813bb05bf0f14c05be16603bcb761c5015b03`
- 工程不引用 `App/BundledIdentity/*`；本地打包时把 `certificate.p7b` / `leaf.cer` / `private.x963` 拷进 `.app`，再压缩成 IPA。
- 版本号在打包时注入，仓库保持 `1.0.7 (19)`；测试包沿用 `1.0.7`，只把构建号加一，
  避免和正式版混淆：
  `/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString 1.0.7" -c "Set :CFBundleVersion 20" Payload/TDSCarKit.app/Info.plist`
- 包内已含三项身份文件；源码保持干净，公开仓库不包含私钥。
- 未签名；用现有签名工具签。

## 本地隔离候选

车型档位使用保存编号 46，保留 35–44 供已有的十个实验档使用。豪爵专用的 PXC 应答和画面队列随档位启用。此候选沿用主线音频路由与其他 PXC 档位行为，作者实车结果针对原 PR 版本。
