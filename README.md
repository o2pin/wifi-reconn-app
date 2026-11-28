# 鸿蒙 WLAN STA 重连验证工具

当前版本 **r8** 使用系统应用权限。鸿蒙脚本通过 HDC 控制手表自动添加、连接和断开指定热点，循环测试期间 WLAN 保持开启。

## 单热点 STA 循环的接口调用顺序

| 版本 | 每轮调用流程 |
| --- | --- |
| r7 普通版 | `addCandidateConfig(config)` 添加候选热点 → `connectToCandidateConfig(id)` 请求连接，系统弹窗时由脚本确认 → 观察目标 SSID → 本轮到期后用 `removeCandidateConfig(id)` 删除候选配置。 |
| r7 企业版 | 企业管理接口 `setWifiProfileSync(admin, profile)` 配置并请求连接 → 观察目标 SSID → 本轮到期时，若仍连接目标热点，调用 `disconnect()` 并检查断开状态。 |
| **r8 系统权限版** | `addDeviceConfig(config)` 添加或更新热点 → 用返回的 ID 调用 `connectToNetwork(id)` → 确认已连到目标 SSID，保持设定时间 → 复查仍连接目标后调用 `disconnect()` → 确认已断开，进入下一轮。 |

## Windows 下编译 r8 HAP

1. 在 PowerShell 中运行 `git clone --branch r8 https://github.com/o2pin/wifi-reconn-app.git`。
2. 打开 **DevEco Studio 5.0.0**，选择 **File → Open**，打开 `wifi-reconn-app\source\harmonyos-system`。使用与目标设备配套的 **HarmonyOS 5.0.0（API 12）系统 SDK**，等待工程同步完成。
3. 在 **File → Project Structure → Project → Signing Configs** 中，为包名 `dev.wifi.reconn.system` 配置目标设备认可的系统应用签名和 Profile。应用需要 `GET_WIFI_INFO`、`SET_WIFI_INFO`、`SET_WIFI_CONFIG` 和 `MANAGE_WIFI_CONNECTION` 权限。
4. 选择 **Build → Build Hap(s)/APP(s) → Build Hap(s)**。编译完成后，HAP 位于工程目录下的 `entry\build\default\outputs\default\`。
