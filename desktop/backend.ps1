param(
    [string]$Action = 'status',
    [string]$Proxy = '',
    [string]$Payload = '',
    [string]$AppExe = ''
)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = New-Object Text.UTF8Encoding($false)
$OutputEncoding = [Console]::OutputEncoding

# 启用 TLS 1.2（及系统支持时的 TLS 1.3），避免 Windows PowerShell 5.1 默认旧协议导致 HTTPS 握手失败
try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor 3072 } catch {}
try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor 12288 } catch {}

$keys = @('HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'NO_PROXY', 'NODE_USE_ENV_PROXY')
$dataDir = Join-Path $env:LOCALAPPDATA 'ProxyHelper'
[IO.Directory]::CreateDirectory($dataDir) | Out-Null
$envPath = Join-Path $HOME '.codex\.env'
$runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$historyPath = Join-Path $dataDir 'history.log'
$startupScriptPath = Join-Path $dataDir 'Set-ProxyEnv.ps1'
$appListPath = Join-Path $dataDir 'applications.json'
$launchersDir = Join-Path $dataDir 'AppLaunchers'

$opts = @{}
if ($Payload) {
    try {
        $parsed = $Payload | ConvertFrom-Json
        foreach ($p in $parsed.PSObject.Properties) { $opts[$p.Name] = $p.Value }
    } catch {}
}

function Normalize-Proxy([string]$raw) {
    if (-not $raw) { return '' }
    $s = $raw.Trim().TrimEnd('/')
    if (-not $s) { return '' }
    if ($s -notmatch '://') { $s = 'http://' + $s }
    return $s
}

function Test-ProxyUri([string]$raw) {
    $u = $null
    if (-not [Uri]::TryCreate($raw, [UriKind]::Absolute, [ref]$u)) { return $false }
    if ($u.Scheme -ne 'http' -or $raw -notmatch ':\d+/?$' -or $u.Port -lt 1 -or $u.Port -gt 65535) { return $false }
    if ($u.UserInfo -or $u.Query -or $u.Fragment -or $u.AbsolutePath -ne '/') { return $false }
    return $true
}

function Write-History([string]$msg) {
    $line = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + '  ' + ($msg -replace '[\r\n]+', ' | ')
    Add-Content -LiteralPath $historyPath -Encoding UTF8 -Value $line
}

function Broadcast-Environment {
    if (-not ('ProxyEnvBroadcaster' -as [type])) {
        Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class ProxyEnvBroadcaster {
    [DllImport("user32.dll", CharSet = CharSet.Auto, SetLastError = true)]
    public static extern IntPtr SendMessageTimeout(IntPtr hWnd, uint Msg, UIntPtr wParam, string lParam, uint fuFlags, uint uTimeout, out UIntPtr lpdwResult);
}
'@
    }
    $res = [UIntPtr]::Zero
    [void][ProxyEnvBroadcaster]::SendMessageTimeout([IntPtr]0xffff, 0x001A, [UIntPtr]::Zero, 'Environment', 2, 2500, [ref]$res)
}

function Parse-EnvFile {
    $map = @{}
    if (Test-Path -LiteralPath $envPath) {
        foreach ($line in [IO.File]::ReadAllLines($envPath)) {
            if ($line -match '^\s*(?:export\s+)?(?i:(HTTP_PROXY|HTTPS_PROXY|ALL_PROXY|NO_PROXY|NODE_USE_ENV_PROXY))\s*=\s*(.*)$') {
                $k = $Matches[1].ToUpperInvariant()
                $v = $Matches[2].Trim()
                if (($v.StartsWith('"') -and $v.EndsWith('"')) -or ($v.StartsWith("'") -and $v.EndsWith("'"))) {
                    if ($v.Length -ge 2) { $v = $v.Substring(1, $v.Length - 2) }
                }
                $map[$k] = $v
            }
        }
    }
    return $map
}

function Probe-HttpConnect([string]$proxyUrl, [int]$timeoutMs = 700) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        $u = [Uri]$proxyUrl
        $targetHost = if ($u.Host -eq 'localhost') { '127.0.0.1' } else { $u.Host }
        $client = New-Object Net.Sockets.TcpClient
        try {
            $iar = $client.BeginConnect($targetHost, $u.Port, $null, $null)
            if (-not $iar.AsyncWaitHandle.WaitOne($timeoutMs, $false)) {
                return @{ tcpOk = $false; tcpMs = [int]$sw.ElapsedMilliseconds; connectOk = $false; detail = "本地端口连接超时 ($targetHost`:$($u.Port))" }
            }
            $client.EndConnect($iar)
            $tcpMs = [int]$sw.ElapsedMilliseconds
            $stream = $client.GetStream()
            $stream.ReadTimeout = 1400
            $stream.WriteTimeout = 1400
            $reqBytes = [Text.Encoding]::ASCII.GetBytes("CONNECT example.com:443 HTTP/1.1`r`nHost: example.com:443`r`nProxy-Connection: close`r`n`r`n")
            $stream.Write($reqBytes, 0, $reqBytes.Length)
            $buf = New-Object byte[] 512
            $read = $stream.Read($buf, 0, $buf.Length)
            if ($read -le 0) {
                return @{ tcpOk = $true; tcpMs = $tcpMs; connectOk = $false; detail = '端口无 HTTP 响应（可能为纯 SOCKS 端口）' }
            }
            $reply = [Text.Encoding]::ASCII.GetString($buf, 0, $read)
            $firstLine = ($reply -split '\r?\n')[0].Trim()
            if ($firstLine -match '^HTTP/1\.[01]\s+200\b') {
                return @{ tcpOk = $true; tcpMs = $tcpMs; connectOk = $true; detail = $firstLine }
            }
            return @{ tcpOk = $true; tcpMs = $tcpMs; connectOk = $false; detail = "非 HTTP CONNECT 代理：$firstLine" }
        } finally {
            $client.Close()
        }
    } catch {
        return @{ tcpOk = $false; tcpMs = [int]$sw.ElapsedMilliseconds; connectOk = $false; detail = $_.Exception.GetBaseException().Message }
    }
}

function Run-StagedTest([string]$proxyUrl, [bool]$checkOpenAI = $true) {
    $totalSw = [Diagnostics.Stopwatch]::StartNew()
    $stages = @()
    $p = Probe-HttpConnect $proxyUrl 1200
    $stages += @{
        name = '1. 本地代理端口 TCP 连通'
        passed = [bool]$p.tcpOk
        detail = if ($p.tcpOk) { '端口监听正常并已建立 TCP 连接' } else { $p.detail }
        latencyMs = $p.tcpMs
    }
    if (-not $p.tcpOk) {
        return @{ ok = $false; summary = "本地端口不可达：$($p.detail)"; totalMs = [int]$totalSw.ElapsedMilliseconds; stages = $stages }
    }
    $stages += @{
        name = '2. HTTP CONNECT 隧道握手'
        passed = [bool]$p.connectOk
        detail = if ($p.connectOk) { "代理握手通过 ($($p.detail))" } else { $p.detail }
        latencyMs = $null
    }
    if (-not $p.connectOk) {
        return @{ ok = $false; summary = "协议握手未通过：$($p.detail)"; totalMs = [int]$totalSw.ElapsedMilliseconds; stages = $stages }
    }

    $httpsSw = [Diagnostics.Stopwatch]::StartNew()
    $httpsOk = $false
    $httpsTarget = ''
    $httpsErr = ''
    foreach ($t in @('https://example.com', 'https://www.microsoft.com')) {
        try {
            $req = [Net.HttpWebRequest][Net.WebRequest]::Create($t)
            $req.Proxy = New-Object Net.WebProxy($proxyUrl)
            $req.Timeout = 6000
            $req.ReadWriteTimeout = 6000
            $req.KeepAlive = $false
            $resp = $req.GetResponse()
            $resp.Close()
            $httpsOk = $true
            $httpsTarget = $t
            break
        } catch {
            $httpsErr = $_.Exception.GetBaseException().Message
        }
    }
    $stages += @{
        name = '3. 外网 HTTPS 链路验证'
        passed = $httpsOk
        detail = if ($httpsOk) { "HTTPS 访问正常 ($httpsTarget)" } else { "外网 HTTPS 失败：$httpsErr" }
        latencyMs = [int]$httpsSw.ElapsedMilliseconds
    }

    if ($httpsOk -and $checkOpenAI) {
        $oaSw = [Diagnostics.Stopwatch]::StartNew()
        $oaCode = 0
        try {
            $oaReq = [Net.HttpWebRequest][Net.WebRequest]::Create('https://api.openai.com/v1/models')
            $oaReq.Proxy = New-Object Net.WebProxy($proxyUrl)
            $oaReq.Timeout = 5000
            $oaReq.KeepAlive = $false
            $oaResp = [Net.HttpWebResponse]$oaReq.GetResponse()
            $oaCode = [int]$oaResp.StatusCode
            $oaResp.Close()
        } catch [Net.WebException] {
            if ($_.Exception.Response) {
                $oaCode = [int]([Net.HttpWebResponse]$_.Exception.Response).StatusCode
                $_.Exception.Response.Close()
            }
        } catch {}
        $oaOk = ($oaCode -ge 200 -and $oaCode -lt 500)
        $stages += @{
            name = '4. OpenAI API 节点可达性'
            passed = $oaOk
            detail = if ($oaOk) { "TLS 握手与路由可达 (HTTP $oaCode)" } else { '未能连通 api.openai.com（请检查分流规则或节点地区）' }
            latencyMs = [int]$oaSw.ElapsedMilliseconds
        }
    }

    $totalMs = [int]$totalSw.ElapsedMilliseconds
    $summary = if ($httpsOk) { "代理连接测试通过（总耗时 $totalMs ms）。" } else { 'HTTP 隧道已建立，但外网 HTTPS 访问失败，请检查节点或分流规则。' }
    return @{ ok = $httpsOk; summary = $summary; totalMs = $totalMs; stages = $stages }
}

function Discover-Candidates([bool]$probePorts = $true) {
    $raw = New-Object 'System.Collections.Generic.List[object]'
    $seen = @{}
    $addCandidate = {
        param([string]$u, [string]$src)
        $n = Normalize-Proxy $u
        if ($n -and (Test-ProxyUri $n) -and -not $seen.ContainsKey($n)) {
            $seen[$n] = $true
            $raw.Add(@{ url = $n; source = $src })
        }
    }

    $settings = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction SilentlyContinue
    if ($settings -and $settings.ProxyEnable -eq 1 -and $settings.ProxyServer) {
        $srv = [string]$settings.ProxyServer
        if ($srv -match '(?:^|;)https?=([^;]+)') { & $addCandidate ('http://' + $Matches[1]) '系统代理' }
        elseif ($srv -notmatch '=') { & $addCandidate $srv '系统代理' }
    }

    foreach ($scope in @('User', 'Machine')) {
        foreach ($k in @('HTTPS_PROXY', 'HTTP_PROXY', 'ALL_PROXY')) {
            $val = [Environment]::GetEnvironmentVariable($k, $scope)
            if ($val) { & $addCandidate $val $(if ($scope -eq 'User') { '用户环境' } else { '系统环境' }) }
        }
    }

    $envMap = Parse-EnvFile
    foreach ($k in @('HTTP_PROXY', 'HTTPS_PROXY')) {
        if ($envMap[$k]) { & $addCandidate $envMap[$k] 'Codex .env' }
    }

    if ($probePorts) {
        # 使用高性能 .NET IPGlobalProperties (<2ms) 替代缓慢的 Get-NetTCPConnection CIM 查询
        $activePorts = @{}
        try {
            foreach ($ep in [Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners()) {
                if ($ep.Address.ToString() -in @('127.0.0.1', '0.0.0.0', '::', '::1')) {
                    $activePorts[[int]$ep.Port] = $true
                }
            }
        } catch {}
        foreach ($commonPort in @(7890, 7891, 7897, 10808, 10809, 6152, 1087, 20171)) {
            if ($activePorts.ContainsKey($commonPort)) {
                & $addCandidate "http://127.0.0.1:$commonPort" '本地监听端口'
            }
        }
    }

    $results = @()
    foreach ($item in ($raw | Select-Object -First 12)) {
        $reach = if ($probePorts) { $pr = Probe-HttpConnect $item.url 260; ($pr.tcpOk -and $pr.connectOk) } else { $false }
        $results += @{ url = $item.url; source = $item.source; reachable = [bool]$reach }
    }
    return $results
}

function Save-UserAndEnv([bool]$remove, [string]$proxyUrl) {
    $backupUser = @{}
    foreach ($k in $keys) { $backupUser[$k] = [Environment]::GetEnvironmentVariable($k, 'User') }
    $hasAnyUser = ($backupUser.Values | Where-Object { $_ }).Count -gt 0
    if ($hasAnyUser) {
        $backupUser | ConvertTo-Json | Set-Content -Encoding UTF8 (Join-Path $dataDir ('user-env-backup-' + [Guid]::NewGuid() + '.json'))
    }

    if (-not $remove -or (Test-Path -LiteralPath $envPath)) {
        [IO.Directory]::CreateDirectory((Split-Path $envPath)) | Out-Null
        $lines = @()
        if (Test-Path -LiteralPath $envPath) {
            Copy-Item -LiteralPath $envPath -Destination "$envPath.backup-$([Guid]::NewGuid())"
            $lines = @([IO.File]::ReadAllLines($envPath) | Where-Object {
                $_ -notmatch '^\s*(?:export\s+)?(?i:HTTP_PROXY|HTTPS_PROXY|ALL_PROXY|NO_PROXY|NODE_USE_ENV_PROXY)\s*='
            })
        }
        if (-not $remove) {
            foreach ($k in $keys) {
                $v = if ($k -eq 'NO_PROXY') { 'localhost,127.0.0.1,::1' } elseif ($k -eq 'NODE_USE_ENV_PROXY') { '1' } else { $proxyUrl }
                $lines += "$k=$v"
            }
        }
        $content = if ($lines.Count -gt 0) { ($lines -join "`r`n") + "`r`n" } else { '' }
        [IO.File]::WriteAllText($envPath, $content, (New-Object Text.UTF8Encoding($false)))
    }

    foreach ($k in $keys) {
        $v = if ($remove) { $null } elseif ($k -eq 'NO_PROXY') { 'localhost,127.0.0.1,::1' } elseif ($k -eq 'NODE_USE_ENV_PROXY') { '1' } else { $proxyUrl }
        [Environment]::SetEnvironmentVariable($k, $v, 'User')
        [Environment]::SetEnvironmentVariable($k, $v, 'Process')
    }
}

function Save-MachineEnv([bool]$remove, [string]$proxyUrl) {
    $values = [ordered]@{}
    foreach ($k in $keys) {
        $values[$k] = if ($remove) { '' } elseif ($k -eq 'NO_PROXY') { 'localhost,127.0.0.1,::1' } elseif ($k -eq 'NODE_USE_ENV_PROXY') { '1' } else { $proxyUrl }
    }
    $payloadB64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes((@{ remove = $remove; values = $values } | ConvertTo-Json -Compress)))
    $code = @'
$ErrorActionPreference = 'Stop'
try {
    $data = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('__PAYLOAD__')) | ConvertFrom-Json
    $keys = @('HTTP_PROXY','HTTPS_PROXY','ALL_PROXY','NO_PROXY','NODE_USE_ENV_PROXY')
    $backup = @{}
    foreach ($k in $keys) { $backup[$k] = [Environment]::GetEnvironmentVariable($k, 'Machine') }
    $backup | ConvertTo-Json | Set-Content -Encoding UTF8 (Join-Path $env:ProgramData ('ProxyHelper-machine-backup-' + [Guid]::NewGuid() + '.json'))
    foreach ($p in $data.values.PSObject.Properties) {
        $val = if ($data.remove) { $null } else { [string]$p.Value }
        [Environment]::SetEnvironmentVariable($p.Name, $val, 'Machine')
    }
    exit 0
} catch { exit 1 }
'@
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($code.Replace('__PAYLOAD__', $payloadB64)))
    $proc = Start-Process -FilePath "$PSHOME\powershell.exe" -ArgumentList @('-NoProfile', '-EncodedCommand', $encoded) -Verb RunAs -WindowStyle Hidden -PassThru -Wait
    if ($proc.ExitCode -ne 0) { throw '系统全局环境变量写入未完成（可能拒绝了管理员 UAC 授权）' }
}

function Install-Startup([string]$proxyUrl) {
    $values = [ordered]@{ HTTP_PROXY = $proxyUrl; HTTPS_PROXY = $proxyUrl; ALL_PROXY = $proxyUrl; NO_PROXY = 'localhost,127.0.0.1,::1'; NODE_USE_ENV_PROXY = '1' }
    $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($values | ConvertTo-Json -Compress)))
    if (Test-Path -LiteralPath $startupScriptPath) {
        Copy-Item -LiteralPath $startupScriptPath -Destination "$startupScriptPath.backup-$([Guid]::NewGuid())"
    }
    $body = @'
$ErrorActionPreference = 'Stop'
$v = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('__VALUES__')) | ConvertFrom-Json
foreach ($p in $v.PSObject.Properties) {
    [Environment]::SetEnvironmentVariable($p.Name, [string]$p.Value, 'User')
    [Environment]::SetEnvironmentVariable($p.Name, [string]$p.Value, 'Process')
}
'@
    [IO.File]::WriteAllText($startupScriptPath, $body.Replace('__VALUES__', $b64), (New-Object Text.UTF8Encoding($true)))
    if (-not (Test-Path $runKey)) { New-Item -Path $runKey -Force | Out-Null }
    $old = Get-ItemProperty -Path $runKey -ErrorAction SilentlyContinue
    if ($old -and ($old.PSObject.Properties.Name -contains 'ProxyHelper')) {
        [IO.File]::WriteAllText((Join-Path $dataDir ('Run-backup-' + [Guid]::NewGuid() + '.txt')), [string]$old.ProxyHelper)
    }
    $cmd = '"' + "$PSHOME\powershell.exe" + '" -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $startupScriptPath + '"'
    New-ItemProperty -Path $runKey -Name 'ProxyHelper' -Value $cmd -PropertyType String -Force | Out-Null
}

function Remove-StartupEntry {
    $old = Get-ItemProperty -Path $runKey -ErrorAction SilentlyContinue
    if ($old -and ($old.PSObject.Properties.Name -contains 'ProxyHelper')) {
        [IO.File]::WriteAllText((Join-Path $dataDir ('Run-backup-' + [Guid]::NewGuid() + '.txt')), [string]$old.ProxyHelper)
        Remove-ItemProperty -Path $runKey -Name 'ProxyHelper' -ErrorAction SilentlyContinue
    }
    if (Test-Path -LiteralPath $startupScriptPath) {
        Copy-Item -LiteralPath $startupScriptPath -Destination "$startupScriptPath.backup-$([Guid]::NewGuid())"
        Remove-Item -LiteralPath $startupScriptPath -Force
    }
}

function Get-AllBackups {
    $specs = @(
        @{ Dir = (Join-Path $HOME '.codex'); Pattern = '.env.backup-*'; Kind = 'Codex .env' },
        @{ Dir = $dataDir; Pattern = 'user-env-backup-*.json'; Kind = '用户环境变量快照' },
        @{ Dir = $env:ProgramData; Pattern = 'ProxyHelper-machine-backup-*.json'; Kind = '系统全局环境快照' },
        @{ Dir = $dataDir; Pattern = 'Set-ProxyEnv.ps1.backup-*'; Kind = '登录恢复脚本' },
        @{ Dir = $dataDir; Pattern = 'Run-backup-*.txt'; Kind = '注册表启动项' }
    )
    $list = @()
    foreach ($s in $specs) {
        if ($s.Dir -and (Test-Path -LiteralPath $s.Dir)) {
            foreach ($f in (Get-ChildItem -LiteralPath $s.Dir -Filter $s.Pattern -File -Force -ErrorAction SilentlyContinue)) {
                if (-not ($f.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                    $list += [pscustomobject]@{
                        path = $f.FullName
                        name = $f.Name
                        kind = $s.Kind
                        date = $f.CreationTime.ToString('yyyy-MM-dd HH:mm:ss')
                        ticks = $f.CreationTimeUtc.Ticks
                        size = [int64]$f.Length
                    }
                }
            }
        }
    }
    return @($list | Sort-Object -Property ticks -Descending)
}

function Restore-SingleBackup([string]$targetPath) {
    $allowed = @(Get-AllBackups | ForEach-Object { $_.path })
    if ($allowed -notcontains $targetPath) { throw '非法或不存在的备份文件路径' }
    $file = Get-Item -LiteralPath $targetPath -Force
    if ($file.Name -like '.env.backup-*') {
        [IO.Directory]::CreateDirectory((Split-Path $envPath)) | Out-Null
        if (Test-Path -LiteralPath $envPath) { Copy-Item -LiteralPath $envPath -Destination "$envPath.backup-$([Guid]::NewGuid())" }
        Copy-Item -LiteralPath $file.FullName -Destination $envPath -Force
        return '已恢复 Codex .env 配置文件。'
    } elseif ($file.Name -like 'user-env-backup-*.json') {
        $obj = [IO.File]::ReadAllText($file.FullName) | ConvertFrom-Json
        foreach ($k in $keys) {
            $v = if ($obj.PSObject.Properties.Name -contains $k) { $obj.$k } else { $null }
            [Environment]::SetEnvironmentVariable($k, $(if ($v) { [string]$v } else { $null }), 'User')
        }
        Broadcast-Environment
        return '已恢复当前用户环境变量快照。'
    } elseif ($file.Name -like 'ProxyHelper-machine-backup-*.json') {
        $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($file.FullName))
        $code = @'
$ErrorActionPreference = 'Stop'
try {
    $p = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('__PATH__'))
    $obj = [IO.File]::ReadAllText($p) | ConvertFrom-Json
    foreach ($k in @('HTTP_PROXY','HTTPS_PROXY','ALL_PROXY','NO_PROXY','NODE_USE_ENV_PROXY')) {
        $v = if ($obj.PSObject.Properties.Name -contains $k) { $obj.$k } else { $null }
        [Environment]::SetEnvironmentVariable($k, $(if ($v) { [string]$v } else { $null }), 'Machine')
    }
    exit 0
} catch { exit 1 }
'@
        $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($code.Replace('__PATH__', $b64)))
        $proc = Start-Process -FilePath "$PSHOME\powershell.exe" -ArgumentList @('-NoProfile', '-EncodedCommand', $enc) -Verb RunAs -WindowStyle Hidden -PassThru -Wait
        if ($proc.ExitCode -ne 0) { throw '系统级备份恢复失败' }
        Broadcast-Environment
        return '已恢复系统全局环境变量快照。'
    } elseif ($file.Name -like 'Set-ProxyEnv.ps1.backup-*') {
        if (Test-Path -LiteralPath $startupScriptPath) { Copy-Item -LiteralPath $startupScriptPath -Destination "$startupScriptPath.backup-$([Guid]::NewGuid())" }
        Copy-Item -LiteralPath $file.FullName -Destination $startupScriptPath -Force
        return '已恢复登录恢复脚本 Set-ProxyEnv.ps1。'
    } elseif ($file.Name -like 'Run-backup-*.txt') {
        $cmd = [IO.File]::ReadAllText($file.FullName).Trim()
        if (-not (Test-Path $runKey)) { New-Item -Path $runKey -Force | Out-Null }
        New-ItemProperty -Path $runKey -Name 'ProxyHelper' -Value $cmd -PropertyType String -Force | Out-Null
        return '已恢复注册表登录启动项。'
    }
    throw '不支持恢复此备份类型'
}

function Resolve-ChatGPTTarget {
    $cfg = Join-Path $dataDir 'chatgpt-path.txt'
    $alias = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\ChatGPT.exe'
    if (Test-Path -LiteralPath $alias) { return $alias }
    $pkgs = @(Get-AppxPackage -Name '*ChatGPT*' -ErrorAction SilentlyContinue | Sort-Object Version -Descending)
    foreach ($pkg in $pkgs) {
        try {
            $m = Get-AppxPackageManifest -Package $pkg.PackageFullName -ErrorAction Stop
            foreach ($a in @($m.Package.Applications.Application)) {
                $rel = [string]$a.Executable
                if ($rel -and $rel -notmatch '\$') {
                    $cand = Join-Path $pkg.InstallLocation $rel
                    if (Test-Path -LiteralPath $cand) { return $cand }
                }
            }
        } catch {}
    }
    if (Test-Path -LiteralPath $cfg) {
        $saved = [IO.File]::ReadAllText($cfg).Trim()
        if ($saved -and (Test-Path -LiteralPath $saved)) { return $saved }
    }
    foreach ($c in @("$env:LOCALAPPDATA\Programs\ChatGPT\ChatGPT.exe", "$env:ProgramFiles\ChatGPT\ChatGPT.exe")) {
        if (Test-Path -LiteralPath $c) { return $c }
    }
    $entry = @(Get-StartApps -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^ChatGPT(?:\s|$)' -or $_.AppID -match 'ChatGPT' } | Select-Object -First 1)
    if ($entry.Count -and $entry[0].AppID) { return ('store-appid:' + $entry[0].AppID) }
    return ''
}

$actionMessage = '已读取当前代理状态。'
$diagResult = $null
$previewText = $null

try {
    $normProxy = Normalize-Proxy $Proxy
    switch ($Action) {
        'status' {
            $actionMessage = '已刷新系统代理、环境变量与备份状态。'
        }
        'detect' {
            $actionMessage = '已完成本地代理端口扫描。'
        }
        'test' {
            if (-not (Test-ProxyUri $normProxy)) { throw '请输入有效的 http://主机:端口（端口 1–65535，不含账号密码）' }
            $diagResult = Run-StagedTest $normProxy $true
            Write-History "test · $normProxy · $($diagResult.summary)"
            $actionMessage = $diagResult.summary
        }
        'apply' {
            if (-not (Test-ProxyUri $normProxy)) { throw '请输入有效的 http://主机:端口（端口 1–65535，不含账号密码）' }
            $verifyFirst = if ($opts.ContainsKey('verifyFirst')) { [bool]$opts['verifyFirst'] } else { $true }
            $includeMachine = if ($opts.ContainsKey('includeMachine')) { [bool]$opts['includeMachine'] } else { $false }
            $enableStartup = if ($opts.ContainsKey('enableStartup')) { [bool]$opts['enableStartup'] } else { $false }
            if ($verifyFirst) {
                $diagResult = Run-StagedTest $normProxy $false
                if (-not $diagResult.ok) {
                    Write-History "apply-blocked · $normProxy · $($diagResult.summary)"
                    throw "连接验证未通过，未修改现有配置：$($diagResult.summary)"
                }
            }
            Save-UserAndEnv $false $normProxy
            if ($includeMachine) { Save-MachineEnv $false $normProxy }
            if ($enableStartup) { Install-Startup $normProxy } else { Remove-StartupEntry }
            Broadcast-Environment
            $scopeLabel = if ($includeMachine) { '用户 + 系统全局环境' } else { '当前用户环境' }
            $actionMessage = "已同步 $scopeLabel、Codex .env$(if($enableStartup){' 与登录自恢复项'}else{''}) → $normProxy。已运行程序请退出重开。"
            Write-History "apply · $normProxy · $actionMessage"
        }
        'clear' {
            $includeMachine = if ($opts.ContainsKey('includeMachine')) { [bool]$opts['includeMachine'] } else { $false }
            Save-UserAndEnv $true ''
            if ($includeMachine) { Save-MachineEnv $true '' }
            Remove-StartupEntry
            Broadcast-Environment
            $actionMessage = "已备份并清除$(if($includeMachine){'用户与系统全局'}else{'当前用户'})代理变量、Codex .env 代理项与登录恢复项。"
            Write-History "clear · $actionMessage"
        }
        'startup-on' {
            if (-not (Test-ProxyUri $normProxy)) { throw '请先填写有效的 http://主机:端口 地址' }
            Install-Startup $normProxy
            $actionMessage = "已安装并更新登录自恢复启动项（$normProxy）。"
            Write-History "startup-on · $normProxy"
        }
        'startup-off' {
            Remove-StartupEntry
            $actionMessage = '已移除登录自恢复启动项，当前代理变量保持不变。'
            Write-History 'startup-off · 移除登录恢复启动项'
        }
        'app-autostart-on' {
            if (-not $AppExe) { throw '未获取到当前应用程序可执行文件路径' }
            if (-not (Test-Path $runKey)) { New-Item -Path $runKey -Force | Out-Null }
            New-ItemProperty -Path $runKey -Name 'ProxyHelperApp' -Value ('"' + $AppExe + '"') -PropertyType String -Force | Out-Null
            $actionMessage = '已开启登录后自动启动代理配置助手。'
        }
        'app-autostart-off' {
            Remove-ItemProperty -Path $runKey -Name 'ProxyHelperApp' -ErrorAction SilentlyContinue
            $actionMessage = '已关闭登录后自动启动代理配置助手。'
        }
        'preview-backup' {
            $target = [string]$opts['path']
            $allowed = @(Get-AllBackups | ForEach-Object { $_.path })
            if ($allowed -notcontains $target) { throw '无效的备份文件路径' }
            $rawText = [IO.File]::ReadAllText($target)
            $previewText = if ($rawText.Length -gt 6000) { $rawText.Substring(0, 6000) } else { $rawText }
            $actionMessage = '已加载备份预览。'
        }
        'restore-backup' {
            $target = [string]$opts['path']
            $actionMessage = Restore-SingleBackup $target
            Write-History "restore · $([IO.Path]::GetFileName($target)) · $actionMessage"
        }
        'delete-backups' {
            $targets = @($opts['paths'] | ForEach-Object { [string]$_ })
            $allowed = @(Get-AllBackups | ForEach-Object { $_.path })
            $machineTargets = @($targets | Where-Object { $allowed -contains $_ -and [IO.Path]::GetDirectoryName($_) -eq $env:ProgramData })
            $deleted = 0
            foreach ($t in $targets) {
                if (($allowed -contains $t) -and ($machineTargets -notcontains $t)) {
                    Remove-Item -LiteralPath $t -Force
                    $deleted++
                }
            }
            if ($machineTargets.Count -gt 0) {
                $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject @($machineTargets) -Compress)))
                $code = @'
$ErrorActionPreference = 'Stop'
try {
    $arr = @([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('__ARR__')) | ConvertFrom-Json)
    foreach ($p in $arr) {
        $f = Get-Item -LiteralPath $p -Force
        if ($f.DirectoryName -eq $env:ProgramData -and $f.Name -like 'ProxyHelper-machine-backup-*.json') {
            Remove-Item -LiteralPath $f.FullName -Force
        }
    }
    exit 0
} catch { exit 1 }
'@
                $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($code.Replace('__ARR__', $b64)))
                $proc = Start-Process -FilePath "$PSHOME\powershell.exe" -ArgumentList @('-NoProfile', '-EncodedCommand', $enc) -Verb RunAs -WindowStyle Hidden -PassThru -Wait
                foreach ($mt in $machineTargets) { if (-not (Test-Path -LiteralPath $mt)) { $deleted++ } }
            }
            $actionMessage = "已永久删除 $deleted 个备份文件。"
            Write-History "delete-backups · $actionMessage"
        }
        'clear-history' {
            if (Test-Path -LiteralPath $historyPath) { Remove-Item -LiteralPath $historyPath -Force }
            $actionMessage = '已清空操作历史记录。'
        }
        'launch-chatgpt' {
            if (-not (Test-ProxyUri $normProxy)) { throw '请先填写有效的 HTTP 代理地址' }
            [IO.File]::WriteAllText((Join-Path $dataDir 'chatgpt-proxy.txt'), $normProxy)
            $target = Resolve-ChatGPTTarget
            if (-not $target) { throw '未找到已安装的 ChatGPT 桌面端，请确认已安装或使用应用快捷入口添加。' }
            if ($target.StartsWith('store-appid:')) {
                Start-Process explorer.exe -ArgumentList ('shell:AppsFolder\' + $target.Substring(12))
                $actionMessage = '已通过商店入口请求打开 ChatGPT（商店激活建议配合用户/全局代理使用）。'
            } else {
                # 通过独立隐藏 PowerShell 启动器脱离当前管道句柄，避免阻塞后台通信
                $runner = Join-Path $dataDir 'Launch-ChatGPT-Once.ps1'
                $escapedTarget = $target.Replace("'", "''")
                $escapedProxy = $normProxy.Replace("'", "''")
                $runnerCode = @"
`$psi = New-Object Diagnostics.ProcessStartInfo
`$psi.FileName = '$escapedTarget'
`$psi.UseShellExecute = `$false
`$psi.WorkingDirectory = Split-Path '$escapedTarget'
foreach (`$k in @('HTTP_PROXY','HTTPS_PROXY','ALL_PROXY')) { `$psi.EnvironmentVariables[`$k] = '$escapedProxy' }
`$psi.EnvironmentVariables['NO_PROXY'] = 'localhost,127.0.0.1,::1'
`$psi.EnvironmentVariables['NODE_USE_ENV_PROXY'] = '1'
[Diagnostics.Process]::Start(`$psi) | Out-Null
"@
                [IO.File]::WriteAllText($runner, $runnerCode, (New-Object Text.UTF8Encoding($true)))
                Start-Process -FilePath "$PSHOME\powershell.exe" -ArgumentList @('-NoProfile', '-WindowStyle', 'Hidden', '-ExecutionPolicy', 'Bypass', '-File', $runner)
                $actionMessage = "已注入代理 ($normProxy) 并启动 ChatGPT；若此前已在运行，请先退出旧进程。"
            }
            Write-History "launch-chatgpt · $normProxy"
        }
        'create-chatgpt-shortcut' {
            if (-not (Test-ProxyUri $normProxy)) { throw '请先填写有效的 HTTP 代理地址' }
            [IO.File]::WriteAllText((Join-Path $dataDir 'chatgpt-proxy.txt'), $normProxy)
            $target = Resolve-ChatGPTTarget
            if (-not $target -or $target.StartsWith('store-appid:')) {
                throw '当前仅支持对可直接调用 EXE 或已开启应用执行别名的 ChatGPT 创建独立代理快捷方式。'
            }
            $runner = Join-Path $dataDir 'Launch-ChatGPT-Green.ps1'
            $escapedTarget = $target.Replace("'", "''")
            $runnerCode = @"
`$proxy = [IO.File]::ReadAllText((Join-Path `$env:LOCALAPPDATA 'ProxyHelper\chatgpt-proxy.txt')).Trim()
`$psi = New-Object Diagnostics.ProcessStartInfo
`$psi.FileName = '$escapedTarget'
`$psi.UseShellExecute = `$false
`$psi.WorkingDirectory = Split-Path '$escapedTarget'
foreach (`$k in @('HTTP_PROXY','HTTPS_PROXY','ALL_PROXY')) { `$psi.EnvironmentVariables[`$k] = `$proxy }
`$psi.EnvironmentVariables['NO_PROXY'] = 'localhost,127.0.0.1,::1'
`$psi.EnvironmentVariables['NODE_USE_ENV_PROXY'] = '1'
[Diagnostics.Process]::Start(`$psi) | Out-Null
"@
            [IO.File]::WriteAllText($runner, $runnerCode, (New-Object Text.UTF8Encoding($true)))
            $shell = New-Object -ComObject WScript.Shell
            $lnk = $shell.CreateShortcut((Join-Path ([Environment]::GetFolderPath('Desktop')) 'ChatGPT - Green Proxy.lnk'))
            $lnk.TargetPath = "$PSHOME\powershell.exe"
            $lnk.Arguments = '-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $runner + '"'
            $lnk.WorkingDirectory = Split-Path $target
            $greenIco = Join-Path $dataDir 'ChatGPT-Green.ico'
            if (Test-Path -LiteralPath $greenIco) { $lnk.IconLocation = "$greenIco,0" } else { $lnk.IconLocation = "$target,0" }
            $lnk.Description = "ChatGPT 独立代理启动入口 ($normProxy)"
            $lnk.Save()
            $actionMessage = '已在桌面创建「ChatGPT - Green Proxy」快捷方式。启动前请先退出已运行的 ChatGPT。'
            Write-History "shortcut · $normProxy · 创建桌面绿色快捷方式"
        }
        'build-launchers' {
            if (-not (Test-ProxyUri $normProxy)) { throw '请先填写有效的 HTTP 代理地址' }
            $apps = @($opts['apps'])
            [IO.Directory]::CreateDirectory($launchersDir) | Out-Null
            ConvertTo-Json -InputObject $apps -Depth 4 | Set-Content -Encoding UTF8 $appListPath
            foreach ($old in (Get-ChildItem -LiteralPath $launchersDir -File -ErrorAction SilentlyContinue)) {
                if ($old.Name -match '^app-\d+.*\.(ps1|lnk)$') { Remove-Item -LiteralPath $old.FullName -Force }
            }
            $shell = New-Object -ComObject WScript.Shell
            $idx = 0
            foreach ($a in $apps) {
                $p = [string]$a.path
                if (-not (Test-Path -LiteralPath $p)) { continue }
                $sel = [bool]$a.selected
                $name = [IO.Path]::GetFileNameWithoutExtension($p)
                $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes((@{ Path = $p; Proxy = $normProxy; Selected = $sel } | ConvertTo-Json -Compress)))
                $sc = @'
$ErrorActionPreference = 'Stop'
$v = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('__DATA__')) | ConvertFrom-Json
$psi = New-Object Diagnostics.ProcessStartInfo
$psi.FileName = $v.Path; $psi.UseShellExecute = $false; $psi.WorkingDirectory = Split-Path $v.Path
foreach ($k in @('HTTP_PROXY','HTTPS_PROXY','ALL_PROXY','NO_PROXY','NODE_USE_ENV_PROXY')) { $psi.EnvironmentVariables.Remove($k) }
if ($v.Selected) {
    foreach ($k in @('HTTP_PROXY','HTTPS_PROXY','ALL_PROXY')) { $psi.EnvironmentVariables[$k] = $v.Proxy }
    $psi.EnvironmentVariables['NO_PROXY'] = 'localhost,127.0.0.1,::1'
    $psi.EnvironmentVariables['NODE_USE_ENV_PROXY'] = '1'
}
[Diagnostics.Process]::Start($psi) | Out-Null
'@
                $sp = Join-Path $launchersDir "app-$idx.ps1"
                [IO.File]::WriteAllText($sp, $sc.Replace('__DATA__', $b64), (New-Object Text.UTF8Encoding($true)))
                $safe = $name -replace '[<>:"/\\|?*]', '_'
                $suffix = if ($sel) { '代理' } else { '直连' }
                $lnk = $shell.CreateShortcut((Join-Path $launchersDir "app-$idx-$safe-$suffix.lnk"))
                $lnk.TargetPath = "$PSHOME\powershell.exe"
                $lnk.Arguments = '-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $sp + '"'
                $lnk.IconLocation = "$p,0"
                $lnk.Save()
                $idx++
            }
            $actionMessage = "已生成 $idx 个应用专属代理/直连快捷入口。"
            Write-History "build-launchers · $normProxy · $actionMessage"
        }
        default { throw "不支持的操作：$Action" }
    }

    # 采集最新完整状态返回前端
    $settings = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction SilentlyContinue
    $sysProxy = ''
    $sysEnabled = ($null -ne $settings -and $settings.ProxyEnable -eq 1 -and [bool]$settings.ProxyServer)
    if ($sysEnabled) {
        $rawSys = [string]$settings.ProxyServer
        if ($rawSys -match '(?:^|;)https?=([^;]+)') { $sysProxy = 'http://' + $Matches[1] }
        elseif ($rawSys -notmatch '=') { $sysProxy = Normalize-Proxy $rawSys }
        else { $sysProxy = $rawSys }
    }

    $envMap = Parse-EnvFile
    $values = @()
    foreach ($k in $keys) {
        $values += @{
            name = $k
            user = [Environment]::GetEnvironmentVariable($k, 'User')
            machine = [Environment]::GetEnvironmentVariable($k, 'Machine')
            env = $envMap[$k]
        }
    }

    $runProps = Get-ItemProperty $runKey -ErrorAction SilentlyContinue
    $hasStartup = ($null -ne $runProps -and ($runProps.PSObject.Properties.Name -contains 'ProxyHelper'))
    $hasAppAuto = ($null -ne $runProps -and ($runProps.PSObject.Properties.Name -contains 'ProxyHelperApp'))
    $startupProxy = ''
    if (Test-Path -LiteralPath $startupScriptPath) {
        $stText = [IO.File]::ReadAllText($startupScriptPath)
        if ($stText -match "FromBase64String\('([^']+)'\)") {
            try { $startupProxy = (([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Matches[1])) | ConvertFrom-Json).HTTP_PROXY) } catch {}
        }
    }

    $historyLines = @()
    if (Test-Path -LiteralPath $historyPath) {
        $allHist = @([IO.File]::ReadAllLines($historyPath) | Where-Object { $_.Trim() -ne '' })
        [Array]::Reverse($allHist)
        $historyLines = @($allHist | Select-Object -First 120)
    }

    $savedApps = @()
    if (Test-Path -LiteralPath $appListPath) {
        try { $savedApps = @([IO.File]::ReadAllText($appListPath) | ConvertFrom-Json) } catch {}
    }

    $shouldProbe = ($Action -in @('status', 'detect'))
    $candidates = @(Discover-Candidates $shouldProbe)

    $respObj = @{
        ok = $true
        platform = 'win32'
        system = $sysProxy
        enabled = $sysEnabled
        values = $values
        startup = $hasStartup
        startupProxy = $startupProxy
        appAutostart = $hasAppAuto
        candidates = $candidates
        diagnostic = $diagResult
        backups = @(Get-AllBackups)
        history = $historyLines
        apps = $savedApps
        preview = $previewText
        paths = @{
            envFile = $envPath
            dataDir = $dataDir
            startupScript = $startupScriptPath
            launchersDir = $launchersDir
        }
        message = $actionMessage
    }
    $respObj | ConvertTo-Json -Depth 7 -Compress
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
}
