<#
.SYNOPSIS
    Clash Verge（mihomo）不在线时，让 AI 域名在本机解析失败，避免用真实 IP 直连。

.DESCRIPTION
    用 NRPT 把 AI 域名的解析全部交给 TUN 网卡的 DNS 地址 198.18.0.2（mihomo 以 dns-hijack 接管）：
      mihomo 在线  -> 查询从 TUN 地址 198.18.0.1 发出，得到 fake-ip，流量进 TUN，不会直连；
      mihomo 不在线 -> TUN 消失，查询只能从物理网卡发出，被本脚本的防火墙规则拦下，解析失败。

    不用 127.0.0.1：TUN 开严格路由（strict-route）时，sing-tun 在 Windows 上用 WFP 拦掉所有
    远端端口 53 的连接（含回环），只放行走 TUN 网卡的；其子层权重已是最大值且 GUID 每次随机，
    无法可靠地用更高优先级的放行规则压过它。

    防火墙规则按“本地地址不是 TUN 地址”拦截，而不是按网卡：新出现的网卡（USB 网卡、手机热点）同样受拦，
    也能防所在网络劫持 53 端口、对 198.18.0.2 返回真实 IP。
    只做 DNS 这一层。浏览器 / App 自带的 DoH（HTTPDNS）和写死 IP 的客户端拦不住。

.PARAMETER Install    复制到 C:\ProgramData\ai-failclosed\，建 NRPT 和防火墙规则、关 Chrome/Edge DoH、建每周更新的计划任务。
.PARAMETER Update     重新拉清单，内容有变才重建规则；顺带补回缺失的防火墙规则。
.PARAMETER Status     显示当前状态（默认）。
.PARAMETER Uninstall  删 NRPT 和防火墙规则、计划任务、浏览器策略和 ProgramData 目录。
#>
[CmdletBinding(DefaultParameterSetName = 'Status')]
param(
    [Parameter(ParameterSetName = 'Install', Mandatory = $true)]   [switch]$Install,
    [Parameter(ParameterSetName = 'Update', Mandatory = $true)]    [switch]$Update,
    [Parameter(ParameterSetName = 'Status')]                       [switch]$Status,
    [Parameter(ParameterSetName = 'Uninstall', Mandatory = $true)] [switch]$Uninstall
)

$ErrorActionPreference = 'Stop'
# 5.1 的 Invoke-WebRequest 进度条会让下载慢一个数量级。
$ProgressPreference = 'SilentlyContinue'
Set-StrictMode -Version 2.0

# ---------------- 常量 ----------------
# Comment 是识别本脚本所建规则的唯一标记，删除和比对都只认它，不要改。
$RuleComment   = 'ai-failclosed'
# 两者必须与 Verge 的 TUN 设置一致（mihomo 默认 inet4-address 198.18.0.1/30，DNS 为其后一个地址）。
$NameServer    = '198.18.0.2'
$TunAddress    = '198.18.0.1'
# 防火墙规则按组名整批识别和删除。
$FwGroup       = 'ai-failclosed'
$InstallDir    = Join-Path $env:ProgramData 'ai-failclosed'
$InstalledPath = Join-Path $InstallDir 'ai-failclosed.ps1'
$LogFile       = Join-Path $InstallDir 'ai-failclosed.log'
$TaskName      = 'ai-failclosed-update'
$BatchSize     = 50

# 不要 geosite-bing、Apple-AI：它们夹带 Bing 搜索、iCloud 等非 AI 服务。
$Categories = @('category-ai-!cn', 'openai', 'anthropic', 'google-deepmind')

# 计划任务以 SYSTEM 运行、不走用户的系统代理，raw.githubusercontent.com 在国内常不通，所以要有镜像。
$Mirrors = @(
    'https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/meta/geo/geosite/{0}.list',
    'https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@meta/geo/geosite/{0}.list',
    'https://fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@meta/geo/geosite/{0}.list'
)

# 健全性检查：缺任何一个或总数过少，说明上游出错或镜像返回了错误页，此时保留旧规则。
$MustContain = @('chatgpt.com', 'openai.com', 'claude.ai', 'anthropic.com', 'gemini.google.com')
$MinDomains  = 150

$BrowserPolicyKeys = @(
    'HKLM:\SOFTWARE\Policies\Google\Chrome',
    'HKLM:\SOFTWARE\Policies\Microsoft\Edge'
)

# 这个键存在时，组策略下发的 NRPT 会整体取代本地规则，本脚本建的规则全部不生效。
$GpoNrptKey = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\DNSClient\DnsPolicyConfig'

# ---------------- 通用函数 ----------------
function Test-IsAdmin {
    $p = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Assert-Admin {
    if (-not (Test-IsAdmin)) {
        throw '需要管理员权限：请在“以管理员身份运行”的 PowerShell 中执行。'
    }
}

function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    if ($Level -eq 'ERROR') { Write-Host $line -ForegroundColor Red }
    elseif ($Level -eq 'WARN') { Write-Host $line -ForegroundColor Yellow }
    else { Write-Host $line }
    # 只有安装后才写日志文件；未安装时直接运行 -Update 不在 ProgramData 留下目录。
    if (Test-Path $InstallDir) {
        try {
            Add-Content -Path $LogFile -Value $line -Encoding UTF8
            $all = @(Get-Content -Path $LogFile -Encoding UTF8)
            if ($all.Count -gt 1000) { $all[-500..-1] | Set-Content -Path $LogFile -Encoding UTF8 }
        } catch { }
    }
}

function Assert-NoGpoNrpt {
    if (Test-Path $GpoNrptKey) {
        throw "检测到组策略下发的 NRPT（$GpoNrptKey），本地 NRPT 规则会整体失效，已中止。"
    }
}

# ---------------- 清单 ----------------
function Get-ListText {
    param([string]$Category)
    $errors = @()
    foreach ($tpl in $Mirrors) {
        $url = $tpl -f $Category
        try {
            $resp = Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 30
            # 按字节自行解码：5.1 遇到响应头缺 charset 时会按 ISO-8859-1 解码。
            return [Text.Encoding]::UTF8.GetString($resp.RawContentStream.ToArray())
        } catch {
            $errors += "$url -> $($_.Exception.Message)"
        }
    }
    throw "下载 $Category 失败：`n  " + ($errors -join "`n  ")
}

function Get-AiDomains {
    # 只保留合法的 LDH 域名；正则、关键字等其他写法直接丢弃。
    $valid = '^(?=.{1,253}$)(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{0,61}[a-z0-9]$'
    $set = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($c in $Categories) {
        $text = Get-ListText -Category $c
        # 上游有的文件末尾没有换行，所以按任意换行拆分，而不是逐行读流。
        $count = 0
        foreach ($raw in ($text -split "\r?\n")) {
            $d = $raw.Trim().ToLowerInvariant()
            if ($d -eq '' -or $d.StartsWith('#')) { continue }
            if ($d.StartsWith('+.')) { $d = $d.Substring(2) }
            if ($d -notmatch $valid) { continue }
            if ($set.Add($d)) { $count++ }
        }
        Write-Log "${c}：新增 $count 个域名"
    }

    $missing = @($MustContain | Where-Object { -not $set.Contains($_) })
    if ($missing.Count -gt 0) { throw "健全性检查失败：清单缺少 $($missing -join ', ')，保留旧规则。" }
    if ($set.Count -lt $MinDomains) { throw "健全性检查失败：只有 $($set.Count) 个域名（少于 $MinDomains），保留旧规则。" }

    return @($set | Sort-Object)
}

function ConvertTo-Namespaces {
    param([string[]]$Domains)
    # NRPT 里 ".x" 只匹配子域，"x" 只匹配本身，两条都要，否则 claude.ai 这类裸域名会漏。
    $ns = foreach ($d in $Domains) { ".$d"; $d }
    return @($ns)
}

# ---------------- NRPT 规则 ----------------
function Get-OurRules {
    return @(Get-DnsClientNrptRule | Where-Object { $_.Comment -eq $RuleComment })
}

function Test-RulesUpToDate {
    param([string[]]$Namespaces)
    $rules = @(Get-OurRules)
    if ($rules.Count -eq 0) { return $false }
    foreach ($r in $rules) {
        $ns = @($r.NameServers)
        if ($ns.Count -ne 1 -or $ns[0] -ne $NameServer) { return $false }
    }
    $current = @($rules | ForEach-Object { $_.Namespace } | ForEach-Object { $_.ToLowerInvariant() } | Sort-Object -Unique)
    $wanted  = @($Namespaces | ForEach-Object { $_.ToLowerInvariant() } | Sort-Object -Unique)
    if ($current.Count -ne $wanted.Count) { return $false }
    return -not (Compare-Object -ReferenceObject $current -DifferenceObject $wanted -SyncWindow 0)
}

function Set-AiRules {
    param([string[]]$Namespaces)
    if (Test-RulesUpToDate -Namespaces $Namespaces) {
        Write-Log "规则未变化（$($Namespaces.Count) 个命名空间），不重建。"
        return
    }

    # 先建新规则再删旧规则：中间任何时刻都有规则生效，不会出现可直连的空窗。
    $old = @(Get-OurRules | ForEach-Object { $_.Name })
    $new = @()
    try {
        for ($i = 0; $i -lt $Namespaces.Count; $i += $BatchSize) {
            $end = [Math]::Min($i + $BatchSize, $Namespaces.Count) - 1
            $batch = $Namespaces[$i..$end]
            $rule = Add-DnsClientNrptRule -Namespace $batch -NameServers $NameServer -Comment $RuleComment -PassThru
            $new += $rule.Name
        }
    } catch {
        foreach ($n in $new) { Remove-DnsClientNrptRule -Name $n -Force -ErrorAction SilentlyContinue }
        throw "建规则失败，已回滚新规则、保留旧规则：$($_.Exception.Message)"
    }
    foreach ($n in $old) { Remove-DnsClientNrptRule -Name $n -Force }
    Clear-DnsClientCache
    Write-Log "已重建规则：$($new.Count) 条，$($Namespaces.Count) 个命名空间（删除旧规则 $($old.Count) 条）。"
}

function Remove-AiRules {
    $rules = @(Get-OurRules)
    foreach ($r in $rules) { Remove-DnsClientNrptRule -Name $r.Name -Force }
    Clear-DnsClientCache
    Write-Host "已删除 $($rules.Count) 条 NRPT 规则。"
}

# ---------------- 防火墙兜底 ----------------
function Get-OffTunLocalRanges {
    # “本地地址不是 TUN 地址”：Windows 防火墙没有“取反”，只能写成 TUN 地址两侧的两段区间。
    $b = ([Net.IPAddress]::Parse($TunAddress)).GetAddressBytes()
    [Array]::Reverse($b)
    $n = [BitConverter]::ToUInt32($b, 0)
    $toIp = { param([uint32]$v) $x = [BitConverter]::GetBytes($v); [Array]::Reverse($x); ([Net.IPAddress]$x).ToString() }
    return @(('0.0.0.0-' + (& $toIp ($n - 1))), ((& $toIp ($n + 1)) + '-255.255.255.255'))
}

function Set-FwRules {
    $ranges = Get-OffTunLocalRanges
    $existing = @(Get-NetFirewallRule -Group $FwGroup -ErrorAction SilentlyContinue)
    if ($existing.Count -eq 2) {
        $ok = $true
        foreach ($r in $existing) {
            $a = $r | Get-NetFirewallAddressFilter
            if ($r.Enabled -ne 'True' -or $r.Action -ne 'Block' -or (@($a.RemoteAddress) -join ',') -ne $NameServer -or
                (@($a.LocalAddress) -join ',') -ne ($ranges -join ',')) { $ok = $false }
        }
        if ($ok) { return }
    }
    $existing | Remove-NetFirewallRule
    foreach ($proto in 'UDP', 'TCP') {
        New-NetFirewallRule -Group $FwGroup -DisplayName "ai-failclosed: 拦截非 TUN 发往 $NameServer 的 DNS ($proto)" `
            -Description 'Verge 不在线时防止 AI 域名查询从物理网卡发往 198.18.0.2 被所在网络劫持应答' `
            -Direction Outbound -Action Block -Profile Any -Protocol $proto -RemotePort 53 `
            -RemoteAddress $NameServer -LocalAddress $ranges | Out-Null
    }
    Write-Log "已建防火墙规则（组 $FwGroup）：本地地址 $($ranges -join ' / ') 发往 ${NameServer}:53 一律拦截。"
}

function Remove-FwRules {
    $rules = @(Get-NetFirewallRule -Group $FwGroup -ErrorAction SilentlyContinue)
    $rules | Remove-NetFirewallRule
    Write-Host "已删除 $($rules.Count) 条防火墙规则。"
}

function Invoke-UpdateRules {
    Assert-NoGpoNrpt
    # 防火墙规则先于 NRPT 建：任何时刻只要 NRPT 指向 198.18.0.2，离线兜底就已在位。
    Set-FwRules
    $domains = Get-AiDomains
    Write-Log "清单共 $($domains.Count) 个域名。"
    Set-AiRules -Namespaces (ConvertTo-Namespaces -Domains $domains)
}

# ---------------- 浏览器 DoH 策略 ----------------
function Set-BrowserDohOff {
    foreach ($k in $BrowserPolicyKeys) {
        # -Force 只用在键不存在时（用来连带创建 Google 这类父键）：对已存在的键用 -Force 会清空里面已有的其他策略值。
        if (-not (Test-Path $k)) { New-Item -Path $k -Force | Out-Null }
        New-ItemProperty -Path $k -Name 'DnsOverHttpsMode' -Value 'off' -PropertyType String -Force | Out-Null
        Write-Host "已设置 $k\DnsOverHttpsMode = off"
    }
}

function Remove-BrowserDohOff {
    foreach ($k in $BrowserPolicyKeys) {
        if (-not (Test-Path $k)) { continue }
        Remove-ItemProperty -Path $k -Name 'DnsOverHttpsMode' -ErrorAction SilentlyContinue
        $item = Get-Item $k
        # 键里没有别的策略时才删键，免得误删其他软件或管理员设的策略。
        if ($item.ValueCount -eq 0 -and $item.SubKeyCount -eq 0) { Remove-Item $k }
        Write-Host "已撤销 $k\DnsOverHttpsMode"
    }
}

# ---------------- 计划任务 ----------------
function Register-UpdateTask {
    $arg = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -Update' -f $InstalledPath
    $action    = New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -Argument $arg
    $trigger   = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Monday -At '10:30'
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    # 笔记本经常关机或离线：StartWhenAvailable 补跑错过的周期，失败后每小时重试，最多 3 次。
    $settings  = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
                    -RestartCount 3 -RestartInterval (New-TimeSpan -Hours 1) -ExecutionTimeLimit (New-TimeSpan -Minutes 15) `
                    -MultipleInstances IgnoreNew
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings `
        -Description '每周更新 ai-failclosed 的 AI 域名 NRPT 规则' -Force | Out-Null
    Write-Host "已创建计划任务 $TaskName（SYSTEM，每周一 10:30）。"
}

# ---------------- 各模式 ----------------
function Invoke-Install {
    Assert-Admin
    Assert-NoGpoNrpt

    if (-not (Test-Path $InstallDir)) { New-Item -ItemType Directory -Path $InstallDir | Out-Null }
    # 计划任务以 SYSTEM 执行这个副本，目录只允许管理员和 SYSTEM 写，防止普通用户改脚本提权。
    & icacls.exe $InstallDir /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-32-545:(OI)(CI)RX' | Out-Null
    if ($PSCommandPath -ne $InstalledPath) {
        Copy-Item -Path $PSCommandPath -Destination $InstalledPath -Force
    }
    Write-Log "已安装到 $InstalledPath"

    Invoke-UpdateRules
    Set-BrowserDohOff
    Register-UpdateTask

    if (-not (Get-NetIPAddress -IPAddress $TunAddress -ErrorAction SilentlyContinue)) {
        Write-Log "本机目前没有 TUN 地址 $TunAddress：Verge 未开 TUN，或 TUN 地址与脚本常量不一致，AI 域名会解析失败。" 'WARN'
    }
    Write-Host ''
    Write-Host '安装完成。用 -Status 查看效果。'
}

function Invoke-Update {
    Assert-Admin
    try {
        Invoke-UpdateRules
    } catch {
        Write-Log $_.Exception.Message 'ERROR'
        exit 1
    }
}

function Invoke-Uninstall {
    Assert-Admin
    Remove-AiRules
    Remove-FwRules
    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        Write-Host "已删除计划任务 $TaskName。"
    }
    Remove-BrowserDohOff
    if (Test-Path $InstallDir) {
        Remove-Item -Path $InstallDir -Recurse -Force
        Write-Host "已删除 $InstallDir。"
    }
    Write-Host '卸载完成。'
}

function Invoke-Status {
    if (Test-Path $GpoNrptKey) {
        Write-Host "警告：存在组策略 NRPT（$GpoNrptKey），本地规则不生效！" -ForegroundColor Red
    }

    $rules = @(Get-OurRules)
    $nsCount = ($rules | ForEach-Object { @($_.Namespace).Count } | Measure-Object -Sum).Sum
    Write-Host "== NRPT 规则：$($rules.Count) 条，$([int]$nsCount) 个命名空间（Comment=$RuleComment）"

    Write-Host '== 防火墙兜底'
    $fw = @(Get-NetFirewallRule -Group $FwGroup -ErrorAction SilentlyContinue)
    $fwOn = @($fw | Where-Object { $_.Enabled -eq 'True' })
    $c = if ($fwOn.Count -eq 2) { 'Gray' } else { 'Yellow' }
    Write-Host ('   规则 {0} 条，启用 {1} 条（应为 2）' -f $fw.Count, $fwOn.Count) -ForegroundColor $c
    $off = @(Get-NetFirewallProfile | Where-Object { -not $_.Enabled } | ForEach-Object { $_.Name })
    if ($off) { Write-Host "   警告：防火墙配置文件 $($off -join ', ') 已关闭，离线兜底在这些网络上无效！" -ForegroundColor Red }

    Write-Host "== TUN（DNS 服务器 $NameServer）"
    $tun = Get-NetIPAddress -IPAddress $TunAddress -ErrorAction SilentlyContinue
    if ($tun) {
        $src = (Find-NetRoute -RemoteIPAddress $NameServer -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress } | Select-Object -First 1).IPAddress
        "   $TunAddress 在网卡 $($tun.InterfaceAlias) 上；发往 $NameServer 的源地址 $src"
        if ($src -ne $TunAddress) { Write-Host '   警告：查询不会从 TUN 地址发出，会被防火墙规则拦下。' -ForegroundColor Yellow }
    } else {
        Write-Host "   本机没有 $TunAddress（TUN 未开或地址不一致）：AI 域名会解析失败" -ForegroundColor Yellow
    }

    Write-Host '== 解析结果（198.18.x.x 为 fake-ip）'
    foreach ($n in 'chatgpt.com', 'api.anthropic.com', 'claude.ai', 'www.baidu.com') {
        try {
            $ips = @(Resolve-DnsName -Name $n -Type A -DnsOnly -QuickTimeout -ErrorAction Stop |
                     Where-Object { $_.Type -eq 'A' } | ForEach-Object { $_.IPAddress })
            $txt = if ($ips) { $ips -join ', ' } else { '（无 A 记录）' }
        } catch {
            $txt = "解析失败：$($_.Exception.Message)"
        }
        '   {0,-20} {1}' -f $n, $txt
    }

    Write-Host '== 计划任务'
    $t = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($t) {
        $i = $t | Get-ScheduledTaskInfo
        '   状态 {0}；上次运行 {1}（结果 0x{2:X}）；下次运行 {3}' -f $t.State, $i.LastRunTime, $i.LastTaskResult, $i.NextRunTime
    } else {
        '   未安装'
    }

    Write-Host '== 浏览器 DoH 策略'
    foreach ($k in $BrowserPolicyKeys) {
        $v = (Get-ItemProperty -Path $k -Name 'DnsOverHttpsMode' -ErrorAction SilentlyContinue)
        '   {0} = {1}' -f $k, $(if ($v) { $v.DnsOverHttpsMode } else { '（未设置）' })
    }

    Write-Host '== 日志（最后 10 行）'
    if (Test-Path $LogFile) { Get-Content -Path $LogFile -Encoding UTF8 -Tail 10 | ForEach-Object { "   $_" } } else { '   无' }
}

# ---------------- 入口 ----------------
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

switch ($PSCmdlet.ParameterSetName) {
    'Install'   { Invoke-Install }
    'Update'    { Invoke-Update }
    'Uninstall' { Invoke-Uninstall }
    default     { Invoke-Status }
}
