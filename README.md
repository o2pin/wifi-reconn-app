# 鸿蒙 WLAN STA 重连验证工具

当前版本 **r8** 使用系统应用权限。鸿蒙脚本通过 HDC 控制手表自动添加、连接和断开指定热点，循环测试期间 WLAN 保持开启。

## 单热点 STA 循环的接口调用顺序

| 版本 | 每轮调用流程 |
| --- | --- |
| r7 普通版 | `addCandidateConfig(config)` 添加候选热点 → `connectToCandidateConfig(id)` 请求连接，系统弹窗时由脚本确认 → 观察目标 SSID → 本轮到期后用 `removeCandidateConfig(id)` 删除候选配置。 |
| r7 企业版 | 企业管理接口 `setWifiProfileSync(admin, profile)` 配置并请求连接 → 观察目标 SSID → 本轮到期时，若仍连接目标热点，调用 `disconnect()` 并检查断开状态。 |
| **r8 系统权限版** | `addDeviceConfig(config)` 添加或更新热点 → 用返回的 ID 调用 `connectToNetwork(id)` → 确认已连到目标 SSID，保持设定时间 → 复查仍连接目标后调用 `disconnect()` → 确认已断开，进入下一轮。 |

## Windows 下编译 r8 HAP

1. 在 PowerShell 中运行 `git clone https://github.com/o2pin/wifi-reconn-app.git`。
2. 打开 **DevEco Studio 5.0.0**，选择 **File → Open**，打开 `wifi-reconn-app\source\harmonyos-system`。使用与目标设备配套的 **HarmonyOS 5.0.0（API 12）系统 SDK**，等待工程同步完成。
3. 在 **File → Project Structure → Project → Signing Configs** 中，为包名 `dev.wifi.reconn.system` 配置目标设备认可的系统应用签名和 Profile。应用需要 `GET_WIFI_INFO`、`SET_WIFI_INFO`、`SET_WIFI_CONFIG` 和 `MANAGE_WIFI_CONNECTION` 权限。
4. 选择 **Build → Build Hap(s)/APP(s) → Build Hap(s)**。编译完成后，HAP 位于工程目录下的 `entry\build\default\outputs\default\`。

### 复用其他项目已配置的签名和构建工具

在原来能编译并签名系统 HAP 的 Windows 电脑上操作。以下路径均以新工程 `source\harmonyos-system` 为根目录。

1. 若原项目使用 DevEco 签名，打开其根目录的 `build-profile.json5`，按当前产品的 `signingConfig` 名称，在 `app.signingConfigs` 中找到对应条目。在新工程的 `build-profile.json5` 中添加 `app.signingConfigs` 数组，复制该条目（含 `keyAlias`、`storePassword`、`keyPassword` 和 `signAlg`），再把 `default` 产品的 `signingConfig` 设为同名。保留新工程的包名、API 12 配置和 `entry` 模块。
2. 核对签名文件路径。`storeFile` 指向密钥库（`.p12`），`certpath` 指向证书（`.cer`），`profile` 指向授权文件（`.p7b`）。同一台电脑可直接引用原目录，将相对路径改为对应的实际路径。需迁移文件时，按原目录结构复制，包括密钥库旁配套的 `material` 目录（如有）。Profile 须覆盖本工程包名 `dev.wifi.reconn.system` 和所需系统权限。若只覆盖原项目包名，请签名配置人员提供适用的 Profile。
3. 沿用原项目的 API 12 系统 SDK 路径。若原项目通过 `hvigorfile.ts` 加载自定义签名插件，把对应的插件调用、依赖声明（如 `hvigor/hvigor-config.json5` 中的 `dependencies`）和引用的脚本合并到新工程，再同步并编译。若使用独立的 Windows 签名脚本，先编译本工程，再将生成的 `wifi-system-reconnect-unsigned.hap` 交给原脚本签名。签名材料和含密码的配置仅保存在本机。
