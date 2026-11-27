# 鸿蒙 Wi-Fi 重连与 P2P 交付验收说明

本文配套 `wifi-reconn-harmonyos-20261116-r6.zip`，指导客户在 Windows 上升级 App 和 Python 脚本，完成 Wi-Fi 重连及 P2P 自动控制验收。

## 1. 准备环境

| 项目 | 要求 |
| --- | --- |
| 手机 | HarmonyOS 5.0 / API12 及以上，支持 Wi-Fi 直连；开启开发者模式、USB 调试和 Wi-Fi |
| 电脑 | Windows、DevEco Studio、Python 3.9+、HDC |
| 工程 SDK | 编译／目标为 26.0.0 / API26，最低兼容为 5.0.0(12) |
| 签名 | 使用自己的开发者账号或签名材料；调试 Profile 覆盖目标手机 |
| 测试网络 | 已知可正常连接的 WPA2-PSK AP 和 WPA3-SAE AP，两项分别验收 |

解压源码包，本次使用以下内容：

```text
source/
├── harmonyos/                         鸿蒙 App 工程
└── tools/wifi_reconn_harmonyos.py      Wi-Fi 重连及 P2P 控制脚本
```

**从 r5 升级时，必须使用本包工程重新构建、签名并安装 App，同时更新 Python 脚本。** 按下一节完成配套升级后再运行。Wi-Fi 系统弹窗自动确认要求手机系统语言为中文。

## 2. 导入、签名并安装 App

1. 安装并启动 DevEco Studio，完成工具及 **26.0.0 SDK** 下载。
2. 将源码解压到英文路径，如 `D:\work\wifi-reconn`。点击 **Open** 或 **File → Open**，选择包内 **`source\harmonyos`**，无需先创建空工程。选中目录应包含 `AppScope`、`entry`、`build-profile.json5`、`hvigorfile.ts` 和 `oh-package.json5`。
3. 等待依赖下载和同步；缺少 SDK 时按提示安装，再点 **Sync Now**。保留编译／目标 SDK 为 `26.0.0`、最低兼容为 `5.0.0(12)`。
4. USB 连接手机并允许调试。进入 **File → Project Structure → Project → Signing Configs**，登录华为开发者账号并选择 **Automatically generate signature**；已有材料也可配置手动签名。包名为 `dev.wifi.reconn`，须与签名匹配。
5. 在工具栏选择 **`entry`** 和目标手机，点击 **Run ▶**。IDE 编译、安装后，手机应能打开 App，并显示“Wi-Fi 重连”和“P2P 扫描”两个页签。

工程类型为 **Application / Empty Ability / Phone / ArkTS / Stage**。生成的 HAP 位于 `harmonyos\entry\build\default\outputs\default`，Windows IDE 流程无需运行 `build-hap.sh`。

## 3. 连接电脑控制脚本

将 HDC 加入 PATH。在源码包的 `source/` 目录打开 **PowerShell**，检查 Python 和设备：

```powershell
python --version
hdc list targets
```

Python 应为 3.9 或更高版本。以下命令中的 `SERIAL` 均替换为目标手机的实际设备 ID，同一手机只运行一个控制脚本。HDC 不在 PATH 时，为 Python 命令增加 `--hdc 'HDC完整路径'`。

测试期间保持手机解锁、App 在前台。下面先验收 Wi-Fi，停止后再验收 P2P。

## 4. Wi-Fi 重连验收

启动测试 AP，将网络名称和密码替换到命令中，以每轮10秒持续重连：

```powershell
python -B tools/wifi_reconn_harmonyos.py --device SERIAL --ap 'AP_SSID' 'AP_PASSWORD' 10
```

默认使用 WPA/WPA2-PSK。完成 WPA2 验收后，换用 WPA3-SAE AP，执行同样的三轮检查：

```powershell
python -B tools/wifi_reconn_harmonyos.py --device SERIAL --security sae --ap 'AP_SSID' 'AP_PASSWORD' 10
```

脚本会唤起 App，并确认目标网络的系统弹窗。每轮到期删除本轮候选配置，随后开始下一轮；轮次时长允许1–300秒。

**操作与通过条件：**

1. 观察至少3个完整轮次。终端应出现 `phase running`，轮次持续增加；正常测试网络下，每轮应出现 `cycle N success`。
2. 在另一 PowerShell 窗口查看本次连接日志，确认各轮有 `addCandidateConfig：重建成功` 和 `removeCandidateConfig：删除完成`。候选 ID 不要求每轮改变。

```powershell
hdc -t SERIAL shell "hilog -x -T WifiReconn"
```

3. 在脚本窗口按 **Ctrl-C**，确认出现 `phase stopped` 和 `runtime cleanup stop confirmed`。再观察至少一个轮次时长，不应继续产生新轮次。

`timeout` / `error` 表示该次尝试未成功，应保留日志排查，不能计为连接通过。中途停止可能保留本轮候选配置，下次运行会先清理；停止回执表示任务停止，不表示手机已断开网络。

## 5. P2P 控制验收

P2P 用于 Wi-Fi 直连设备发现，无需填写 AP 名称或密码。先结束同一手机上的 Wi-Fi 重连脚本和原任务，在 PowerShell 中以5秒间隔运行：

```powershell
python -B tools/wifi_reconn_harmonyos.py --device SERIAL --p2p-interval 5
```

间隔允许1–3600秒，`--p2p-interval` 与 `--ap` 不能同时使用。脚本自动准备配置、等待就绪并启动；终端应依次出现 `phase ready`、`phase running`。准备过程会接管 App 并停止原任务。

**操作与通过条件：**

1. 在另一 PowerShell 窗口查看发现请求记录：

```powershell
hdc -t SERIAL shell "hilog -x -T P2pScan"
```

2. 按本次进程和时间范围，观察至少3条新的 `P2P 发现请求已提交，次数=N`，且没有对应的“发现请求失败”。这类日志不含 requestId。手机上的请求计数和最近请求状态可辅助查看，不能仅凭计数增加判定请求成功。
3. 在脚本窗口按 **Ctrl-C**，脚本会自动发送停止命令。确认出现 `phase stopped` 和 `runtime cleanup stop confirmed`；至少5秒后再次查询日志，不应有新的请求提交记录，也不应出现“停止发现失败”。若修改了间隔，应至少观察一个完整间隔。
4. 再次执行同一 Python 命令，应能重新进入 `running` 并提交发现请求；完成后再次按 Ctrl-C 停止。

保持脚本运行、App 在前台，不要直接关闭终端。切换 App 内页签不会停止任务；切后台或锁屏会停止，返回后需重新运行脚本。停止未确认时按下一节处理。

## 6. 停止异常与日志留存

不要直接关闭脚本窗口。若提示停止未确认，可在手机点击“停止命令任务并返回手机配置”，或执行：

```powershell
hdc -t SERIAL shell "aa start -b dev.wifi.reconn -a EntryAbility -m entry --ps action stop"
hdc -t SERIAL shell "hilog -x -T WifiReconnCmd"
```

确认本次 `phase=stopped`。脚本按 Ctrl-C 清理成功后也可能显示中断提示或非零退出码，应以停止回执及后续无新轮次／请求判定。停止回执可能使用新的请求标识。

每项测试完成后保留终端输出、手机截图及以下日志；只统计本次运行的时间和进程，避免使用历史记录。各验收项使用不同文件名或独立文件夹，避免覆盖前一项记录：

```powershell
hdc -t SERIAL shell "hilog -x -T WifiReconnCmd" > command-log.txt
hdc -t SERIAL shell "hilog -x -T WifiReconn" > wifi-log.txt
hdc -t SERIAL shell "hilog -x -T P2pScan" > p2p-log.txt
```

上述步骤验证重连、配置清理及 P2P 请求控制。若验收要求每轮新 WPA 握手或实际 P2P 空口效果，还需附对应的 AP 日志或抓包；请求受理和停止回执本身不能替代空口证据。

## 7. 验收记录

填写手机型号、系统完整版本、DevEco Studio版本、交付版本、设备ID、测试时间；记录中不填写Wi-Fi密码。WPA2 和 WPA3-SAE 均为正式验收项，未执行的项目记录为“未测试”。

| 验收项 | 通过条件 | 实际结果与记录文件 |
| --- | --- | --- |
| App 与脚本升级 | 本包 App 已构建安装，两个页签可打开，Python 脚本已同步更新 | 待验收 |
| WPA2 重连 | 3轮连接成功、候选删除完成，停止后不再产生新轮次 | 待验收 |
| WPA3-SAE 重连 | SAE网络完成相同的3轮检查 | 待验收 |
| P2P 发现请求 | 本次至少3条请求提交成功记录 | 待验收 |
| P2P 停止与重启 | 本次 `phase=stopped`、一个间隔内无新增请求，再次启动成功 | 待验收 |

## 8. 常见问题

| 现象 | 处理方式 |
| --- | --- |
| IDE不能识别工程 | 确认打开的是 `source\harmonyos`，而非 `entry` 或 ZIP 文件 |
| 设备未显示／未授权 | 检查USB连接、调试授权和HDC路径，重新查询设备ID |
| 安装或签名失败 | 核对包名、证书、Profile及目标设备；调试签名所需UDID可用 `hdc -t SERIAL shell "bm get --udid"` 查询 |
| 连接弹窗未确认／连接超时 | 核对中文系统、前台状态、目标网络及安全类型；必要时延长单轮时长后重试 |
| P2P不能启动 | 确认安装的是配套App，检查“P2P扫描”页的设备支持、Wi-Fi开关和权限状态，保存错误日志 |
