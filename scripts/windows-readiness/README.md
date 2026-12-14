# Windows 离线验收工具

这是供内部真机验证的独立程序。它使用仓库已有的 Windows x64 SDK、离线依赖、官方归档和已校验的直连组件。无需运行安装程序或启动任何服务。

在仓库根目录执行以下命令构建。

```sh
python3 -I scripts/windows-readiness/build.py
```

输出为 `local/validation-1.0.1/next/DeskRemote-Readiness-Diagnostics.exe`。将构建时打印的 SHA-256 与目标机器文件的 `Get-FileHash` 结果比对。仅在受信任且 Windows 策略允许的测试环境，以普通用户运行。遇到系统拦截即停止，保留错误码。

双击可查看组件和布局检查。点击「验证 Sunshine 启动」才会运行帮助命令。在 PowerShell 也可以用管道接收报告。

```powershell
Get-FileHash .\DeskRemote-Readiness-Diagnostics.exe
& .\DeskRemote-Readiness-Diagnostics.exe --report | Out-String
& .\DeskRemote-Readiness-Diagnostics.exe --report --prepare-only | Out-String
& .\DeskRemote-Readiness-Diagnostics.exe --report --launch-help | Out-String
```

- 程序仅检查标准安装目录、两项 Desk Remote 服务的注册信息和企业安装标志。服务登记不代表服务正在运行。安装清单一致只表示磁盘内容与本机清单匹配。官方归档和项目内直连构建另行比对。正式签名后的组网程序可能与这里的测试构建摘要不同。
- 只把已锁定的 Sunshine lite 归档中主程序和 zlib1.dll 交给系统。没有这两个文件时，从同一归档展开到独立临时目录，完成后清理。已安装副本不匹配或系统拒绝时停止。Sunshine 的 `--help` 在解析配置和启动日志、网络及采集前返回。帮助命令通过仅表明当前路径、权限和系统策略允许这份程序启动。临时路径的结果不能替代安装路径实测。
- 离线验签的返回值为零代表当前 Windows 本地信任策略通过。上游 Sunshine 的 PE 证书表已知越界，即使帮助命令正常，也不能标记为已验签。此工具不联网查询证书吊销情况。
- 只提取生产窗口的控件、样式、布局及缩放代码构建禁用交互的测试窗体，在当前屏幕缩放下测量初始窗口和最小窗口。使用合成数据分别检查绑定前和绑定后。逐层滚动到目标控件，再用控件自身的屏幕矩形检查各级可见区域。发生裁切时，`[LAYOUT]` 列出窗口尺寸、绑定状态、控件、位置、可视区域和内容尺寸，可用于区分绑定按钮和登记链接。高于视口的卡片本身不构成失败。建议在 125% 和 150% 缩放下复测。控件边界检查无法判断实际字形裁切、视觉层次或交互可用性。
- 命令行返回码 0 表示所请求的检查已完成，1 表示检查或准备异常且未启动，2 表示启动或帮助命令未通过，3 表示准备或帮助命令成功但清理不完整，64 表示参数有误。组件不匹配、布局告警及离线签名状态须逐项查看。工具不会记录账号、IP、用户路径、密钥或子进程原始输出。

## 自动核对 EXE 安装清单

单独使用 `--verify-install` 可在不打开窗口、不启动 Sunshine、不查询服务的情况下核验安装文件。在 PowerShell 通过管道等待 GUI 程序退出，并读取退出码。

```powershell
& .\DeskRemote-Readiness-Diagnostics.exe --verify-install | Out-String
$result = $LASTEXITCODE
if ($result -ne 0) { throw "Desk Remote 安装核验失败，退出码 $result" }
```

返回 0 表示检查器所需组件均列入清单，且清单内每个文件的 SHA-256 都匹配。返回 4 表示缺少主程序，5 表示缺少 EXE 安装清单（包括仅有 MSI 的情况），6 表示清单缺项、文件缺失或摘要不同，1 表示读取、解析或路径检查失败。未列入清单的运行日志不会影响结果。该模式只检查本机安装的一致性，发布者签名和上游来源仍需另行核对。原有 `--report` 的退出码含义保持不变。

## 如何判断拒绝访问发生在哪一步

先执行 `--report --prepare-only`。这一模式检查文件可用性、摘要、离线签名与临时目录清理，不启动 Sunshine。若仅发现组网目录，`[PREINSTALL]` 会把它与已安装桌面程序分开显示。确认当前 Windows 策略允许测试后，再使用 `--report --launch-help`。

| 标识 | 表示的步骤 |
| --- | --- |
| `TEMP_CREATE`、`FOLDER_CREATE` | 创建临时工作目录 |
| `EXTRACT`、`CREATE`、`WRITE` | 读取归档内容、新建文件、写入文件 |
| `READ`、`HASH`、`DLL_CHECK` | 打开组件、来源比对、检查额外依赖 |
| `WINTRUST` | Windows 离线签名验证 |
| `START`、`WAIT`、`EXIT`、`HELP` | 启动、等待、退出码和帮助输出确认 |
| `CLEANUP` | 删除本次创建的临时文件和空目录 |

`0x80070005` 表示对应步骤拒绝访问。只有 `[START] FAIL` 能确认进程创建阶段失败。若发生 `[CLEANUP] FAIL`，仍需保留之前的 `[HELP]` 结果。工具不重试系统拒绝的执行请求，不修改属性、权限或策略。若系统拦截，请停止测试并保留各阶段状态。

## 隔离回归

在已有本地 .NET SDK 缓存的开发机上，可使用下列命令。测试使用假归档、模拟的系统验签和进程启动函数，只在临时目录生成虚构数据。

```sh
out="$PWD/local/validation-1.0.1/readiness-fixtures"
export DOTNET_CLI_HOME="$PWD/local/windows-sdk" NUGET_PACKAGES="$PWD/local/windows-sdk/nuget"
"$DOTNET_CLI_HOME/dotnet" build scripts/windows-readiness/tests/ProbeFixtures.csproj -c Release --source "$NUGET_PACKAGES" --artifacts-path "$out" -p:NuGetAudit=false -warnaserror
"$DOTNET_CLI_HOME/dotnet" "$out/bin/ProbeFixtures/release/ProbeFixtures.dll"
```
