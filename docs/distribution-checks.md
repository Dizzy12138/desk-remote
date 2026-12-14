# 桌面安装包分发核对

适用于 1.0.1 起的 macOS 通用（Apple 芯片 + Intel）包和 x64 Windows 包；内置 Sunshine 仅有 Apple 芯片版本，Intel Mac 只作控制端。供应商文件由 `scripts/fetch-mac-vendor.sh`、`scripts/fetch-windows-vendor.sh` 按 `scripts/verify-distribution.py` 中固定的哈希下载校验。正式构建使用 [README 中的签名命令](../README.md#1-构建与签名)。`DESK_BUILD_MODE=test` 只供内测，不能作为公开更新包。执行 `python3 -I scripts/test-package-notices.py` 可离线检查失败路径。测试不会签名、公证、安装或上传。

## 随包组件

以下 SHA-256 来自 [Sunshine v2026.914.233613](https://github.com/SunshineStream/Sunshine/releases/tag/v2026.914.233613) 和 [Moonlight Qt v6.2.0](https://github.com/moonlight-stream/moonlight-qt/releases/tag/v6.2.0) 的 GitHub Releases 资产记录。

| 官方文件 | SHA-256 |
| --- | --- |
| Sunshine-macOS-arm64.dmg | `795f03a389c5726f9a7b15f501dc1ddf204b442cae565859ac83aae027a9e07c` |
| Moonlight-6.2.0.dmg | `43617e5210d53968fcfb4a46526d1625a9056c6fe97e731673c31193dae776fc` |
| Sunshine-Windows-AMD64-lite.zip | `233008e46f4c0e501a586cbfd6c4fd4a4c0d414a0b5fc7f13c070eb92ec3824b` |
| MoonlightPortable-x64-6.2.0.zip | `6f91d268b41ed5ca8066d9d7578dc403b8db190991ff48f00b1700465f8f7ebf` |

Mac 应先核对 DMG，再准备其中的原始应用。脚本核对实际复制的两份应用签名、标识、版本和主程序摘要。Windows 脚本核对实际暂存的两份 ZIP、[Wintun 0.14.1](https://www.wintun.net/) 中的 amd64 DLL 与许可，以及 Tailscale 许可。升级时须独立核实上游资产和对应源码，再更新 [二进制摘要](../scripts/verify-distribution.py)、[源码摘要](../scripts/package-notices.py) 和 [声明](../scripts/THIRD-PARTY.txt)。

**当前上游异常**　上述官方 Sunshine lite 归档中的 `Sunshine/sunshine.exe` 长 70,910,996 字节，PE 签名表偏移为 348,693,688，三个工具程序也有越界记录。这些文件不能宣称通过 Authenticode。脚本对该归档锁定官方 SHA-256，保留原始字节，并要求正式外层包通过签名及时间戳验证。应使用目标 Windows 企业策略实测是否允许启动。另核对同版官方 `Sunshine-Windows-AMD64-installer.msi`（SHA-256 为 `1d7fed8beecd5889dc7ff14cf9f42d6d38f37c3066c13c6c2a5f4e91847e0ccf`），其中主程序长度及证书表越界位置完全相同。若要求每个子程序都能独立验签，应先取得签名完整的上游版本，或在许可审查通过后从经核对的源码独立构建，在最终文件处理完成后签名、验签，再更新二进制、源码及声明。

## 正式构建输入和放行条件

- **对应源码**　提供 `DESK_SOURCE_CONTACT`、`DESK_SUNSHINE_SOURCE_URL`、`DESK_SUNSHINE_SOURCE_SHA256`、`DESK_MOONLIGHT_SOURCE_URL`、`DESK_MOONLIGHT_SOURCE_SHA256`。使用不含临时参数和凭据的 HTTPS 地址。ZIP 或 tar 可从源码根目录开始，也可套一层目录。保留完整子模块。脚本下载归档并核对 SHA-256，再检查下文列出的完整递归目录及文件内容。发布人员还需验证外部构建依赖、可重建性、下载及联络渠道，并复核第三方声明。
- **Mac**　准备同一团队的 Developer ID Application、Developer ID Installer 与公证配置。使用默认的新临时应用目录。脚本校验 [Developer ID 签名要求](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements/)、公证 Accepted 状态、附加票据和安装评估，展开最终包并与本次暂存文件、安装脚本逐项核对。
- **Windows**　准备 Windows SDK SignTool、代码签名证书与时间戳服务。MSI 另需 WiX 和 `DESK_BUILD_MSI=1`。正式包校验 Moonlight、Wintun、网络程序、Desk Remote 和所选 MSI。按 [SignTool 退出码](https://learn.microsoft.com/en-us/windows/win32/seccrypto/signtool)，时间戳警告也会阻止输出。单文件 EXE 还要包含本次资源名和完整字节。申请同时出 MSI 时，全部验签成功后才复制新的 EXE。仍需在目标 Windows 上核对 MSI 安装后的文件及升级行为。

## 离线生成与检查对应版本的源码

[源码工具](../scripts/source-archives.py) 固定两个版本的主仓提交，按每个 Git 子模块引用的确切提交逐层读取。只读公开 GitHub 仓库，禁用 Git 登录助手和钩子，不检出或执行上游代码。

| 项目 | 主仓提交 | 递归目录数（含主仓） | 跟踪文件数 |
| --- | --- | ---: | ---: |
| Sunshine | [63d35f70](https://github.com/SunshineStream/Sunshine/tree/63d35f702ee9e362e43263742981836ec0710384) | 48 | 26,265 |
| Moonlight Qt | [de2467e4](https://github.com/moonlight-stream/moonlight-qt/tree/de2467e433821664cdd2224aad8c89a625be1ad9) | 6 | 511 |

**官方归档核对**　[MoonlightSrc-6.2.0.tar.gz](https://github.com/moonlight-stream/moonlight-qt/releases/download/v6.2.0/MoonlightSrc-6.2.0.tar.gz) 的 511 个文件、内容和可执行标记都与该提交和子模块一致，包含 ENet 和 nanors。[Sunshine 的标签归档](https://github.com/SunshineStream/Sunshine/archive/refs/tags/v2026.914.233613.tar.gz) 实测只有 545 个普通文件，缺少 `third-party/build-deps/package-lock.cmake` 和 `third-party/moonlight-common-c/src/Limelight.h` 等内容。此次发布资产中也未找到已展开全部子模块的独立源码包。

在仓库根目录准备 Python 3.9+ 和 Git。首次执行下列第一条命令联网取得公开对象，成功后可断网执行其余命令。为避免混入本地改动，工具只读专用的 `bare/` 对象缓存。缺少对象时离线构建直接失败。可在 `fetch` 和 `build` 后追加 `--component Moonlight` 或 `--component Sunshine`，也可用 `--directory` 指定独立缓存及输出目录。

```sh
python3 -I scripts/source-archives.py fetch
python3 -I scripts/source-archives.py build
dir=local/validation-1.0.1/source-archives
python3 -I scripts/source-archives.py verify Sunshine "$dir/Sunshine-v2026.914.233613-source.tar.gz"
python3 -I scripts/source-archives.py verify Moonlight "$dir/Moonlight-v6.2.0-source.tar.gz"
python3 -I scripts/test-package-notices.py
```

若已有上游的 Moonlight 归档，也可单独离线检查它的官方摘要。

```sh
python3 -I scripts/source-archives.py verify Moonlight MoonlightSrc-6.2.0.tar.gz \
  --sha256 217afac54e4f8734f3d97b32cb8c8b46b677e87f25b77c945343dd06f359e189
```

每份本地归档附有 `.sha256` 和 `.json`。前者对应压缩文件本身，后者记录每个子模块的路径、仓库、提交与文件数。压缩工具和版本可能影响归档字节，正式构建应使用最终托管文件的实测 SHA-256。所有归档另按排序后的相对路径、Git 文件种类及执行标记、各文件原始字节 SHA-256 计算整树摘要。脚本只接受与锁定版本匹配的树，校验失败时不会用错误候选替换上一次生成的归档。升级时须独立检查提交、子模块和完整目录摘要，再同步更新两个脚本中的锁定值。

**发布前人工复核**　Sunshine 递归树约 1.59 GB，其中包含上游提交的二进制、调试符号和示例媒体。清单 `reviewFiles` 依据常见扩展名列出 141 个重点文件，只供筛查。须复核这些材料的再分发条件、第三方运行库、构建时另行下载的依赖和实际构建步骤。不要直接公开整个缓存目录。文件核验不能证明二进制可复现、已涵盖所有应提供的材料或完成法律合规审查。
