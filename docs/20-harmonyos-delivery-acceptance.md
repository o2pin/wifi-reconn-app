# 鸿蒙 5.0 及以上｜Wi-Fi 重连与 P2P 扫描

手机装一次配套 App，电脑用同一个 Python 脚本选做两项测试：**STA** 让手机反复连接指定热点，**P2P** 让手机按间隔发起 Wi-Fi 直连设备发现。以下命令均在解压包根目录（含 `source` 文件夹）运行。Windows 示例用 PowerShell，Linux 将 `python` 换成 `python3`。

## 首次安装或升级

1. 在手机上开启 Wi-Fi 和 USB 调试，连接电脑，允许本机调试。普通版 STA 自动点击连接确认框时，请将手机系统语言设为中文。
2. 常规 STA 和 P2P 测试使用普通版。在 DevEco Studio 点 **Open**，打开包内的 **`source/harmonyos`**。按提示安装 HarmonyOS SDK 26.0.0 并完成工程同步。需要固定 STA MAC 时，改用 `source/harmonyos-enterprise`，签名及设备准备见下一节。
3. 进入 **File → Project Structure → Project → Signing Configs**，使用自己的开发者账号自动签名，或选择覆盖该手机的调试签名材料。在工具栏选择 **entry** 和目标手机，点击 **Run ▶** 编译、签名并安装 HAP。看到“Wi-Fi 重连”和“P2P 扫描”两个页签即完成安装。升级时同时换用本包的 App 工程和脚本。
4. 电脑准备 Python 3.9 或以上版本，将 HDC 加入 PATH。在 PowerShell 运行以下命令，记下目标手机显示的设备 ID，替换下文的 `SERIAL`。

```powershell
python --version
hdc list targets
```

### 用命令行检查能否编译

电脑安装含 SDK 26.0.0 的 HarmonyOS Command Line Tools，将其 `bin` 目录加入 PATH。从解压包根目录选一个工程，执行下面两行。要编译企业版，第一行改为 `cd source/harmonyos-enterprise`。在 Linux 和 PowerShell 中使用相同参数。

```powershell
cd source/harmonyos
hvigorw assembleHap --mode module -p product=default -p module=entry@default -p buildMode=debug --no-daemon
```

首次构建需完成工具依赖初始化。看到 `BUILD SUCCESSFUL` 后，在所选工程的 `entry/build/default/outputs/default/` 查看 HAP。未配置签名时会生成未签名 HAP；要安装到手机，请按上面的 DevEco Studio 签名步骤操作。编译后执行 `cd ../..` 回到解压包根目录，再运行下文的电脑脚本。

## 企业版 · 使用本机 WLAN MAC

企业版需要 HarmonyOS 5.0.3（API 15）或以上。包内的 **`source/harmonyos-enterprise` 是完整的辅助 App**，支持手机上单次连接、双热点切换、电脑单热点循环及 P2P 扫描。STA 在提交每个测试热点的 Wi-Fi 配置时选择设备 MAC。

1. 在 DevEco Studio 打开 `source/harmonyos-enterprise`。默认包名为 `dev.wifi.reconn`。若企业 Profile 使用其他包名，把该工程 `AppScope/app.json5` 和 `build-profile.json5` 中的 `bundleName` 都改为 Profile 绑定的名称。
2. 签名配置选用贵方获批的证书和 Profile，需覆盖同一应用的 **`ohos.permission.ENTERPRISE_MANAGE_WIFI`**（配置连接）和 **`ohos.permission.MANAGE_ENTERPRISE_WIFI_CONNECTION`**（轮末断开）。编译并安装至测试手机首用户（账户 ID 100）。默认包名与普通版相同；需要并排安装时，使用独立获批的包名。[企业 Wi-Fi 配置](https://developer.huawei.com/consumer/cn/doc/harmonyos-references/js-apis-enterprise-wifimanager/) · [连接和断开接口](https://developer.huawei.com/consumer/cn/doc/harmonyos-references/js-apis-wifimanager/)
3. 在专用测试机上激活该包的企业管理扩展。将下例的 `SERIAL` 和包名替换为实际值。单台手机只能激活一个超级设备管理应用，已纳管设备请使用贵方的管理流程。[华为 MDM 调试指南](https://developer.huawei.com/consumer/cn/doc/harmonyOS-guides/mdm-kit-guide/)

```powershell
hdc -t SERIAL shell edm enable-admin -n dev.wifi.reconn -a EnterpriseAdminAbility
```

4. 打开手机 WLAN，在「设置 → 关于手机 → 状态信息」查看本机 WLAN MAC。在辅助 App 的「Wi-Fi 重连 → 企业版 · 本机 WLAN MAC」填入并点「保存设备 MAC」。只需按手机保存一次，后续 UI 和 HDC 都复用该地址。[设备 MAC 查询说明](https://consumer.huawei.com/cn/support/content/zh-cn00754915/)
5. 单次验证可在手机里选择测试热点、填写密码并点「连接选中 Wi-Fi」。循环验证则使用下方 STA 命令；自定义包名时加上 `--bundle 实际包名`。终端的 `connecting` 表示系统收到连接请求，`success` 表示手机已连上目标 SSID。固定时长的单热点测试在轮末检查当前连接，断开仍在使用的目标热点并核对状态。企业网络配置会保留，手机仍有可能按系统策略自动重连。

**固定 MAC 验收**：先用企业版连接一次完成配置检查，记下得到的 STA MAC。让手机离开该热点，启动正式测试并再次连接。在测试 AP 上比对两次独立 Authentication 请求的发送地址，均应等于手机上保存的 WLAN MAC。WPA2-PSK 和 WPA3-SAE 使用相同的地址策略。

如出现 `201`，核对签名 Profile 的实际授权；`9200001` 表示当前包未成为设备管理员，`9200002` 表示管理员缺少对应管理能力。测试结束后，如需解除本应用的调试激活，可执行 `hdc -t SERIAL shell edm disable-admin -n 实际包名`。

## STA：反复连接一个热点

先启动测试热点，将命令中的名称和密码换成实际值。**按热点的加密方式选一条运行**。`--timeout 5` 表示每轮 5 秒，可设置 1–300 秒，默认 5 秒。

```powershell
# WPA2-PSK
python -B source/tools/wifi_reconn_harmonyos.py --device SERIAL --ssid 'AP_SSID' --psk 'AP_PASSWORD' --timeout 5

# WPA3-SAE
python -B source/tools/wifi_reconn_harmonyos.py --device SERIAL --security sae --ssid 'AP_SSID' --psk 'AP_PASSWORD' --timeout 5
```

脚本会打开手机 App。普通版会确认目标热点的系统弹窗，企业版通过企业接口提交连接。终端出现 `cycle N success` 表示第 N 轮观察到了目标连接。验收时分别在 WPA2 和 WPA3 热点上各观察 3 轮，记录成功、超时或错误。

## P2P：定时发现直连设备

按 **Ctrl+C** 结束正在运行的 STA 测试，再运行以下命令。P2P 无需热点名称和密码。`30` 为两次发现请求的间隔秒数，可设置 1–3600 秒。

```powershell
python -B source/tools/wifi_reconn_harmonyos.py --device SERIAL --p2p --timeout 30
```

看到 `phase running` 后，可在另一个 PowerShell 窗口查看本次发现请求。验收时核对至少 3 条新的“P2P 发现请求已提交”记录。实际发出的无线探测帧以抓包为准。

```powershell
hdc -t SERIAL shell "hilog -x -T P2pScan"
```

## 切回、出错和停止

- **切到其他 App**：保留电脑脚本运行。手机任务切后台时暂停；手动切回原 App 页面，STA 会按原热点重新连接，P2P 会继续定时发现。此方式适用于原 App 进程和页面仍在的情况。
- **某一轮出错**：记录该轮错误，到下个定时点继续。STA 若上一轮配置的写入或删除尚未确认，会先复查再连接。P2P 每个时点最多请求一次发现，两个时点之间由系统管理扫描状态。
- **主动结束**：在电脑按 **Ctrl+C**。运行中看到 `runtime cleanup stop confirmed` 表示手机已确认停止。暂停期间结束脚本后，再回到手机页面也不会自行续跑。如果提示停止未确认，可在手机上点“停止命令任务并返回手机配置”。
