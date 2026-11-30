# G Proxy

一个 macOS 小工具：**先带上代理，再启动 Antigravity，并顺手看一眼链路状态。**

直接从 Dock 或启动台点开 Antigravity，进程是直连的 —— 在国内环境下通常表现为登录超时或一直转圈。想让 Antigravity 走代理，必须在这个进程启动的那一刻把 `HTTP_PROXY` / `HTTPS_PROXY` 注进它的环境变量。G Proxy 把这件事收敛成一次双击。

## 它做什么

双击桌面上的「Antigravity 代理启动」后：

1. 从 `scutil --proxy` 读取当前系统 HTTP 代理端口。
2. 用该端口探测 `oauth2.googleapis.com`，确认代理链路真的通（HTTP 404 也算通，说明域名可达）。
3. 通过 `open --env` 把代理变量**只注入 Antigravity 的进程树**，不写 `launchctl` 全局环境。
4. 启动 Antigravity，同时弹出原生监控窗口。
5. 约 10 秒后自检：`language_server` 应当连着代理端口，且没有对外直连。

监控窗口显示：出口 IP / 地区 / 运营商、探测成功率、平均延迟与延迟趋势、四个 Google API 域名的可达性，以及 Antigravity 进程树的流量（`nettop` 采样：累计消耗合计、下载/上传分项、实时速率）。

窗口是普通层级，可以被其他窗口遮挡；菜单栏会常驻一个「G」图标，窗口最小化后用它可以召回，也可以从那里退出。

## 为什么不用 `launchctl setenv`

早期版本确实这么做过，但全局环境变量会影响这台机器上**所有** GUI 应用，代理一换端口就会连累别的软件。现在改为 `open --env` 的单应用作用域注入，关掉 Antigravity 代理就随之消失，不需要任何回滚操作。

副作用是：**必须始终通过本项目启动 Antigravity**。从 Dock 点开的实例没有代理。这是设计取舍，不是 bug。

## 前置条件

- macOS 13 或更高（Apple Silicon；Intel 见下方「构建」）
- 已安装 Antigravity，默认路径 `/Applications/Antigravity.app`
- 已有一个可用的系统代理服务（任何支持 macOS「系统代理」模式的客户端都行），并已开启系统代理

本项目**不提供代理服务**，也不修改系统代理设置，只读取当前端口。

## 安装

### 方式一：用源码构建（推荐）

需要 Xcode Command Line Tools：

```zsh
xcode-select --install
```

```zsh
git clone https://github.com/<your-name>/gproxy.git
cd gproxy
./build_gproxy_ui.sh                 # 编译监控窗口
./build_launcher_app.sh --install    # 构建启动器并安装到桌面
```

装好后桌面会出现「Antigravity 代理启动.app」。

### 方式二：直接用 Release 里的 .app

下载 `GProxyLauncher.zip`，解压出 `GProxyLauncher.app`，拖到「应用程序」（可改名为「Antigravity 代理启动」）。它是自包含的，脚本和监控 App 都在包内，不需要源码目录。

首次打开会被 Gatekeeper 拦下（本项目用 ad-hoc 签名，没有 Apple 开发者证书），需要：

- 右键点击 → 「打开」→ 再点「打开」；或
- `xattr -dr com.apple.quarantine /Applications/GProxyLauncher.app`

## 使用

| 场景 | 操作 |
|---|---|
| 日常启动 | 双击「Antigravity 代理启动」 |
| Antigravity 已在运行 | 双击后会询问是否重启；选「重启」才会带上代理 |
| 系统代理未开启 | 会弹出错误提示，先去开代理再重试 |
| 手动指定端口 | `zsh antigravity_proxy_on.sh 10909` |
| 指定端口并强制重启 | `zsh antigravity_proxy_on.sh 10909 --restart` |
| 关闭代理 | `zsh antigravity_proxy_off.sh`（等价于退出 Antigravity） |

## 配置

| 环境变量 | 作用 | 默认值 |
|---|---|---|
| `GPROXY_HOME` | 覆盖脚本查找的根目录 | 脚本所在目录 |
| `GPROXY_MONITOR_APP` | 指定 `GProxyMonitor.app` 路径 | 与脚本同级或上一级 |
| `GPROXY_ANTIGRAVITY_APP` | 指定 Antigravity 安装路径（流量识别用） | `/Applications/Antigravity.app` |
| `ANTIGRAVITY_PROXY_LOG` | 启动日志路径 | `/tmp/antigravity_proxy_launch.log` |
| `ARCH` | 构建目标架构 | `arm64` |
| `MACOS_MIN` | 构建的最低系统版本 | `13.0` |

所有脚本都用 `${0:A:h}` 自定位，整个目录可以移动到任意位置。

## 构建

```zsh
./build_app_icon.sh              # 生成 .icns（改了 make_app_icon.swift 才需要跑）
./build_gproxy_ui.sh             # 编译 GProxyMonitor.app
./build_launcher_app.sh          # 构建 GProxyLauncher.app（内嵌脚本与监控 App）
./build_launcher_app.sh --install  # 同时安装到桌面
```

`build_launcher_app.sh` 产出的 `GProxyLauncher.app` 是**自包含**的：脚本和监控 App 都在 `Contents/Resources/` 里，拷给别人不需要源码目录。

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
gproxy_launcher.sh              .app 内的启动器（自定位）
build_gproxy_ui.sh              编译 GProxyMonitor.app
build_launcher_app.sh           构建 / 安装 GProxyLauncher.app
build_app_icon.sh               生成应用图标
make_app_icon.swift             图标绘制脚本
```

构建产物 `GProxyMonitor.app` / `GProxyLauncher.app` 不入库，用上面的脚本生成。

## 已知限制

- 只能通过本项目启动 Antigravity 才带代理；从 Dock 打开的实例没有。
- 只统计 Antigravity 进程树的流量，不含其他应用；数值是本机采样，不是运营商账单口径。
- 「出口成功率」是出口 IP 查询的成功率，不是 Antigravity 业务请求的成功率。
- Google API 的检查只判断域名是否可达，HTTP 404 属于可达。
- 监控窗口关闭（点叉号或菜单栏退出）即结束监控，累计流量与统计随之清零；最小化不会。
- 仅支持 macOS，仅支持 HTTP/HTTPS 系统代理，不处理 SOCKS 或 PAC。

## 免责声明

- 本项目是个人开发的辅助工具，与 Antigravity 的开发方无隶属关系，也未获其授权或认可。
- 本项目不修改 Antigravity 本体，不破解、不绕过任何服务条款限制，只复用 macOS 自带的代理环境变量机制。
- 使用本项目需要自行准备可用的代理服务；本项目不提供、不售卖、不推荐任何代理服务。
- 因使用本项目产生的账号、网络或合规风险由使用者自行承担。

## License

[MIT](LICENSE)
