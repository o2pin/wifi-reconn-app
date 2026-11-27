# 鸿蒙 WLAN STA 重连验证工具

现场测试团队希望在 WLAN 持续开启时，让终端断开并重新接入同一热点，以便保留连接异常发生时的系统状态。系统接口版按这一条件设计。

## 系统接口版

在 DevEco Studio 打开 [系统接口版工程](source/harmonyos-system)。使用与设备固件配套的系统 SDK 编译并签名安装，授予 `GET_WIFI_INFO`、`SET_WIFI_INFO`、`SET_WIFI_CONFIG` 和 `MANAGE_WIFI_CONNECTION`。工程使用系统接口 `addDeviceConfig(config)`、`connectToNetwork(id)` 和 `disconnect()`。[系统 SDK 接口定义](https://github.com/openharmony/interface_sdk-js/blob/OpenHarmony-5.0.0-Release/api/%40ohos.wifiManager.d.ts)

### 前台运行鸿蒙脚本

手表保持 WLAN 开启，电脑通过 USB HDC 连接手表。在仓库根目录运行以下命令，把 `SERIAL`、热点名和测试密码换成实际值。脚本会自动打开应用并启动循环，手表可以从未连接状态开始。

```sh
python wifi_reconn_harmonyos.py --device SERIAL --ssid "AP_SSID" --psk "AP_PASSWORD" --interval 5
```

默认使用 WPA2-PSK，WPA3-SAE 加 `--security sae`。首轮立即开始，每一轮都执行以下操作：

1. 把 SSID、密码和安全类型提交给系统，取得本轮返回的网络 ID。系统可能更新已有的同名配置。
2. 用这个 ID 连接，确认系统返回的已连接 SSID 与目标一致。
3. 保持连接 `--interval` 秒（默认 5，可设 1 至 300），复查仍在目标网络后断开。观察到已断开才进入下一轮。网络配置保留在系统中。

脚本收到启动回执后留在当前终端，显示每轮进度。按 **Ctrl+C** 即停止本次任务，终端显示“手表已确认停止本次任务”后退出。请使用同一版源码构建的 HAP 和仓库根目录的脚本，配套 HAP 支持按本次启动请求停止任务。

手表端的详细日志可用 `hdc -t SERIAL shell hilog -x -T WifiSystemSta` 查看。日志中的 `result=success` 表示本轮已观察到目标连接和随后断开。接口错误或等待超时会结束循环并记录阶段和错误码。应用转入后台也会停止后续操作。验收 WPA 握手时，可按轮次对照测试 AP 的抓包记录。

HDC 命令入口由系统校验调用方的 `ohos.permission.DUMP` 权限。目标固件需要允许调试 shell 启动该入口，并给系统签名的应用授予上述 WLAN 权限。[OpenHarmony 调试服务默认配置](https://github.com/openharmony/developtools_hdc/blob/OpenHarmony-v5.0.0-Release/src/daemon/etc/hdcd.cfg)

## 鸿蒙交付版本

| Git 引用 | 源码内容 |
| --- | --- |
| `r6` | 2026-11-16 鸿蒙交付包中的普通版工程、构建脚本和 HDC 控制脚本 |
| `r7` | 2026-11-26 交付包中的鸿蒙普通版、企业版、构建脚本和 HDC 控制脚本 |
| `main` | 在 r7 的基础上增加系统接口版 |

克隆后可用 `git switch --detach r6` 或 `git switch --detach r7` 查看对应版本，再用 `git switch main` 回到系统接口版。普通版和企业版的构建、安装及运行步骤见[鸿蒙使用说明](docs/20-harmonyos-delivery-acceptance.md)。
