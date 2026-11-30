# 凯越 450RR 曼岛Ⅱ：测试 IPA 与停车验收

本包为独立实验适配，已通过本机协议、真实转码链路和 iOS 编译检查，尚待原厂仪表验收。

## 交付内容

- 未签名 IPA：`build/kove450rr-delivery/CarWithin-1.0.6-KOVE450RR-test1-unsigned.ipa`。
- 包校验值及构建记录：同目录 `SHA256SUMS`、`build-manifest.json`。
- 源码分支：`codex/kove450rr-isle-of-man2`。
- [协议证据、实现与待验证项](凯越450RR曼岛II-协议分析与实现.md)。

测试包的 App 版本仍显示 **1.0.6（18）**，沿用上游版本字段；通过新增的“凯越 450RR 曼岛Ⅱ（实验）”预设、`KOVE450RR` 日志前缀和交付包 SHA-256 区分。它不是上游官方新版本。

编译使用 Xcode 27.2、iPhoneOS 27.2，Release arm64，最低 iOS 16.0；`CODE_SIGNING_ALLOWED=NO`、`CODE_SIGNING_REQUIRED=NO`。IPA 需要你按既有方式自行签名后安装。

源码本身不含配件认证资源。为保持与当前官方 1.0.6 的本机 CarPlay 条件一致，打包工具只从官方公开 IPA 复制三个已有运行资源到本地安装包，不改源码中的身份逻辑，不读取用户 Keychain，不申请、修改或撤销 Apple 开发者证书，也不上传这些资源。官方 IPA 的 SHA-256 固定为：

```text
3a8c11b4d414301d1ee94e2e6562d7adb0791adc3ac5d749a430ab315299a555
```

资源来源：[项目 v1.0.6 Release](https://github.com/xmz28/CarWithin/releases/tag/v1.0.6)；用途与源码/安装包资源差异见仓库 [SOURCE-BUILD.md](../SOURCE-BUILD.md)。配件认证身份与 IPA 的 Apple 开发者签名是两个不同环节。

## 安装前

1. 保留目前可以运行的 1.0.6 安装包和自己的签名方式，便于恢复。
2. 按上游升级说明，重签时沿用当前安装版本的**最终 Bundle ID 与兼容签名身份**；不要先卸载旧版来覆盖测试。源码公共 Bundle ID 为 `com.hanlinzhou.SameDeviceCarPlayPoC`，签名工具可能会重写它，应以你目前已安装的最终值为准。
3. 安装后先确认本机 CarPlay 仍可运行，再测试仪表。如果本机提示缺少 MFi 身份或签名权限异常，先导出日志；此时尚未验证到仪表协议，不通过撤销证书解决。
4. 车辆停稳、停车测试，不骑行调试。不进入 OTA 页面，不更改仪表固件。

## 首次投屏

1. 停止凯越官方 App 的投屏并退出其连接，避免占用仪表端口。本次失败抓包显示，旧投屏会话未结束时新连接曾遭拒绝。
2. iPhone 加入仪表 Wi-Fi，在仪表打开互联/投屏页面。
3. CarWithin 输出车型选 **“凯越 450RR 曼岛Ⅱ（实验）”**，不要使用原来的“凯越仪表（实验）”JPEG 预设。
4. 仪表 IP 填 `192.168.13.1`，画面端口 `11111`，控制端口 `11113`。手机 IP 应由当前 Wi-Fi 分配，无需强制改为抓包中的末尾 `.21`。
5. 启动 CarPlay。先看静态页面约 30 秒，再在手机上切换页面、播放动画、切换横竖屏，观察画面比例、黑边、颜色、文字清晰度和延迟。
6. 导出这次独立诊断日志，记录车型、仪表版本、iOS 版本，以及是否看见仪表画面。不要把旧会话日志当作本次结果。

预期日志顺序（端口重试和控制事件顺序可能不同）：

```text
KOVE450RR control connected
KOVE450RR video connected
KOVE450RR start 0x04 source=352x640 ...
KOVE450RR OK hex=4F 4B 80 02 60 01 80 02 60 01 1E D0 07 ... rawTail=2000 ...
KOVE450RR selected H264 Main@3.0 640x352 ...
KOVE450RR sent AU=1 ... nals=[7, 8, ... 5] ...
KOVE450RR periodic 0x06 source=640x352 count=1
```

`sent` 仅证明本机完成 TCP 写入，不证明仪表已经解码/显示。验收以实际看到画面为准；不会因收到 OK 就宣称投屏成功。

## 稳定性与恢复

| 项目 | 操作 | 记录重点 |
|---|---|---|
| 持续显示 | 停车前台运行 5–10 分钟 | 是否花屏/停帧、手机温度、平均 FPS、日志中的异常通道 |
| 关键帧恢复 | 切换多个页面和横竖屏 | 是否出现长期重影，约每秒的恢复点是否有效 |
| 正常停止 | App 内停止，再启动，重复三次 | 能否及时退出并重新连通，官方 App 是否可以重新连接 |
| 仪表退出 | 仪表返回互联首页 | 是否收到 EOF/错误，停止按钮是否仍可退出 |
| Wi-Fi 断开 | 手机临时离开仪表 Wi-Fi，再恢复 | 异常检测及手动重连是否有效 |

3 s 是单次阻塞写入的超时，不是所有断网场景的检测上限。没有应用 ACK 的协议需要依赖 TCP 错误、发送背压或主动停止；网络黑洞的检测延迟仍需实测。新模式不自动反复重连，避免与官方客户端争用连接。

## 失败时如何分流

- **TCP 拒绝/超时：** 先确认官方 App 已断开、仪表在互联页、IP/端口一致；不要从这些错误推断编码不兼容。
- **OK 与指纹不符：** 保存 13 字节 OK 日志。实现会拒绝未覆盖参数，不自动放宽尺寸或末尾字段。
- **本机 CarPlay 正常，有 sent 日志但仪表黑屏：** 首先复核 0x04/0x06 源画布参数及官方控制消息是否必要；不能直接改回 JPEG、改用参考 checksum 或重放整段官方控制流。
- **有画面但性能差：** 记录 iPhone 型号、温度、实际 FPS、是否静态页面。再单独调整本地编码目标，不能把 rawTail=2000 当成已证明的固定码率要求。

仍待实车确认的实现选择包括：源画布尺寸替换、控制消息只读、更频繁 SPS/PPS、单调时钟原点及本地编码目标；详见协议报告。

## 必要时补充 RVI 捕获

仅在本机进行。用 USB 连接并信任 iPhone，Finder 查看设备 UDID；Xcode 已安装，不需要更改签名证书。可参考 [Apple RVI 指南](https://developer.apple.com/documentation/network/recording-a-packet-trace)。

```bash
# 将占位内容替换为你自己的设备 UDID；不要将实际值发到公开渠道。
rvictl -s '<iPhone-UDID>'

# 以 rvictl 实际返回的接口名替换 rvi0。首次只捕获投屏两个端口。
sudo tcpdump -i rvi0 -n -s 0 -U -w ~/Desktop/KOVE450RR/03-kove-test1.pcap \
  'host 192.168.13.1 and tcp and (port 11111 or port 11113)'

# 捕获结束按 Ctrl-C，再移除远程接口。
rvictl -x '<iPhone-UDID>'
```

如终端找不到 `rvictl`，检查 `/Library/Apple/usr/bin/rvictl`。官方 App 与 CarWithin 分两份新文件录制；每份从建立连接前开始，包含至少 30 秒视频以及主动停止后的 5 秒。保持另一 App 已完全结束投屏。

要进一步辨明 2000：只有官方 App 本身提供质量/帧率档位时，逐档单独捕获 OK 与媒体流，比较末尾字段及码流变化；不通过 OTA 或车辆控制试探。若无可调档位，需要厂商协议/SDK 字段定义，单个不变值无法唯一确定语义。

捕获可能包含画面、位置或身份信息，留在本机分析。优先提供诊断日志、能力字节和计数摘要；不要上传原视频、完整控制 JSON 或签名私钥。

## 本地复现

```bash
cd CarWithin
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
bash Tools/test_kove450rr.sh
bash Tools/test_kove450rr_media.sh
bash Tools/test_motorcycle.sh
bash Tools/test.sh

python3 Tools/generate_project.py
xcodebuild -project TDSCarKit.xcodeproj -scheme TDSCarKit \
  -configuration Release -sdk iphoneos -destination 'generic/platform=iOS' \
  -derivedDataPath build/kove450rr CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build

# 参数为本机已下载且校验匹配的官方 v1.0.6 IPA；输出目录应为空。
python3 Tools/package_kove450rr.py \
  --upstream-ipa analysis/kove450rr-20261130/CarWithin-1.0.6-upstream.ipa
```

协议测试只连接 127.0.0.1 模拟仪表。若运行环境限制回环网络或 Xcode 编译插件，应在允许这些本地操作的终端执行；权限错误不能当作协议测试失败。
