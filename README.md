# 鸿蒙 WLAN STA 重连验证工具

现场测试团队希望在 WLAN 持续开启时，让终端断开并重新接入同一热点，以便保留连接异常发生时的系统状态。系统接口版按这一条件设计。

## 系统接口版

在 DevEco Studio 打开 [source/harmonyos-system](source/harmonyos-system)。设备侧团队使用与目标固件配套的系统 SDK 编译，并为应用配置系统签名和 WLAN 管理权限。工程请求 `GET_WIFI_INFO`、`SET_WIFI_INFO` 和 `MANAGE_WIFI_CONNECTION`。系统 SDK 需包含 `@ohos.wifiManager` 的 `disconnect()` 和 `reconnect()` 声明。签名材料由设备侧团队本地管理。

1. 在手表系统 WLAN 设置中连上测试热点。应用以开始时已连接的 SSID 为本次测试目标。
2. 打开应用，设置间隔并点“开始”。默认 5 秒，可设为 1 至 300 秒。每轮到期后，应用调用 `disconnect()`，观察到已断开后调用 `reconnect()`，再读取实际连接的 SSID。整个循环保持 WLAN 开启。
3. 验收时逐轮核对断开状态和重新连接的 SSID。如果还需验证每轮发生了新的 WPA 握手，可在同一时段对照测试 AP 的抓包记录。

系统接口定义见 [OpenHarmony WLAN 系统 SDK](https://github.com/openharmony/interface_sdk-js/blob/OpenHarmony-5.0.0-Release/api/%40ohos.wifiManager.d.ts)。目标固件上的权限授予和重连结果以签名安装后的实测为准。

用电脑调试时，可先从 HDC 打开应用，在设备页面点“开始”。第二条命令读取各轮的阶段、结果和错误码。请将 `SERIAL` 换成目标设备的 HDC ID。

```sh
hdc -t SERIAL shell aa start -b dev.wifi.reconn.system -a EntryAbility
hdc -t SERIAL shell hilog -x -T WifiSystemSta
```

观察到断开后最多等待 30 秒回到原 SSID。接口报错、等待超时或连到其他 SSID 时，应用停止循环，保留最后一次状态。手动点“停止”或切到后台也会结束循环。

## 鸿蒙交付版本

| Git 引用 | 源码内容 |
| --- | --- |
| `r6` | 2026-11-16 鸿蒙交付包中的普通版工程、构建脚本和 HDC 控制脚本 |
| `r7` | 2026-11-26 交付包中的鸿蒙普通版、企业版、构建脚本和 HDC 控制脚本 |
| `main` | 在 r7 的基础上增加系统接口版 |

克隆后可用 `git switch --detach r6` 或 `git switch --detach r7` 查看对应版本，再用 `git switch main` 回到系统接口版。普通版和企业版的构建、安装及运行步骤见[鸿蒙使用说明](docs/20-harmonyos-delivery-acceptance.md)。
