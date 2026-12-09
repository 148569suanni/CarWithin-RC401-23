# CarWithin · 赛科龙 RC401 适配版

> **本仓库是 [xmz28/CarWithin](https://github.com/xmz28/CarWithin) 的修改版**，在原项目基础上增加了**赛科龙 RC401（2023 款）TFT 仪表投屏**支持。
> 原项目及其全部代码版权归 xmz28 及 CarWithin 贡献者所有，本项目按 **AGPL-3.0** 分发，详见下方「许可与来源」。

---

## 这是什么

CarWithin 是一个在 Android 手机上运行的工具：它把手机本机的车联画面（小米 CarWith / OPPO Car+ / vivo Jovi InCar / 百度 CarLife+）投到摩托车或电动车的 TFT 仪表上。

原版已经支持春风、九号、极核、凯越、本田、无极等一批车型，但**没有赛科龙**。本版补上了 **赛科龙 RC401**。

## 适配车型

| 项目 | 说明 |
|---|---|
| 车型 | 赛科龙 RC401（2023 款） |
| 仪表 | 6.75 寸 TFT，走 EasyConn / Carbit 协议 |
| 手机投屏 App | 原车用「驾驶伴侣」（`net.easyconn.carman.neutral`） |
| 仪表上报画面 | 784 × 512 @ 24 fps |
| 连接方式 | **手机开热点（AP），仪表连手机**，不是手机连仪表 |

> 同平台的赛科龙 RT 系列（RT3 / RT150E）理论上协议相近，但**没有实车验证**，请按自己的车实测。

## 下载

从本仓库的 **Releases** 下载 APK 直接安装即可。

- 最低 Android 8.0
- 与原版 CarWithin 的 **applicationId 相同**（`com.xmz28.carwithin`），装了原版的会覆盖升级；想两个共存需自行改包名重编

## 使用步骤

1. 手机上打开**个人热点**，名称和密码按你仪表屏幕上提示的设（赛科龙一般是 `Zsxxxxx` / `88888888` 这种形式，**大小写要一致**，频段用 **2.4GHz**）
2. RC401 按 `MODE` 键切到**二维码 / 互联页**，等它连上你的热点
3. 打开 CarWithin →「当前输出」选 **赛科龙 RC401**
4. 进「输出设置」→ 打开 **使用当前 Wi-Fi 热点（AP）**
5. 回首页点 **启动本机 CarLife**（或先点「动态测试图」验证链路）
6. 仪表出画面后，手机可以锁屏放口袋里

## 本次相对原版改了什么

| 文件 | 改动 |
|---|---|
| `TailingConnection.java` | RC401 专属流程：`0x201d0 SWITCH_FRONT` 广播到**所有** 10922 控制通道（RC401 会开两条且只认其中一条）；媒体协商后 / 推流启动后各补发一次；**每 2 秒重新续租**，防止仪表在 120 帧（约 5 秒）后停止拉流 |
| `TailingConnection.java` | 10922 通道上主动维持 `0x70000000` 心跳，避免会话被判空闲 |
| `ProjectionService.kt` | 投屏期间持有 **Wi-Fi 锁 + WakeLock**，防止息屏/切后台断流 |
| `StreamProfile.java` | 新增 RC401 档位（784×512 / 24fps / 4 Mbps 档，默认全 I 帧兼容模式） |
| `InstrumentOutput.kt` / `MainActivity.kt` / `MirrorSession.java` | 车型入口、名称、输出路由 |
| `HotspotReceiver.java`（新增） | 热点/网络状态变化时触发重连 |
| `AndroidManifest.xml` | 增加 `WAKE_LOCK` 权限 |
| `build.gradle.kts` 等 | 版本号；Gradle 配置适配（`networkTimeout`、阿里云 Maven 镜像，方便国内构建） |

**没有**引入新的网络权限、没有上传任何数据、没有改动原项目的上传/统计逻辑。

## 已知限制

- 只在 **一台 2023 款 RC401** 上做过实车验证，其他年款、其他固件可能不一样
- 仪表对**画面分辨率/帧率**很挑，改分辨率前请先确认车能出图
- v11 是最早确认稳定的版本；后续 v12–v14 也实测可用，画质更高但需要仪表处于正常投屏状态
- 仪表停在「等待投屏」页时**完全黑屏无反应**，这时先退回重连，别急着改参数

## 版本历史（实车迭代）

| 版本 | 内容 | 结果 |
|---|---|---|
| v11 | 4.19 Mbps / 全 I 帧 / 784×512@24 | ✅ 首个确认稳定出图、可后台 |
| v12 | 关键帧间隔 1 秒（P 帧为主） | ✅ 可用，画质更好、带宽更低 |
| v13 | 8 Mbps 全 I 帧 | ✅ 可用（早期误判为黑屏，实为仪表状态残留） |
| v14 | 6 Mbps 全 I 帧 | ✅ 可用 |

## 许可与来源

- 本仓库代码源自 **[@xmz28/CarWithin](https://github.com/xmz28/CarWithin)**，原项目以 **AGPL-3.0-only** 发布
- 本修改版同样以 **AGPL-3.0** 发布，保留原 `LICENSE` 与 `THIRD_PARTY_NOTICES.txt`
- 修改内容即上表所列，欢迎对照原仓库 `git diff`
- 与原项目作者无隶属关系；原作者对本修改版的任何行为不承担责任

## 关于本适配

- 协议分析、代码实现与调试：**大肥鱼**
- 实车测试、版本验证与问题反馈：148569suanni

## 致谢

- [xmz28/CarWithin](https://github.com/xmz28/CarWithin) —— 整个项目的基础
- 原项目里 EasyConn / Carbit 协议实现、各车型适配的贡献者们
