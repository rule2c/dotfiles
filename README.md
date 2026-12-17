# dotfiles

个人代理规则、客户端配置和常用脚本。

| 文件 / 目录 | 内容 |
|---|---|
| `rule/` | 自定义分流规则（Clash classical） |
| `mihomo.yaml` | mihomo 配置，唯一一份：ImmortalWrt 主路由 nikki 在用，OpenClash / Clash Verge 同样可用（要点见文件开头注释） |
| `shadowrocket.conf` | Shadowrocket 配置 |
| `windows-optimize.bat` | Windows 优化脚本，说明见下文 |
| `ai-failclosed.ps1` | Clash Verge 不在线时让 AI 域名解析失败、不直连，说明见下文 |
| `vps/` | 节点与 Sub-Store 部署脚本，说明见 [vps/README.md](vps/README.md) |
| `.github/` | 规则自动更新：`workflows/` 每天调用 `scripts/` 下的转换脚本，把 geosite 分类转成 Shadowrocket 可用的列表 |

规则地址：`https://raw.githubusercontent.com/rule2c/dotfiles/refs/heads/main/rule/<名称>.list`。

`rule/` 和 `vps/node-setup.sh` 的路径被客户端和已部署节点按 URL 引用，不要改名或移动。

## 客户端配置

`mihomo.yaml` 的订阅链接是占位符，换成自己的 Sub-Store 地址，或用 `vps/substore-setup.sh` 部署后自动生成。

本人的 Sub-Store 上 `mihomo`、`shadowrocket` 两个文件都是远程来源，直接拉本仓库的 raw 地址（不缓存），再由文件脚本补上不进仓库的内容：`mihomo` 把占位符换成真实订阅地址，`shadowrocket` 把 MITM 的 CA 证书插到 `[MITM]` 这一行后面。所以推送后约 5 分钟各客户端更新即可拿到新版。脚本找不到锚点时整份拒绝输出，客户端保留旧配置；因此 `mihomo.yaml` 的占位符、`shadowrocket.conf` 的 `[MITM]` 这两行不要改动。脚本写法见 `vps/substore-setup.sh` 的输出。

nikki 的端口、面板、DNS 监听、`+.ts.net` 的 nameserver-policy、TCP Keep Alive 等由路由器 LuCI（`/etc/config/nikki`）混入，不在这个文件里。LuCI 的 Fake-IP 过滤覆盖已关闭，过滤列表以 `mihomo.yaml` 为准。

`mihomo.yaml` 不用 GeoX 数据库，GEOSITE / GEOIP 全部换成 [MetaCubeX/meta-rules-dat](https://github.com/MetaCubeX/meta-rules-dat) `meta` 分支的 MRS 规则集（`geosite-<分类>` / `geoip-<分类>`）。MRS 不含 geosite 里的 regexp，影响分流的已用 `DOMAIN-REGEX` 补回；新增分类时到 `geo/geosite/` 下确认有对应的 `.mrs` 文件。MRS 需要较新的 mihomo 内核，老版本 OpenClash 先更新内核。

### 广告拦截

两份配置（`mihomo.yaml`、`shadowrocket.conf`）均按域名拦截，规则位于直连规则之后、Google / AI 规则之前。

| 客户端 | 规则源 | 关闭方法 |
|---|---|---|
| mihomo | geosite `category-ads-all` | `🛑 广告拦截` 切 DIRECT |
| Shadowrocket | blackmatrix7 `AdvertisingLite` | `🛑 广告拦截` 切 DIRECT |

误杀时在拦截规则前加放行。同域下发的广告（YouTube、B 站信息流等）需 MITM，未处理。

## ai-failclosed.ps1：AI 域名离线兜底

Clash Verge（TUN 模式）没开、崩溃或重启时，AI 域名在本机解析失败，拿不到真实 IP，也就不会直连出去。

部署：把脚本放到任意目录（下例为 `D:\tools\`），在管理员 PowerShell 里执行。`-ExecutionPolicy Bypass` 只对这一次调用生效，不改系统的执行策略：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File D:\tools\ai-failclosed.ps1 -Install
```

安装后脚本副本在 `C:\ProgramData\ai-failclosed\ai-failclosed.ps1`，计划任务跑的是这份。各参数（同样在管理员 PowerShell 里，用上面的写法调用）：

```powershell
.\ai-failclosed.ps1 -Install     # 装到 C:\ProgramData\ai-failclosed\，建规则、关 Chrome/Edge DoH、建每周一更新的计划任务
.\ai-failclosed.ps1              # 查看状态（规则数、防火墙、TUN 源地址、解析结果、计划任务、日志）
.\ai-failclosed.ps1 -Update      # 手动更新清单
.\ai-failclosed.ps1 -Uninstall   # 全部撤销
```

原理：

- NRPT 把 AI 域名（`category-ai-!cn`、`openai`、`anthropic`、`google-deepmind`，与 `mihomo.yaml` 的 AI 规则集同源）的解析指给 TUN 的 DNS 地址 `198.18.0.2`。Verge 在线时查询从 TUN 地址 `198.18.0.1` 发出，被 dns-hijack 接管返回 fake-ip；不在线时 TUN 消失，查询只能走物理网卡。
- 防火墙出站规则拦下「本地地址不是 `198.18.0.1`」发往 `198.18.0.2:53` 的查询，所以离线时解析失败，所在网络劫持 53 端口也没用；按地址而非网卡拦，新插的网卡、手机热点同样受拦。
- 不用 `127.0.0.1`：严格路由下 sing-tun 用 WFP 拦掉所有非 TUN 的 53 端口连接（含回环），无法可靠放行。

前提：Verge 开 TUN，TUN 地址为默认的 `198.18.0.1/30`；改过的话同步改脚本开头的 `$TunAddress`、`$NameServer`。存在组策略下发的 NRPT 时本地规则整体失效，脚本会拒绝安装。

拦不住：浏览器或 App 自带的 DoH / HTTPDNS、写死 IP 的客户端。Chrome/Edge 的安全 DNS 由 `-Install` 用策略关掉；Firefox 要自己关。Windows 防火墙某个配置文件关着时，该网络上兜底无效（`-Status` 会提示）。

## windows-optimize.bat：Windows 优化

双击运行，自动提权后打开图形窗口（WPF，微软雅黑，不显示命令行窗口）。勾选项目后点「执行所选」；「全选 1-9」「清空」在底栏；「状态检查」只读不改；「恢复到优化前」按记录还原。左侧每项右上角显示执行或检查结果，右侧「运行记录」显示过程。

| 序号 | 内容 |
|---|---|
| 1 | 性能：后台应用（策略禁止，白名单放行）、Edge 后台常驻与启动加速、视觉效果、电源模式（仅「平衡」计划、插电时） |
| 2 | 服务、开机启动项、关闭快速启动、台式机关闭休眠（勾选后可选同时禁用打印服务） |
| 3 | 卸载小组件，并用策略防止重装 |
| 4–7 | 隐私：搜索 / 遥测 / 广告推荐 / 输入语音 Copilot Recall |
| 8 | 禁用数据收集计划任务 |
| 9 | 清理 Temp 中 1 天以前的文件；勾选后可选清理 WinSxS 旧组件（DISM，需几分钟） |
| 10 | 移动用户文件夹到其他盘（勾选后填目标目录，默认 `D:\Users`；不在「全选」中） |

### 本机配置

脚本开头「本机配置」区集中了与具体电脑有关的设置，换电脑时只改这里：允许后台运行的应用（包系列名）、要关闭的音频托盘启动项和计划任务、Temp 保留目录与清理天数、用户文件夹默认目标盘。

### 状态检查

「状态检查」只读不改：逐项比对 1-9 的当前值与目标值，列出未生效的项。Windows 大版本更新常会还原推广内容、计划任务等设置，更新后跑一次，标黄的项重新执行即可。注册表值显示已生效不等于该版本一定遵守（见下方版本限制）。

### 恢复

- 每个注册表值、服务、计划任务第一次被修改前，原状态记录在 `%LOCALAPPDATA%\WindowsOptimize\undo.json`，以后重复运行不会覆盖。「恢复到优化前」按记录逆序还原（新建的值和键会删除），恢复失败的项保留在记录里。
- 首次执行时另建一个系统还原点（需在「系统属性 → 系统保护」里开启 C 盘保护）。
- 卸载的应用（小组件、Copilot）需在 Microsoft Store 手动重装；序号 10 的文件夹位置不在恢复范围内。
- 运行日志在同一目录的 `log.txt`（「运行记录」面板的「打开日志目录」）。

### 注意

- 需用管理员账户登录后运行；标准用户提权到另一个账户时脚本会拒绝执行，否则用户级设置会写错账户。
- 序号 1 用策略 `LetAppsRunInBackground=2` 禁止商店/MSIX 应用后台运行，白名单为 Claude 和开始菜单、搜索、安全中心等系统组件（在脚本 `$bgAllow` 里添加）；普通桌面程序不受影响。被禁的商店应用（如「手机连接」、邮件）后台通知会失效。Edge 策略生效后 `edge://settings` 会显示「由你的组织管理」。
- 遥测级别、CloudContent / 聚焦类策略在家庭版、专业版上有上限或不生效，脚本会提示。
- 序号 2 按 `PCSystemType` 判断机型，只在台式机上执行 `powercfg /hibernate off`（删除约为内存 40% 大小的 `hiberfil.sys`），可恢复。
- 序号 9 的组件清理用 `StartComponentCleanup`，不加 `/ResetBase`，已安装的更新仍可卸载；此项不可恢复，也无需恢复。
- 序号 8 关闭兼容性评估任务后，大版本功能更新前的兼容性检查会受影响。
- 序号 10：先关闭 OneDrive 的文件夹备份；目标须为 NTFS/ReFS 固定磁盘，新文件夹权限只给本人、SYSTEM 和管理员组；有文件移动失败时该文件夹位置不改，关闭占用程序后重跑即可。
