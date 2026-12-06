# 春风 800MT-X（实验）适配记录

当前为实验性适配档位（基于 CarWithin iOS 1.0.10 / Android 1.0.10 基线），面向 **CFMOTO 800MT-X** 原厂 7 寸竖屏拉力 TFT 仪表（MotoPlay / EasyConn / PXC 协议），尚未完成真车验收。

## 档案与参数

| 项 | iOS | Android |
|---|---|---|
| 菜单 | 春风 → 春风 800MT-X（实验），保存编号 `61` | 春风 → 春风 800MT-X（实验），枚举 `CFMOTO_800MTX` |
| 传输类型 | `PxcConnection.Variant.cfmoto800MTX`（`discoversEasyConn = true`） | `StreamProfile.Transport.CFMOTO_800MTX_TCP`（`usesNamedAp = true`） |
| 默认画布 | `800×944` 竖屏、30 FPS、3.5 Mbit/s（H.264 Baseline） | `800×944` 竖屏、30 FPS、3.5 Mbit/s（H.264 Baseline） |
| 尺寸协商 | 接受竖屏最高 `1920`（总像素 `≤ 1920×1080`），按 16 像素对齐（例：`800×951 → 800×944`） | 接受竖屏最高 `1920`（总像素 `≤ 1920×1080`），按 16 像素对齐（例：`800×951 → 800×944`） |
| 控制通道 | `CLIENT_INFO` 声明 `supportFunction=128`、`supportSyncCorrectTime=false`（不声明触控）；响应 `0x10600`（时间同步，回显有效时间戳或兜底本机时间）、`0x10450`（时间查询）及 CFDL26 通知帧（`0x10780`/`0x103a0`/`0x10020`/`0x104a0` 等）自动回 `cmd+1` 空确认 | 同左 |
| 断线恢复 | 启用 3 分钟指数退避重连及视频重连看门狗 | 按现有 EasyConn/MirrorSession 链路运行 |

## 原厂仪表进入步骤（参考 800MT-X 使用说明书）

1. 停车并彻底退出官方 **CFMOTO / 春风** App。
2. 等待仪表开机自检动画结束，使用 **左手把菜单按键**（短按 `ENT` → 短按 `△/▽` 选择「手机互联」→ 短按 `ENT`）进入 MotoPlay 二维码界面。
3. **iPhone（iOS）**：选择「春风 800MT-X（实验）」，可在「输出设置 → 扫码仪表二维码（实验）」扫描仪表二维码填入 Wi-Fi 信息，随后在 iPhone 系统「设置 → 无线局域网」加入仪表 Wi-Fi 并启动 CarPlay。
4. **Android**：选择「春风 800MT-X（实验）」，按仪表实际连接方式使用 AP 热点或 WLAN 直连扫描（匹配 `CFMOTO-*` / `DIRECT-CFMOTO-*`），先测动态测试图再启动本机 CarLife。
5. 800MT-X 仪表不支持触控回传与 CarPlay 车把按键控制，交互在手机端或语音完成，音频走手机或头盔蓝牙。

## 待实车验收清单

- [ ] 核对 800MT-X 实车连接方式（标准热点 AP 还是 Wi-Fi Direct P2P，iPhone 能否直接加入热点）
- [ ] 记录 `CLIENT_INFO` 原始身份（`HUName`、`HUID`、`channel`、`version_name`）及 `CONFIG_CAPTURE` 上报的真实竖屏像素尺寸
- [ ] 验证首次出画、`0x10600` 仪表时间不跳变、导航持续刷新与画面比例
- [ ] 验证息屏/锁屏续投、熄火断连重连及与头盔蓝牙音频共存情况

## 参考依据

- 春风 800MT-X（CF800-11 / CF800-11A）原厂电子使用说明书
- [OpenCfMoto](https://github.com/zanderp/open-cfmoto) `Cfdl26PortraitProfile` 公开协议特征（`AGPL-3.0-or-later`）
