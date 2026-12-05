# GA Boot

一个 macOS 小工具：**先带上代理，再启动 Antigravity，并顺手看一眼链路状态。**

直接从 Dock 或启动台点开 Antigravity，进程是直连的 —— 在国内环境下通常表现为登录超时或一直转圈。想让 Antigravity 走代理，必须在这个进程启动的那一刻把 `HTTP_PROXY` / `HTTPS_PROXY` 注进它的环境变量。GA Boot 把这件事收敛成一次双击。

![GA Boot 界面预览](docs/preview.png)

## 它做什么

双击桌面上的「GA Boot」后：

1. 弹出监控窗口，窗口自己去找当前可用的代理端口（`gproxy_port.sh`：先读系统代理的 HTTP/HTTPS/SOCKS，再查上次可用的缓存，再并行扫描常见端口；都没命中时再双域名直连探测一次，若已开纯 VPN / TUN 增强模式则按系统路由直接启动）。每个候选都拿 `oauth2.googleapis.com` 真连一次才算数。
2. 端口确认可用后，通过 `open --env` 把代理变量**只注入 Antigravity 的进程树**，不写 `launchctl` 全局环境。
3. 启动 Antigravity。
4. 约 6 秒后自检：`language_server` 应当连着代理端口，且没有对外直连。

**代理没开也能先把窗口打开**：检测不到端口时按钮下方会写清原因，开好代理后直接点「启动 Antigravity」重试，不必退掉重来。按钮在监控卡里，菜单栏 G 菜单里也有一项。

监控窗口显示：出口 IP / 地区 / 运营商、探测成功率、平均延迟与延迟趋势、四个 Google API 域名的可达性，以及 Antigravity 进程树的流量（`nettop` 采样：累计消耗合计、下载/上传分项、实时速率）。

窗口是普通层级，可以被其他窗口遮挡；菜单栏会常驻一个「G」图标，窗口最小化后用它可以召回，也可以从那里退出。

## 为什么不用 `launchctl setenv`

早期版本确实这么做过，但全局环境变量会影响这台机器上**所有** GUI 应用，代理一换端口就会连累别的软件。现在改为 `open --env` 的单应用作用域注入，关掉 Antigravity 代理就随之消失，不需要任何回滚操作。

副作用是：**必须始终通过本项目启动 Antigravity**。从 Dock 点开的实例没有代理。这是设计取舍，不是 bug。

## 前置条件

- macOS 13 或更高（Apple Silicon；Intel 见下方「构建」）
- 已安装 Antigravity，默认路径 `/Applications/Antigravity.app`
- 已有一个可用的代理或 VPN（支持本机或局域网 HTTP / HTTPS / SOCKS 系统代理、常见本地代理端口，以及纯 VPN / TUN 增强模式；暂不支持 PAC 自动代理与带认证代理）

本项目**不提供代理服务**，也不修改系统代理设置，只读取当前端口。

## 安装

### 方式一：用源码构建（推荐）

需要 Xcode Command Line Tools：

```zsh
xcode-select --install
```

```zsh
git clone https://github.com/Green-L-2/ga-boot.git
cd ga-boot
./build_gproxy_ui.sh                 # 编译监控窗口
./build_launcher_app.sh --install    # 构建启动器并安装到桌面
```

装好后桌面会出现「GA Boot.app」。

### 方式二：直接用 Release 里的 .app

下载 `GABoot.zip`，解压出 `GA Boot.app`，拖到「应用程序」。它是自包含的，脚本和监控 App 都在包内，不需要源码目录。

首次打开会被 Gatekeeper 拦下（本项目用 ad-hoc 签名，没有 Apple 开发者证书），需要：

- 右键点击 → 「打开」→ 再点「打开」；或
- `xattr -dr com.apple.quarantine "/Applications/GA Boot.app"`

## 使用

| 场景 | 操作 |
|---|---|
| 日常启动 | 双击「GA Boot」 |
| Antigravity 已在运行 | 首次检测会提示已在运行，按钮切为「带代理重启 Antigravity」，点击即可重启并注入 |
| 系统代理未开启 | 窗口照常打开，按钮下方提示「没有检测到可用代理：系统代理未开启」，开好代理再点重试 |
| 手动指定端口 | `zsh antigravity_proxy_on.sh 10909` |
| 指定端口并强制重启 | `zsh antigravity_proxy_on.sh 10909 --restart` |
| 关闭代理 | `zsh antigravity_proxy_off.sh`（等价于退出 Antigravity） |
| 环境诊断 | 双击启动后点监控卡右上角的心电图按钮，或菜单栏 G →「环境诊断」 |
| 代理没开就先打开了窗口 | 开好代理后点监控卡里的「启动 Antigravity」，或菜单栏 G →「启动 Antigravity」（⌘R） |

## 环境诊断

`gproxy_doctor.sh` 是只读脚本，不改系统设置、不启动 Antigravity，输出一份 JSON 报告：

```zsh
./gproxy_doctor.sh                                  # 默认：探针 + 打印 JSON
./gproxy_doctor.sh --pretty                         # 缩进版
./gproxy_doctor.sh --no-probe                       # 不联网，只查本地
./gproxy_doctor.sh --save                           # 存快照到 ~/Library/Application Support/GA Boot/diagnostics/
./gproxy_doctor.sh --region supported --save        # 带上地区核对结论一起存
```

检查项：

| 阶段 | 查什么 | 是否需要网络 |
|---|---|---|
| 环境 | Antigravity 是否安装、版本、两进程是否在跑、系统代理六键（含 SOCKS） | 否 |
| 分流连通 | 登录组 / 区域组 / 业务组 / 应用组四组域名分别探可达性 | 是（4s/主机） |
| 地区 | 记录你的核对结论（人工确认，不是自动判定） | 否 |
| 代理注入 | language_server 的连接是走代理还是直连，推断是否需要单独注入 | 否（需进程在跑） |

几个必须说清的地方：

- **地区查不出来，只能你去核对**。Google 没有公开 API 能查账号关联地区，本脚本也不做推断。请在挂着代理的情况下用登录 Antigravity 的那个 Google 账号打开 <https://policies.google.com/terms>，看标题下方的「国家/地区版本」，然后在诊断面板里点「在支持地区」或「地区不对」。报告里记录的是**你自述的结论**（`user_attested_` 前缀），与自动测得的项分开标注。
- **中国大陆不在支持列表内**；中国香港、中国澳门、中国台湾均在支持列表内。列表出处：<https://antigravity.google/docs/faq#what-is-google-antigravitys-geographical-availability>
- 地区不对时提交更正：<https://policies.google.com/country-association-form>。审核时长 Google 未公示，社区经验值是数小时到一两天。
- 以上面的条款页为准时，**已登录状态下显示的是账号关联地区，与代理出口 IP 无关**，挂着代理查结果一样准。

退出码只表示脚本本身跑没跑成（`0` 正常、`2` 参数错），诊断结论写在 JSON 里，不影响退出码。

诊断快照与端口缓存都落在 `~/Library/Application Support/GA Boot/` 下：`diagnostics/` 存 `--save` 的快照，`last_port.json` 存上次可用的代理端口。目录权限 `700`、文件权限 `600`，只有本用户可读写——里面虽然没有凭据，但含 App 路径与 PID，没必要给别人看。旧版本写过 `644` 的文件不会被自动改写；`gproxy_port.sh` 在读到权限不对的 `last_port.json` 时会顺手改回 `600`，快照则只对新建文件生效（旧快照仍是原权限，需手工 `chmod 600`）。

所有会起外部进程的路径都有上限：诊断脚本 45 秒、脚本内的 `curl` 每人 4 秒（其中建立连接最多 2 秒，可用 `GPROXY_CONNECT_TIMEOUT` 调）、界面上读 `nettop` / `ps` / `pgrep` 各 8 秒或 5 秒。超时后连子孙进程一起收掉，不会留下孤儿进程或卡在「检查中」。

## 配置

| 环境变量 | 作用 | 默认值 |
|---|---|---|
| `GPROXY_HOME` | 覆盖脚本查找的根目录 | 脚本所在目录 |
| `GPROXY_MONITOR_APP` | 指定 `GProxyMonitor.app` 路径 | 与脚本同级或上一级 |
| `GPROXY_ANTIGRAVITY_APP` | 指定 Antigravity 安装路径（诊断、启动、退出、流量识别都跟着它走） | `/Applications/Antigravity.app` |
| `GPROXY_PORT` | 覆盖 `gproxy_port.sh` 路径（监控卡找脚本用） | 与监控 App 同级或打包内 |
| `GPROXY_ON` | 覆盖 `antigravity_proxy_on.sh` 路径 | 同上 |
| `GPROXY_DOCTOR` | 覆盖 `gproxy_doctor.sh` 路径 | 同上 |
| `ANTIGRAVITY_PROXY_LOG` | 启动日志路径 | `~/Library/Application Support/GA Boot/launch.log` |
| `GPROXY_CONNECT_TIMEOUT` | `gproxy_doctor.sh` 每个 `curl` 的建连超时（秒，1 到整体超时之间） | `2` |
| `GPROXY_SCUTIL_BIN` | 替换 `scutil` 命令，仅供测试 | 系统 `scutil` |
| `ARCH` | 构建目标架构 | `arm64` |
| `MACOS_MIN` | 构建的最低系统版本 | `13.0` |

所有脚本都用 `${0:A:h}` 自定位，整个目录可以移动到任意位置。

## 构建

```zsh
./build_app_icon.sh              # 生成 .icns（改了 make_app_icon.swift 才需要跑）
./build_gproxy_ui.sh             # 编译 GProxyMonitor.app
./build_launcher_app.sh          # 构建 GA Boot.app（内嵌脚本与监控 App）
./build_launcher_app.sh --install  # 同时安装到桌面
./tests/test_gaboot.sh           # 运行自动化回归测试
```

`build_launcher_app.sh` 产出的 `GA Boot.app` 是**自包含**的：脚本和监控 App 都在 `Contents/Resources/` 里，拷给别人不需要源码目录。

`build_gproxy_ui.sh` 在签名前会跑一次 `strip -x`，二进制 1.34 MB → 575 KB（`__LINKEDIT` 占原体积 63%，主要是本地符号表）。顺序不能反：签完再 strip 会让签名失效，运行直接 `Killed: 9`。

### Intel Mac

预编译产物只有 arm64。在 Intel 机器上：

```zsh
ARCH=x86_64 ./build_gproxy_ui.sh
```

注意：仅有 Command Line Tools 时，Swift 工具链自带的 `libswiftCompatibility*.a` 不含 x86_64 切片，交叉编译会报 `Undefined symbols: __swift_FORCE_LOAD_$_swiftCompatibility56`。需要完整 Xcode，或直接用 `.github/workflows/build.yml` 的 CI 构建。

## 项目结构

```
GProxyUI.swift                  监控窗口全部源码（SwiftUI / AppKit）
antigravity_proxy_launch.sh     桌面入口实际执行的编排脚本
antigravity_proxy_on.sh         读端口、注入代理、启动 Antigravity、自检
antigravity_proxy_off.sh        退出 Antigravity，清理旧版遗留的全局变量
gproxy_port.sh                  找当前可用的代理端口（输出 JSON），监控卡的端口来源
gproxy_doctor.sh                环境诊断（只读，输出 JSON），诊断面板的唯一逻辑层
gproxy_common.sh                五个脚本共用的工具函数（正则转义 / JSON / scutil 解析）
gproxy_launcher.sh              .app 内的启动器（自定位）
build_gproxy_ui.sh              编译 GProxyMonitor.app
build_launcher_app.sh           构建 / 安装 GA Boot.app
build_app_icon.sh               生成应用图标
make_app_icon.swift             图标绘制脚本
```

构建产物 `GProxyMonitor.app` / `GA Boot.app` 不入库，用上面的脚本生成。

## 已知限制

- 只能通过本项目启动 Antigravity 才带代理；从 Dock 打开的实例没有。
- 只统计 Antigravity 进程树的流量，不含其他应用；数值是本机采样，不是运营商账单口径。
- 「出口成功率」是出口 IP 查询的成功率，不是 Antigravity 业务请求的成功率。
- Google API 的检查只判断域名是否可达，HTTP 404 属于可达。
- 环境诊断的「地区」一项是人工核对后记录，不是自动检测；「是否需要单独注入代理」在进程未运行时无法判定，会显示「无法判定」而不是猜一个结果。
- 诊断面板里的代理判定依赖 `lsof` 观察 language_server 的实际连接；系统开了代理但客户端不跟随的情况只能靠这一项发现。
- 监控窗口关闭（点叉号或菜单栏退出）即结束监控，累计流量与统计随之清零；最小化不会。
- 仅支持 macOS。系统代理支持 HTTP/HTTPS 与 SOCKS（含局域网地址）；PAC 自动配置脚本与带账号密码的代理不处理。
- 代理方式探测顺序（先命中先用）：系统代理 → 纯 VPN / TUN 直连（`oauth2` 与 `generativelanguage` 两个域名都带 TLS 校验直连通过）→ 上次可用的端口缓存 → 常见本地端口并行扫描。直连放在缓存与扫描之前，是为了在只开 TUN 时不被代理客户端后台残留的监听端口抢占。
- 端口扫描依赖「拿候选端口当代理去连 oauth2.googleapis.com」。代理客户端没开且直连也不通时扫不到任何端口，只能等它起来再点重试。端口缓存有效期 24 小时，过期不用（避免代理客户端换了端口还拿旧值去连）。
- 在代理客户端里切换「系统代理 ↔ TUN」或换端口，监控窗约 2 秒内感知并切换；但已经在运行的 Antigravity 进程不会热切换，需要点按钮重启才生效。
- 脚本只从包内、源码目录或环境变量指定的路径加载；`~/Library/Application Support/GA Boot/scripts` 仅在文件属于当前用户且不被 group/other 写入时才采信。
- `antigravity_proxy_on.sh --dry-run` 保持只读：只做预检，不清理历史遗留的 `launchctl` 全局变量、也不启动 Antigravity。
- 应用路径里含空格、括号、加号没问题；脚本在拿它做 `pgrep -f` / `pkill -f` 匹配前会先做正则转义，不会误杀同名进程。
- 若 Antigravity 卡住不响应退出请求，脚本最多等 5 秒后强制结束，不会让「关闭代理」永远停在原地。

## 免责声明

- 本项目是个人开发的辅助工具，与 Antigravity 的开发方无隶属关系，也未获其授权或认可。
- 本项目不修改 Antigravity 本体，不破解、不绕过任何服务条款限制，只复用 macOS 自带的代理环境变量机制。
- 使用本项目需要自行准备可用的代理服务；本项目不提供、不售卖、不推荐任何代理服务。
- 因使用本项目产生的账号、网络或合规风险由使用者自行承担。

## License

[MIT](LICENSE)
