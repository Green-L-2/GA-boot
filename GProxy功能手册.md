# GA Boot 功能手册

适用版本：2026-12-02  
平台：macOS  
产品定位：个人自用的 Antigravity 代理注入启动与监控工具

> GA Boot 是个人开发工具，与 Antigravity 的开发方无隶属关系，也不是其官方产品。它不替代系统代理服务，也不修改 Antigravity 本身。

## 1. 它解决什么问题

每次使用 Antigravity 时，需要先确认系统代理已开启，再以带有代理环境变量的方式启动应用。直接从 Dock 打开 Antigravity，不会自动带上代理。

GA Boot 把这件事收敛成一个桌面入口：

1. 双击「GA Boot」。
2. 自动读取当前系统代理端口。
3. 以代理模式启动 Antigravity。
4. 同时打开原生监控窗口，查看连接状态、延迟和流量。

## 2. 使用前准备

使用前需要满足：

- Mac 已安装 Antigravity，默认路径为 `/Applications/Antigravity.app`。
- 已有可用的系统代理服务（任一支持「系统代理」模式的客户端），并已开启系统代理。
- 后续始终通过「GA Boot」入口启动 Antigravity。

GA Boot 只读取系统代理端口，不负责开启或关闭代理服务，也不修改系统代理设置。

## 3. 快速开始

### 3.1 启动

双击桌面的「GA Boot.app」。

启动后会发生：

1. 打开 GA Boot 原生监控窗口。
2. 窗口自己去找当前可用的代理端口（HTTP 系统代理 → SOCKS 系统代理 → 上次可用端口 → 常见端口扫描，每个候选都实际连一次 `oauth2.googleapis.com` 验一遍）。
3. 端口确认可用后，通过 `open --env` 将代理变量注入 Antigravity 进程树。
4. 启动 Antigravity，并在后台完成启动自检。

代理没开时窗口照常打开，按钮下方会写清原因；开好代理后直接点「启动 Antigravity」重试即可，不用退出窗口重来。

代理变量只进入 Antigravity 及其子进程，不写入全局环境变量，因此不会主动改变其他应用的网络环境。

### 3.2 判断是否启动成功

优先观察监控窗口顶部状态：

- 「正在连接代理」：首次网络探测仍在进行。
- 「代理连接正常」：出口信息和 Google API 均可达。
- 「代理可用 · 出口信息异常」：Google API 可达，但出口信息查询失败。
- 「出口正常 · API 异常」：出口可达，但 Google API 检查异常。
- 「代理连接异常」：出口和 Google API 均未通过检查。

同时确认 Antigravity 已正常打开。监控窗口中的状态用于辅助判断，不等同于 Antigravity 内部每一次请求的结果。

## 4. 产品组成

日常使用只有一个入口，但运行时由两个 App 协作：

- 「GA Boot」：桌面启动器，负责调用代理启动脚本和重启确认流程。
- `GProxyMonitor.app`：原生监控与品牌弹窗界面，负责显示状态、流量和错误提示。

用户不需要单独打开监控 App。关闭监控窗口只会停止监控，不会关闭 Antigravity。

## 5. 功能说明

### 5.1 一键代理启动

GA Boot 会自动完成以下工作：

- 用 `gproxy_port.sh` 找当前可用的代理端口，优先级：手动指定 → 系统 HTTP 代理 → 系统 HTTPS 代理 → 系统 SOCKS 代理 → 上次验证通过的端口 → 常见端口并行扫描 → 双域名直连兜底（支持纯 VPN / TUN 增强模式）。
- 每个候选端口都会实际连一次 Google OAuth 域名才算「可用」；HTTP 404 视为域名可达，属于正常结果。仅凭「端口在监听」不足以判定它是代理。
- 走代理时使用 `open --env` 启动 Antigravity，只给目标应用注入代理变量；走 VPN / TUN 系统路由时直接 `open` 启动，不注入本地端口变量。
- 检查 `language_server` 是否启动，并统计其到代理端口的连接和外部直连情况。

找不到可用端口且直连不可达时，监控窗口不会退出，也不弹死框：按钮下方写明是「系统代理未开启」「端口连不通」还是「没找到端口」，并保留重试入口。

### 5.2 已运行时的重启交互

如果 Antigravity 已经在运行，首次检测会提示已在运行，监控窗口底部的按钮会切换为「带代理重启 Antigravity」（VPN / TUN 直连模式下显示「重启 Antigravity」），点击即可先退出当前实例再重新打开。

### 5.3 原生监控窗口

监控窗口采用深色玻璃质感和字母 G 品牌图标，默认目标刷新间隔约为 2 秒。

窗口操作：

- 拖动窗口顶部标题区域即可移动位置，右侧按钮区域除外。
- 窗口位置会自动保存，下次启动优先恢复到上次位置。
- 右上角有三个按钮：心电图是环境诊断，减号是最小化到 Dock，叉号是结束监控进程。
- 窗口是普通层级（不再悬浮在所有窗口之上），可以被其他窗口遮挡。
- 菜单栏右侧会常驻一个「G」图标，点击可重新显示窗口或退出 GA Boot；窗口最小化后用它召回。
- 流量、成功率和延迟统计会随着监控进程结束而重置。

### 5.4 网络状态与出口信息

窗口会通过本地代理进行网络探测。

出口信息查询按顺序尝试多个公共端点，避免单一服务异常导致状态误判。成功获取出口 IP 后，窗口显示：

- 国家、城市或地区信息。
- 出口运营商信息。
- 掩码处理后的 IP，只保留前两段。

出口成功率的计算口径是：

> 成功获取出口 IP 的探测次数 ÷ 本次监控以来的总探测次数。

它反映的是“出口信息查询成功率”，不是 Antigravity 业务请求成功率。

### 5.5 延迟指标

- 「平均延迟」：本次监控以来，成功出口探测的平均耗时。
- 「延迟趋势」：最近最多 24 次成功出口探测的耗时变化。

这些数据用于观察代理链路状态，不应作为长期测速结论。

### 5.6 Google API 检查

窗口每 5 轮探测刷新以下四个 Google API 域名的可达状态：

- `oauth2`
- `generativelanguage`
- `daily-cloudcode-pa`
- `cloudcode-pa`

这里显示的是 HTTP 是否可达以及响应耗时。404 等 HTTP 响应表示域名和链路可达，不应直接解释为接口业务失败。

### 5.7 Antigravity 流量统计

流量统计只覆盖 Antigravity 主程序及其子进程，不统计其他 Mac 应用。

统计口径：

- 数据来源：macOS 自带的 `nettop`。
- 协议范围：TCP/UDP。
- 统计方式：`nettop -L 1` 只取一次快照，脚本自己维护每个 PID 的累计基线做差分，再按两次采样的真实间隔换算速率（不是按固定 2 秒）。`-L 1` 是 2026-12-02 改的：旧参数 `-s 1 -L 2` 会让 nettop 自己跑 2 秒，单次采样实测要 5 秒、CPU 1.56s user + 5.48s sys，换成 `-L 1` 后是 0.03 秒、CPU 0.02s——同一个假流量下，旧版轮询中有 48.7% 的时间有 nettop 子进程在跑，新版是 0.4%。
- 汇总方式：将 Antigravity 进程树中所有已识别进程的增量相加。
- 显示内容：累计消耗（下载+上传合计）、下载与上传的分项累计、下载实时速率、上传实时速率。
- 刷新方式：目标每 2 秒采样一次，速率经过平滑处理。

界面中的流量数字是「本次监控累计」，从当前监控进程启动时开始计算。Antigravity 未运行时显示等待状态；运行停止后保留已有累计值，实时速率显示为已停止。

流量统计不是运营商账单口径，也不代表节省了多少流量。图中具体数值只能作为某次运行的界面示例。

## 6. 状态与流量字段速查

| 字段 | 含义 | 注意事项 |
|---|---|---|
| 代理连接状态 | 出口信息与 Google API 的综合结果 | 用于辅助排查，不代表每个业务请求 |
| 平均延迟 | 成功出口探测的平均耗时 | 单次网络波动会影响结果 |
| 出口成功率 | 成功获取出口 IP 的轮次比例 | 不是 Antigravity 请求成功率 |
| 延迟趋势 | 最近最多 24 次出口探测 | 历史仅保留在本次监控进程内 |
| 出口节点 | 掩码 IP、地区与运营商 | 公共出口服务可能暂时查询失败 |
| Google API | 四个域名的可达状态与耗时 | 404 不等于业务失败 |
| 累计消耗 | 下载+上传的 TCP/UDP 增量合计 | 不包含其他应用；「本次监控累计」口径 |
| 下载 / 上传分项 | 各自方向的增量累计 | 与合计同源，分项相加等于合计 |
| 实时速率 | 最近采样的平滑速率 | 空闲时会归零 |

## 7. 常见问题

### 提示“系统代理当前未开启”

打开代理服务并开启 macOS 系统代理，然后重新双击入口。GA Boot 需要读取系统代理端口。

### 提示“端口无响应”

确认代理服务正在运行，且系统代理端口与代理服务实际监听端口一致。

### 显示“出口正常 · API 异常”

出口链路可达，但 Google API 检查未通过。可以等待下一轮刷新、重启代理服务，或检查代理规则是否覆盖相关 Google API 域名。

### 显示“代理可用 · 出口信息异常”

Google API 已可达，但公共出口信息端点暂时没有返回有效 IP。这不等于 Antigravity 一定无法使用，可等待自动重试。

### 从 Dock 打开 Antigravity 没有代理

这是当前设计的使用限制。代理变量只在通过 GA Boot 启动时注入，之后请始终使用桌面入口。

### 流量一直为 0 或显示“等待 Antigravity”

确认 Antigravity 已运行，并且安装路径为默认路径。若安装在自定义位置，流量识别需要通过 `GPROXY_ANTIGRAVITY_APP` 指定应用路径。

### 流量数值看起来不变

没有网络活动时速率会归零，累计值保持不变。只有在检测到新的 TCP/UDP 增量时才会继续增加。

### 窗口无法移动

请拖动顶部包含 G 图标和“GA BOOT”的区域，不要拖拽正文卡片或右上角关闭按钮。

环境诊断窗口与地区确认窗口同样可以拖动，把手也是顶部那条标题区域；它们没有标题栏，正文卡片拖不动。

### 想重新打开监控窗口

若窗口已经关掉，重新双击桌面入口即可。已经在运行时双击入口不会重复开窗。

### 双击桌面入口完全没有反应

正常情况双击后 1–2 秒内会弹出监控窗口。反复双击都没有窗口出现时，上次启动被强制结束时可能留下启动锁（临时目录下的 gproxy_monitor_launch.lock）。当前版本会自动识别「锁还在但持有进程已退出」并接管，通常无需手动处理；若仍无反应，删除该锁目录后重试。

## 8. 维护与排查

### 项目结构

```
GProxyUI.swift                 监控窗口的全部源码（SwiftUI / AppKit）
antigravity_proxy_launch.sh    桌面入口实际执行的编排脚本
gproxy_port.sh                 找当前可用代理端口（输出 JSON）
antigravity_proxy_on.sh        读取端口、注入代理、启动 Antigravity
antigravity_proxy_off.sh       退出 Antigravity 并清理旧版遗留变量
gproxy_doctor.sh               环境诊断（只读，输出 JSON）
gproxy_common.sh               五个脚本共用的工具函数（正则转义 / JSON / scutil 解析）
gproxy_launcher.sh             .app 内的启动器（自定位，无绝对路径）
build_gproxy_ui.sh             编译 GProxyMonitor.app
build_launcher_app.sh          构建并安装 GA Boot.app
build_app_icon.sh              由 make_app_icon.swift 生成 .icns
```

构建产物 `GProxyMonitor.app` / `GA Boot.app` 不入库。

所有脚本都用 `${0:A:h}` 自定位，不写死绝对路径；整个目录可以被移动到任意位置。

### 环境诊断

监控卡右上角的「诊断」按钮（或菜单栏 G →「环境诊断」）会跑一遍只读检查，回答五个问题：

| 问题 | 怎么回答的 |
|---|---|
| Antigravity 装了吗 | 查 `/Applications/Antigravity.app` 与两个二进制，读 Info.plist 拿版本 |
| 代理开了吗 | 读 `scutil --proxy` 的 HTTP 与 SOCKS 六键 |
| 账号在支持地区吗 | **需你自己核对**：按弹窗指引打开条款页看「国家/地区版本」，再点「在支持地区」或「地区不对」 |
| 连得通吗 | 登录组 / 区域组 / 业务组 / 应用组四组域名分别探，直连与走代理各一轮 |
| 需要单独给 agy 注入代理吗 | 用 `lsof` 看 language_server 的实际连接：全走代理端口 = 不需要；全直连 = 需要；进程没跑 = 无法判定 |

命令行等价：

```zsh
zsh gproxy_doctor.sh --pretty       # 看完整报告
zsh gproxy_doctor.sh --save         # 存一份带时间戳的快照
```

报告里的「地区」一项永远标 `user_attested_` 前缀 —— 那是你自述的结论，不是脚本测出来的。

### 数据落在哪、什么权限

| 路径 | 存什么 | 权限 |
|---|---|---|
| `~/Library/Application Support/GA Boot/diagnostics/` | `--save` 生成的诊断快照（JSON） | 目录 `700`、文件 `600` |
| `~/Library/Application Support/GA Boot/last_port.json` | 上次验证可用的代理端口、协议、时间戳 | 文件 `600` |

两者都只有本用户可读写。里面不含 token、邮箱、keychain 内容，只记 PID、App 路径、代理端口和各域名的探测结果。

早年版本写文件时没设权限，历史文件可能还是 `644`。`last_port.json` 会被 `gproxy_port.sh` 在读取时顺手改回 `600`；诊断快照只在**新写入**时设 `600`，已有的旧快照不会自动改，需要时手工 `chmod 600 ~/Library/Application\ Support/GProxy/diagnostics/*.json`。

快照文件名就是保存时间（如 `20261202-073143.json`），可以直接拿两份对比。

### 卡住的时候会发生什么

所有会起外部进程的地方都有上限，不会永久卡在「检查中」：

| 位置 | 上限 | 超时后 |
|---|---|---|
| 诊断脚本整体 | 45 秒 | 界面显示「诊断超时（45 秒）」，连子孙进程一起收掉 |
| 脚本里每个域名的 `curl` | 4 秒（建连 2 秒） | 记一条不通，继续下一个 |
| 读 `nettop`（流量） | 8 秒 | 结束进程树，这一轮不更新流量 |
| 单次 `nettop` 采样 | 1 秒（`-L 1`） | 回到轮询，不再等下一次采样；CPU 占用约为旧版 1/140 |
| 读 `ps` / `pgrep` | 5 秒 | 返回空，不影响其他卡片 |
| 脚本退出 / 被中断 | — | 自动删掉临时目录 |

### 查看启动日志

```zsh
tail -n 80 "$HOME/Library/Application Support/GA Boot/launch.log"
```

### 从源码目录手动启动

```zsh
cd <项目目录>
zsh gproxy_port.sh --pretty                 # 先看当前能自动找到哪个端口
zsh antigravity_proxy_on.sh                 # 让脚本自己定端口
zsh antigravity_proxy_on.sh 10909           # 手动指定端口
zsh antigravity_proxy_on.sh 10909 --restart # 已在运行时先退出再带代理重启
```

`gproxy_port.sh` 退出码：`0` 找到可用端口、`3` 没找到、`2` 参数错。它只做端口查找与验证，不改任何系统设置。

### 只打开监控窗口

```zsh
open -n <项目目录>/GProxyMonitor.app \
  --args --monitor --proxy http://127.0.0.1:10909 --interval 2 --auto-launch
```

`--proxy` 只是首屏占位，窗口启动后会用 `gproxy_port.sh` 重新判定真实端口。`--auto-launch` 表示窗口出现后自动尝试启动一次；省掉它则等你在窗口里点按钮。

```zsh
# 不开界面，直接验两条链路
<项目目录>/GProxyMonitor.app/Contents/MacOS/GProxyUI --detect-port --pretty
<项目目录>/GProxyMonitor.app/Contents/MacOS/GProxyUI --launch
```

### 重新构建

```zsh
cd <项目目录>
./build_gproxy_ui.sh              # 先构建监控 App
./build_launcher_app.sh           # 再构建启动器（会内嵌监控 App 与脚本）
./build_launcher_app.sh --install # 构建并安装到桌面
```

构建前需要 Xcode Command Line Tools（`xcode-select --install`）。

### 可配置项

| 变量 | 作用 | 默认值 |
|---|---|---|
| `GPROXY_HOME` | 覆盖脚本查找的根目录 | 脚本所在目录 |
| `GPROXY_MONITOR_APP` | 指定 GProxyMonitor.app 路径 | 与脚本同级或上一级 |
| `GPROXY_ANTIGRAVITY_APP` | 指定 Antigravity 安装路径（诊断、启动、退出、流量识别四处都跟着它走） | `/Applications/Antigravity.app` |
| `GPROXY_PORT` | 覆盖 `gproxy_port.sh` 的查找路径 | 与监控 App 同级或打包内 |
| `GPROXY_ON` | 覆盖 `antigravity_proxy_on.sh` 的查找路径 | 同上 |
| `GPROXY_DOCTOR` | 覆盖 `gproxy_doctor.sh` 的查找路径 | 同上 |
| `GPROXY_AUTO_LAUNCH` | 设为 `1` 时窗口出现后自动启动一次 | 未设置 |
| `ARCH` | 构建目标架构 | `arm64` |
| `MACOS_MIN` | 构建的最低系统版本 | `13.0` |
| `ANTIGRAVITY_PROXY_LOG` | 启动日志路径 | `~/Library/Application Support/GA Boot/launch.log` |

### 签名与分发

本项目使用 ad-hoc 签名（`codesign --sign -`），只能在本机运行。

- 拷给他人：对方首次打开需右键「打开」，或在终端执行 `xattr -dr com.apple.quarantine <App 路径>`。
- 公开发布：需要 Apple Developer ID 证书签名并提交公证（notarization），否则 Gatekeeper 会拦截。
- 预编译产物默认只覆盖 arm64（Apple Silicon）。Intel 机器请用 `ARCH=x86_64 ./build_gproxy_ui.sh` 自行构建，或由 CI 交叉编译。

### 分发形态

`build_launcher_app.sh` 产出的 `GA Boot.app` 已内嵌全部脚本和监控 App，是一个自包含的安装包：把整个 `.app` 拷给对方，双击即可用，不需要源码目录。

## 9. 免责声明

- 本项目是个人开发的辅助工具，与 Antigravity 的开发方无隶属关系，也未获其授权或认可。
- 本项目不修改 Antigravity 本体，不破解、不绕过任何服务条款限制，只复用 macOS 自带的代理环境变量机制。
- 使用本项目需要自行准备可用的代理服务；本项目不提供、不售卖、不推荐任何代理服务。
- 因使用本项目产生的账号、网络或合规风险由使用者自行承担。
- 流量与延迟统计仅用于本机观测，不代表运营商账单口径，也不构成任何性能承诺。

