param([string]$HelperExe = '', [switch]$LaunchChatGPT, [string]$RuntimeDirectory = '')
if (-not $RuntimeDirectory) { $RuntimeDirectory = $PSScriptRoot }
$ErrorActionPreference = 'Stop'

# 启用 TLS 1.2 / TLS 1.3，修复 Windows PowerShell 5.1 默认旧协议导致 HTTPS 验证失败
try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor 3072 } catch {}
try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor 12288 } catch {}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[Windows.Forms.Application]::EnableVisualStyles()

$script:proxyKeys = @('HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'NO_PROXY', 'NODE_USE_ENV_PROXY')
$script:cachedDetected = ''
$script:cachedCandidates = @()

function Normalize-Proxy([string]$raw) {
    if (-not $raw) { return '' }
    $s = $raw.Trim().TrimEnd('/')
    if (-not $s) { return '' }
    if ($s -notmatch '://') { $s = 'http://' + $s }
    return $s
}

function Test-ProxyUri([string]$raw) {
    $uri = $null
    if (-not [Uri]::TryCreate($raw, [UriKind]::Absolute, [ref]$uri)) { return $false }
    if ($uri.Scheme -ne 'http' -or $raw -notmatch ':\d+/?$' -or $uri.Port -lt 1 -or $uri.Port -gt 65535) { return $false }
    if ($uri.UserInfo -or $uri.Query -or $uri.Fragment -or $uri.AbsolutePath -ne '/') { return $false }
    return $true
}

function Parse-EnvMap([string]$envFilePath) {
    $map = @{}
    if ($envFilePath -and (Test-Path -LiteralPath $envFilePath)) {
        foreach ($line in [IO.File]::ReadAllLines($envFilePath)) {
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

function Write-History([string]$message) {
    $dir = Join-Path $env:LOCALAPPDATA 'ProxyHelper'
    [IO.Directory]::CreateDirectory($dir) | Out-Null
    $clean = $message -replace '[\r\n]+', ' | '
    Add-Content -LiteralPath (Join-Path $dir 'history.log') -Encoding UTF8 -Value ((Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + '  ' + $clean)
}

function Get-BackupFiles {
    $specs = @(
        @{ Dir = (Join-Path $HOME '.codex'); Pattern = '.env.backup-*'; Kind = 'Codex .env' },
        @{ Dir = (Join-Path $env:LOCALAPPDATA 'ProxyHelper'); Pattern = 'user-env-backup-*.json'; Kind = '用户环境快照' },
        @{ Dir = $env:ProgramData; Pattern = 'ProxyHelper-machine-backup-*.json'; Kind = '系统全局快照' },
        @{ Dir = (Join-Path $env:LOCALAPPDATA 'ProxyHelper'); Pattern = 'Set-ProxyEnv.ps1.backup-*'; Kind = '登录恢复脚本' },
        @{ Dir = (Join-Path $env:LOCALAPPDATA 'ProxyHelper'); Pattern = 'Run-backup-*.txt'; Kind = '注册表启动项' }
    )
    $items = @()
    foreach ($spec in $specs) {
        if ($spec.Dir -and (Test-Path -LiteralPath $spec.Dir)) {
            foreach ($f in (Get-ChildItem -LiteralPath $spec.Dir -Filter $spec.Pattern -File -Force -ErrorAction SilentlyContinue)) {
                if (-not ($f.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                    $f | Add-Member -NotePropertyName BackupKind -NotePropertyValue $spec.Kind -Force
                    $items += $f
                }
            }
        }
    }
    return @($items | Sort-Object -Property CreationTimeUtc -Descending)
}

function Set-Startup([string]$proxy) {
    $values = [ordered]@{ HTTP_PROXY = $proxy; HTTPS_PROXY = $proxy; ALL_PROXY = $proxy; NO_PROXY = 'localhost,127.0.0.1,::1'; NODE_USE_ENV_PROXY = '1' }
    $encodedValues = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($values | ConvertTo-Json -Compress)))
    $startupDir = Join-Path $env:LOCALAPPDATA 'ProxyHelper'
    [IO.Directory]::CreateDirectory($startupDir) | Out-Null
    $startupPath = Join-Path $startupDir 'Set-ProxyEnv.ps1'
    if (Test-Path $startupPath) { Copy-Item $startupPath "$startupPath.backup-$([Guid]::NewGuid())" }
    $startupCode = @'
$ErrorActionPreference = 'Stop'
$v = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('__VALUES__')) | ConvertFrom-Json
foreach ($p in $v.PSObject.Properties) {
    [Environment]::SetEnvironmentVariable($p.Name, [string]$p.Value, 'User')
    [Environment]::SetEnvironmentVariable($p.Name, [string]$p.Value, 'Process')
}
'@
    [IO.File]::WriteAllText($startupPath, $startupCode.Replace('__VALUES__', $encodedValues), (New-Object Text.UTF8Encoding($true)))
    $runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
    if (-not (Test-Path $runKey)) { New-Item -Path $runKey -Force | Out-Null }
    $command = '"' + "$PSHOME\powershell.exe" + '" -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $startupPath + '"'
    $oldRun = Get-ItemProperty -Path $runKey -ErrorAction SilentlyContinue
    if ($null -ne $oldRun -and ($oldRun.PSObject.Properties.Name -contains 'ProxyHelper')) {
        [IO.File]::WriteAllText((Join-Path $startupDir ('Run-backup-' + [Guid]::NewGuid() + '.txt')), [string]$oldRun.ProxyHelper)
    }
    New-ItemProperty -Path $runKey -Name 'ProxyHelper' -Value $command -PropertyType String -Force | Out-Null
}

function Test-Startup {
    $item = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -ErrorAction SilentlyContinue
    return ($null -ne $item -and ($item.PSObject.Properties.Name -contains 'ProxyHelper'))
}

function Remove-Startup {
    $dir = Join-Path $env:LOCALAPPDATA 'ProxyHelper'
    [IO.Directory]::CreateDirectory($dir) | Out-Null
    $key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
    if (Test-Startup) {
        $value = (Get-ItemProperty $key).ProxyHelper
        [IO.File]::WriteAllText((Join-Path $dir ('Run-backup-' + [Guid]::NewGuid() + '.txt')), [string]$value)
        Remove-ItemProperty $key -Name 'ProxyHelper'
    }
    $scriptPath = Join-Path $dir 'Set-ProxyEnv.ps1'
    if (Test-Path $scriptPath) {
        Copy-Item $scriptPath "$scriptPath.backup-$([Guid]::NewGuid())"
        Remove-Item -LiteralPath $scriptPath -Force
    }
}

# 高性能异步连接探测类（修复 localhost IPv6 超时与 TLS 1.2 协议兼容）
if (-not ('ProxyConnection' -as [type])) {
    Add-Type @'
#pragma warning disable
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Threading.Tasks;

public static class ProxyConnection {
    static ProxyConnection() {
        try { ServicePointManager.SecurityProtocol |= (SecurityProtocolType)3072; } catch {}
        try { ServicePointManager.SecurityProtocol |= (SecurityProtocolType)12288; } catch {}
    }

    public static string Probe(string proxy, int timeoutMs = 800) {
        try {
            var u = new Uri(proxy);
            string host = string.Equals(u.Host, "localhost", StringComparison.OrdinalIgnoreCase) ? "127.0.0.1" : u.Host;
            using (var socket = new TcpClient()) {
                var connect = socket.ConnectAsync(host, u.Port);
                if (!connect.Wait(timeoutMs)) return "本地端口 TCP 连接超时 (" + host + ":" + u.Port + ")";
                using (var stream = socket.GetStream()) {
                    stream.ReadTimeout = 1400;
                    stream.WriteTimeout = 1400;
                    var data = Encoding.ASCII.GetBytes("CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\nProxy-Connection: close\r\n\r\n");
                    stream.Write(data, 0, data.Length);
                    var bytes = new byte[512];
                    int count = stream.Read(bytes, 0, bytes.Length);
                    if (count <= 0) return "端口无 HTTP 响应（可能为纯 SOCKS 端口）";
                    string reply = Encoding.ASCII.GetString(bytes, 0, count);
                    string firstLine = reply.Split('\n')[0].Trim();
                    if (firstLine.StartsWith("HTTP/1.1 200") || firstLine.StartsWith("HTTP/1.0 200")) return "";
                    return "非可用 HTTP CONNECT 代理：" + firstLine;
                }
            }
        } catch (Exception e) {
            return "端口/协议验证失败：" + e.GetBaseException().Message;
        }
    }

    public static Task<string[]> TestDetailed(string proxy, bool checkOpenAi) {
        return Task.Factory.StartNew<string[]>(() => {
            var totalSw = Stopwatch.StartNew();
            var lines = new List<string>();
            var tcpSw = Stopwatch.StartNew();
            string probe = Probe(proxy, 1100);
            tcpSw.Stop();
            if (!string.IsNullOrEmpty(probe)) {
                lines.Add("FAIL");
                lines.Add("阶段 1/2 未通过（" + tcpSw.ElapsedMilliseconds + " ms）：" + probe);
                return lines.ToArray();
            }
            lines.Add("阶段 1 & 2 通过：本地 TCP 端口与 HTTP CONNECT 隧道握手正常（" + tcpSw.ElapsedMilliseconds + " ms）");

            var httpsSw = Stopwatch.StartNew();
            string httpsFailure = "";
            bool httpsOk = false;
            string okTarget = "";
            foreach (string target in new[] { "https://example.com", "https://www.microsoft.com" }) {
                try {
                    var r = (HttpWebRequest)WebRequest.Create(target);
                    r.Proxy = new WebProxy(proxy);
                    r.Timeout = 6000;
                    r.ReadWriteTimeout = 6000;
                    r.KeepAlive = false;
                    using (var response = r.GetResponse()) {}
                    httpsOk = true;
                    okTarget = target;
                    break;
                } catch (Exception e) {
                    httpsFailure += target + ": " + e.GetBaseException().Message + "; ";
                }
            }
            httpsSw.Stop();
            if (!httpsOk) {
                lines.Insert(0, "FAIL");
                lines.Add("阶段 3 失败：HTTP CONNECT 已建立，但外网 HTTPS 访问失败（" + httpsSw.ElapsedMilliseconds + " ms）：" + httpsFailure);
                return lines.ToArray();
            }
            lines.Add("阶段 3 通过：外网 HTTPS 链路正常（" + okTarget + "，" + httpsSw.ElapsedMilliseconds + " ms）");

            if (checkOpenAi) {
                var oaSw = Stopwatch.StartNew();
                int code = 0;
                try {
                    var oa = (HttpWebRequest)WebRequest.Create("https://api.openai.com/v1/models");
                    oa.Proxy = new WebProxy(proxy);
                    oa.Timeout = 5000;
                    oa.KeepAlive = false;
                    using (var resp = (HttpWebResponse)oa.GetResponse()) { code = (int)resp.StatusCode; }
                } catch (WebException we) {
                    if (we.Response != null) {
                        code = (int)((HttpWebResponse)we.Response).StatusCode;
                        we.Response.Close();
                    }
                } catch {}
                oaSw.Stop();
                if (code >= 200 && code < 500) {
                    lines.Add("阶段 4 通过：OpenAI API 节点可达（HTTP " + code + "，" + oaSw.ElapsedMilliseconds + " ms）");
                } else {
                    lines.Add("阶段 4 提示：未能连通 api.openai.com（请检查代理分流规则或节点地区）");
                }
            }

            totalSw.Stop();
            lines.Insert(0, "OK|" + totalSw.ElapsedMilliseconds);
            return lines.ToArray();
        });
    }

    public static Task<string> ProbeCandidatesAsync(string[] candidates) {
        return Task.Factory.StartNew<string>(() => {
            var details = new List<string>();
            string winner = "";
            foreach (string c in candidates) {
                string err = Probe(c, 320);
                if (string.IsNullOrEmpty(err)) {
                    if (string.IsNullOrEmpty(winner)) winner = c;
                    details.Add(c + "|OK");
                } else {
                    details.Add(c + "|" + err);
                }
            }
            return winner + "\n" + string.Join("\n", details.ToArray());
        });
    }
}
'@
}

function Broadcast-Environment {
    if (-not ('ProxyEnvironmentNotify' -as [type])) {
        Add-Type @'
using System;
using System.Runtime.InteropServices;
public class ProxyEnvironmentNotify {
    [DllImport("user32.dll", CharSet = CharSet.Auto)]
    public static extern IntPtr SendMessageTimeout(IntPtr h, uint m, UIntPtr w, string l, uint f, uint t, out UIntPtr r);
}
'@
    }
    $r = [UIntPtr]::Zero
    [ProxyEnvironmentNotify]::SendMessageTimeout([IntPtr]0xffff, 0x1a, [UIntPtr]::Zero, 'Environment', 2, 2500, [ref]$r) | Out-Null
}

function Wait-Elevated($process) {
    while (-not $process.HasExited) {
        [Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 50
        $process.Refresh()
    }
    $process.WaitForExit()
    return $process
}

# 快速收集候选端口（不阻塞 UI 线程，不使用缓慢的 WMI Get-NetTCPConnection）
function Get-CandidateUrls {
    $list = New-Object 'System.Collections.Generic.List[string]'
    $seen = @{}
    $add = {
        param([string]$u)
        $n = Normalize-Proxy $u
        if ($n -and (Test-ProxyUri $n) -and -not $seen.ContainsKey($n)) {
            $seen[$n] = $true
            $list.Add($n)
        }
    }

    $settings = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction SilentlyContinue
    if ($settings -and $settings.ProxyEnable -eq 1 -and $settings.ProxyServer) {
        $srv = [string]$settings.ProxyServer
        if ($srv -match '(?:^|;)https?=([^;]+)') { & $add ('http://' + $Matches[1]) }
        elseif ($srv -notmatch '=') { & $add $srv }
    }

    foreach ($scope in @('User', 'Machine', 'Process')) {
        foreach ($key in @('HTTPS_PROXY', 'HTTP_PROXY', 'ALL_PROXY')) {
            $val = [Environment]::GetEnvironmentVariable($key, $scope)
            if ($val) { & $add $val }
        }
    }

    $envMap = Parse-EnvMap (Join-Path $HOME '.codex\.env')
    foreach ($k in @('HTTP_PROXY', 'HTTPS_PROXY')) { if ($envMap[$k]) { & $add $envMap[$k] } }

    try {
        $listening = @{}
        foreach ($ep in [Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners()) {
            if ($ep.Address.ToString() -in @('127.0.0.1', '0.0.0.0', '::', '::1')) {
                $listening[[int]$ep.Port] = $true
            }
        }
        foreach ($pt in @(7890, 7891, 7897, 10808, 10809, 6152, 1087, 20171)) {
            if ($listening.ContainsKey($pt)) { & $add "http://127.0.0.1:$pt" }
        }
    } catch {}

    return @($list | Select-Object -First 14)
}

function Find-Proxy {
    $cands = @(Get-CandidateUrls)
    foreach ($c in $cands) {
        if (-not [ProxyConnection]::Probe($c, 320)) {
            $script:cachedDetected = $c
            return $c
        }
    }
    return $(if ($cands.Count -gt 0) { $cands[0] } else { '' })
}

function Apply-Proxy([string]$rawProxy, [bool]$includeMachine = $true, [bool]$enableStartup = $false) {
    $proxy = Normalize-Proxy $rawProxy
    if (-not (Test-ProxyUri $proxy)) { throw '请输入有效的 http://主机:端口（端口 1–65535，不支持账号密码）。' }

    $values = [ordered]@{
        HTTP_PROXY = $proxy
        HTTPS_PROXY = $proxy
        ALL_PROXY = $proxy
        NO_PROXY = 'localhost,127.0.0.1,::1'
        NODE_USE_ENV_PROXY = '1'
    }

    if ($includeMachine) {
        $payload = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($values | ConvertTo-Json -Compress)))
        $code = @'
$ErrorActionPreference = 'Stop'
try {
    $v = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('__VALUES__')) | ConvertFrom-Json
    $backup = @{}
    foreach ($p in $v.PSObject.Properties) { $backup[$p.Name] = [Environment]::GetEnvironmentVariable($p.Name, 'Machine') }
    $backup | ConvertTo-Json | Set-Content -Encoding UTF8 (Join-Path $env:ProgramData ('ProxyHelper-machine-backup-' + [Guid]::NewGuid() + '.json'))
    foreach ($p in $v.PSObject.Properties) { [Environment]::SetEnvironmentVariable($p.Name, [string]$p.Value, 'Machine') }
    exit 0
} catch { exit 1 }
'@
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($code.Replace('__VALUES__', $payload)))
        $process = Start-Process "$PSHOME\powershell.exe" -ArgumentList @('-NoProfile', '-EncodedCommand', $encoded) -Verb RunAs -WindowStyle Hidden -PassThru
        $process = Wait-Elevated $process
        if ($process.ExitCode -ne 0) { throw '系统全局环境写入未完成（可能取消了 UAC 授权；如需免管理员写入，请取消勾选「同时写入系统级全局环境」）。' }
    }

    # 备份当前用户环境变量
    $dir = Join-Path $env:LOCALAPPDATA 'ProxyHelper'
    [IO.Directory]::CreateDirectory($dir) | Out-Null
    $userBk = @{}
    foreach ($k in $values.Keys) { $userBk[$k] = [Environment]::GetEnvironmentVariable($k, 'User') }
    if (($userBk.Values | Where-Object { $_ }).Count -gt 0) {
        $userBk | ConvertTo-Json | Set-Content -Encoding UTF8 (Join-Path $dir ('user-env-backup-' + [Guid]::NewGuid() + '.json'))
    }

    # 更新 .codex/.env（保留其他键值）
    $path = Join-Path $HOME '.codex\.env'
    [IO.Directory]::CreateDirectory((Split-Path $path)) | Out-Null
    $lines = @()
    if (Test-Path -LiteralPath $path) {
        Copy-Item -LiteralPath $path -Destination "$path.backup-$([Guid]::NewGuid())"
        $lines = @([IO.File]::ReadAllLines($path) | Where-Object {
            $_ -notmatch '^\s*(?:export\s+)?(?i:HTTP_PROXY|HTTPS_PROXY|ALL_PROXY|NO_PROXY|NODE_USE_ENV_PROXY)\s*='
        })
    }
    foreach ($key in $values.Keys) {
        $lines += "$key=$($values[$key])"
        [Environment]::SetEnvironmentVariable($key, $values[$key], 'User')
        [Environment]::SetEnvironmentVariable($key, $values[$key], 'Process')
    }
    [IO.File]::WriteAllText($path, ($lines -join "`r`n") + "`r`n", (New-Object Text.UTF8Encoding($false)))

    if ($enableStartup) { Set-Startup $proxy } else { Remove-Startup }

    $scopesToCheck = if ($includeMachine) { @('User', 'Machine') } else { @('User') }
    foreach ($key in $values.Keys) {
        foreach ($scopeName in $scopesToCheck) {
            if ([Environment]::GetEnvironmentVariable($key, $scopeName) -ne $values[$key]) {
                throw "环境变量回读校验不一致：$scopeName / $key"
            }
        }
    }
    $savedMap = Parse-EnvMap $path
    foreach ($key in $values.Keys) {
        if ($savedMap[$key] -ne $values[$key]) { throw ".env 回读校验失败：$key" }
    }

    Broadcast-Environment
    $scopeText = if ($includeMachine) { '系统级与当前用户环境' } else { '当前用户环境' }
    $msg = "已同步 $scopeText、Codex .env$(if($enableStartup){' 与登录自恢复项'}else{''}) → $proxy。已运行应用请退出重开。"
    Write-History "apply · $proxy · $msg"
    return $msg
}

function Clear-ProxySettings([bool]$includeMachine = $true) {
    $keys = $script:proxyKeys
    if ($includeMachine) {
        $code = @'
$ErrorActionPreference = 'Stop'
try {
    $keys = @('HTTP_PROXY','HTTPS_PROXY','ALL_PROXY','NO_PROXY','NODE_USE_ENV_PROXY')
    $backup = @{}
    foreach ($key in $keys) { $backup[$key] = [Environment]::GetEnvironmentVariable($key, 'Machine') }
    $backup | ConvertTo-Json | Set-Content -Encoding UTF8 (Join-Path $env:ProgramData ('ProxyHelper-machine-backup-' + [Guid]::NewGuid() + '.json'))
    foreach ($key in $keys) { [Environment]::SetEnvironmentVariable($key, $null, 'Machine') }
    exit 0
} catch { exit 1 }
'@
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($code))
        $process = Start-Process "$PSHOME\powershell.exe" -ArgumentList @('-NoProfile', '-EncodedCommand', $encoded) -Verb RunAs -WindowStyle Hidden -PassThru
        $process = Wait-Elevated $process
        if ($process.ExitCode -ne 0) { throw '系统全局环境变量清理未完成（可能取消了 UAC 授权）' }
    }

    $dir = Join-Path $env:LOCALAPPDATA 'ProxyHelper'
    [IO.Directory]::CreateDirectory($dir) | Out-Null
    $backup = @{}
    foreach ($key in $keys) { $backup[$key] = [Environment]::GetEnvironmentVariable($key, 'User') }
    $backup | ConvertTo-Json | Set-Content -Encoding UTF8 (Join-Path $dir ('user-env-backup-' + [Guid]::NewGuid() + '.json'))

    Remove-Startup
    foreach ($key in $keys) {
        [Environment]::SetEnvironmentVariable($key, $null, 'User')
        [Environment]::SetEnvironmentVariable($key, $null, 'Process')
    }

    $path = Join-Path $HOME '.codex\.env'
    if (Test-Path -LiteralPath $path) {
        Copy-Item -LiteralPath $path -Destination "$path.backup-$([Guid]::NewGuid())"
        $lines = @([IO.File]::ReadAllLines($path) | Where-Object {
            $_ -notmatch '^\s*(?:export\s+)?(?i:HTTP_PROXY|HTTPS_PROXY|ALL_PROXY|NO_PROXY|NODE_USE_ENV_PROXY)\s*='
        })
        $finalText = if ($lines.Count -gt 0) { ($lines -join "`r`n") + "`r`n" } else { '' }
        [IO.File]::WriteAllText($path, $finalText, (New-Object Text.UTF8Encoding($false)))
    }
    Broadcast-Environment
}

function Restore-BackupFile([string]$targetPath) {
    $allowed = @(Get-BackupFiles | ForEach-Object { $_.FullName })
    if ($allowed -notcontains $targetPath) { throw '无效或已不存在的备份文件路径' }
    $file = Get-Item -LiteralPath $targetPath -Force
    $envPath = Join-Path $HOME '.codex\.env'
    $dir = Join-Path $env:LOCALAPPDATA 'ProxyHelper'

    if ($file.Name -like '.env.backup-*') {
        [IO.Directory]::CreateDirectory((Split-Path $envPath)) | Out-Null
        if (Test-Path -LiteralPath $envPath) { Copy-Item -LiteralPath $envPath -Destination "$envPath.backup-$([Guid]::NewGuid())" }
        Copy-Item -LiteralPath $file.FullName -Destination $envPath -Force
        return '已恢复 Codex .env 配置文件。'
    } elseif ($file.Name -like 'user-env-backup-*.json') {
        $obj = [IO.File]::ReadAllText($file.FullName) | ConvertFrom-Json
        foreach ($k in $script:proxyKeys) {
            $val = if ($obj.PSObject.Properties.Name -contains $k) { $obj.$k } else { $null }
            [Environment]::SetEnvironmentVariable($k, $(if ($val) { [string]$val } else { $null }), 'User')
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
        $proc = Start-Process -FilePath "$PSHOME\powershell.exe" -ArgumentList @('-NoProfile', '-EncodedCommand', $enc) -Verb RunAs -WindowStyle Hidden -PassThru
        $proc = Wait-Elevated $proc
        if ($proc.ExitCode -ne 0) { throw '系统级备份恢复未完成（需管理员 UAC 授权）' }
        Broadcast-Environment
        return '已恢复系统全局环境变量快照。'
    } elseif ($file.Name -like 'Set-ProxyEnv.ps1.backup-*') {
        $sp = Join-Path $dir 'Set-ProxyEnv.ps1'
        if (Test-Path -LiteralPath $sp) { Copy-Item -LiteralPath $sp -Destination "$sp.backup-$([Guid]::NewGuid())" }
        Copy-Item -LiteralPath $file.FullName -Destination $sp -Force
        return '已恢复登录恢复脚本 Set-ProxyEnv.ps1。'
    } elseif ($file.Name -like 'Run-backup-*.txt') {
        $cmd = [IO.File]::ReadAllText($file.FullName).Trim()
        $rk = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
        if (-not (Test-Path $rk)) { New-Item -Path $rk -Force | Out-Null }
        New-ItemProperty -Path $rk -Name 'ProxyHelper' -Value $cmd -PropertyType String -Force | Out-Null
        return '已恢复注册表登录启动项。'
    }
    throw '暂不支持恢复此备份类型'
}

function Get-ChatGPTPath {
    $config = Join-Path $env:LOCALAPPDATA 'ProxyHelper\chatgpt-path.txt'
    $alias = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\ChatGPT.exe'
    if (Test-Path -LiteralPath $alias) { return $alias }
    $packages = @(Get-AppxPackage -Name '*ChatGPT*' -ErrorAction SilentlyContinue | Sort-Object Version -Descending)
    foreach ($package in $packages) {
        try {
            $manifest = Get-AppxPackageManifest -Package $package.PackageFullName -ErrorAction Stop
            foreach ($application in @($manifest.Package.Applications.Application)) {
                $relative = [string]$application.Executable
                if ($relative -and $relative -notmatch '\$') {
                    $candidate = Join-Path $package.InstallLocation $relative
                    if (Test-Path -LiteralPath $candidate) {
                        [IO.Directory]::CreateDirectory((Split-Path $config)) | Out-Null
                        [IO.File]::WriteAllText($config, $candidate)
                        return $candidate
                    }
                }
            }
            $candidate = Join-Path $package.InstallLocation 'app\ChatGPT.exe'
            if (Test-Path -LiteralPath $candidate) { return $candidate }
        } catch { continue }
    }
    if (Test-Path -LiteralPath $config) {
        # 修复：Trim 去除尾部换行符，避免 Test-Path 误判失败
        $saved = [IO.File]::ReadAllText($config).Trim()
        if ($saved -and (Test-Path -LiteralPath $saved)) { return $saved }
    }
    $candidates = @("$env:LOCALAPPDATA\Programs\ChatGPT\ChatGPT.exe", "$env:ProgramFiles\ChatGPT\ChatGPT.exe")
    $command = Get-Command ChatGPT.exe -ErrorAction SilentlyContinue
    if ($command) { $candidates = @($command.Source) + $candidates }
    $found = $candidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
    if (-not $found) {
        $entry = @(Get-StartApps -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^ChatGPT(?:\s|$)' -or $_.AppID -match 'ChatGPT' } | Select-Object -First 1)
        if ($entry.Count) { return ('store-appid:' + $entry[0].AppID) }
        $dialog = New-Object Windows.Forms.OpenFileDialog
        $dialog.Title = '选择 ChatGPT.exe（只需设置一次）'
        $dialog.Filter = 'ChatGPT 应用 (*.exe)|*.exe'
        if ($dialog.ShowDialog() -ne 'OK') { throw '未选择 ChatGPT 程序' }
        $found = $dialog.FileName
    }
    [IO.Directory]::CreateDirectory((Split-Path $config)) | Out-Null
    [IO.File]::WriteAllText($config, $found)
    return $found
}

function Launch-ChatGPTWithProxy {
    $path = Get-ChatGPTPath
    $config = Join-Path $env:LOCALAPPDATA 'ProxyHelper\chatgpt-proxy.txt'
    $proxy = if (Test-Path -LiteralPath $config) { Normalize-Proxy ([IO.File]::ReadAllText($config).Trim()) } else { Find-Proxy }
    if (-not $proxy) { throw '请先填写代理地址后再启动 ChatGPT' }

    if ($path.StartsWith('store-appid:')) {
        $answer = [Windows.Forms.MessageBox]::Show('将通过 Windows 商店入口打开 ChatGPT。商店激活入口无法保证继承单次代理变量，建议配合「应用当前配置」使用。是否打开？', '商店版启动', 'YesNo', 'Information')
        if ($answer -eq 'Yes') { Start-Process explorer.exe -ArgumentList ('shell:AppsFolder\' + $path.Substring(12)) }
        return
    }

    # 修复：通过独立 ShellExecute 子脚本脱离父进程标准流管道，防止 ProxyHelper.exe 被子进程句柄挂起
    $dir = Join-Path $env:LOCALAPPDATA 'ProxyHelper'
    [IO.Directory]::CreateDirectory($dir) | Out-Null
    $runner = Join-Path $dir 'Launch-ChatGPT-Detached.ps1'
    $ep = $path.Replace("'", "''")
    $ex = $proxy.Replace("'", "''")
    $runnerBody = @"
`$ErrorActionPreference = 'Stop'
`$start = New-Object Diagnostics.ProcessStartInfo
`$start.FileName = '$ep'
`$start.UseShellExecute = `$false
`$start.WorkingDirectory = Split-Path '$ep'
foreach (`$k in @('HTTP_PROXY','HTTPS_PROXY','ALL_PROXY')) { `$start.EnvironmentVariables[`$k] = '$ex' }
`$start.EnvironmentVariables['NO_PROXY'] = 'localhost,127.0.0.1,::1'
`$start.EnvironmentVariables['NODE_USE_ENV_PROXY'] = '1'
[Diagnostics.Process]::Start(`$start) | Out-Null
"@
    [IO.File]::WriteAllText($runner, $runnerBody, (New-Object Text.UTF8Encoding($true)))
    try {
        Start-Process -FilePath "$PSHOME\powershell.exe" -ArgumentList @('-NoProfile', '-WindowStyle', 'Hidden', '-ExecutionPolicy', 'Bypass', '-File', $runner)
    } catch {
        if ($path -notmatch 'WindowsApps') { throw }
        $entry = @(Get-StartApps -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^ChatGPT(?:\s|$)' -or $_.AppID -match 'ChatGPT' } | Select-Object -First 1)
        if ($entry.Count -and $entry[0].AppID) {
            $answer = [Windows.Forms.MessageBox]::Show('商店版禁止直接调用 EXE。将改用系统注册入口启动（建议配合用户/全局代理使用）。是否打开？', '启动 ChatGPT', 'YesNo', 'Information')
            if ($answer -eq 'Yes') { Start-Process explorer.exe -ArgumentList ('shell:AppsFolder\' + $entry[0].AppID) }
            return
        }
        throw '商店版启动失败。请在 Windows 设置 → 应用 → 高级应用设置 → 应用执行别名中启用 ChatGPT。'
    }
}

if ($LaunchChatGPT) {
    try { Launch-ChatGPTWithProxy } catch { [void][Windows.Forms.MessageBox]::Show($_.Exception.Message, 'ChatGPT 启动失败', 'OK', 'Error') }
    exit
}

function Get-Report {
    $lines = @('代理配置助手 Windows v5.1 · 诊断报告（脱敏）', ('采集时间：' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')), '')
    $settings = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction SilentlyContinue
    $lines += "系统代理启用：$($settings.ProxyEnable)；地址：$($settings.ProxyServer)"
    $lines += "登录恢复启动项：$(if(Test-Startup){'已安装'}else{'未安装'})"
    $startupFile = Join-Path $env:LOCALAPPDATA 'ProxyHelper\Set-ProxyEnv.ps1'
    if (Test-Path -LiteralPath $startupFile) {
        $st = [IO.File]::ReadAllText($startupFile)
        if ($st -match "FromBase64String\('([^']+)'\)") {
            try {
                $saved = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Matches[1])) | ConvertFrom-Json
                $lines += "登录自动恢复地址：$($saved.HTTP_PROXY)"
            } catch {}
        }
    }
    $path = Join-Path $HOME '.codex\.env'
    $envMap = Parse-EnvMap $path
    foreach ($key in $script:proxyKeys) {
        $u = [Environment]::GetEnvironmentVariable($key, 'User')
        $m = [Environment]::GetEnvironmentVariable($key, 'Machine')
        $f = $envMap[$key]
        $lines += "`r`n$key`r`n  当前用户：$(if($u){$u}else{'未设置'})`r`n  系统全局：$(if($m){$m}else{'未设置'})`r`n  Codex .env：$(if($f){$f}else{'未设置'})"
    }
    $lines += "`r`n配置文件：$path`r`n启动脚本：$startupFile"
    return ($lines -join "`r`n")
}

# ==================== 现代化侧边栏 + 卡片式 WinForms UI (v5.1) ====================

$cSidebar   = [Drawing.Color]::FromArgb(236, 242, 247)
$cWorkspace = [Drawing.Color]::FromArgb(245, 248, 251)
$cCard      = [Drawing.Color]::White
$cBorder    = [Drawing.Color]::FromArgb(220, 230, 238)
$cAccent    = [Drawing.Color]::FromArgb(13, 138, 148)
$cAccentHov = [Drawing.Color]::FromArgb(10, 112, 121)
$cText      = [Drawing.Color]::FromArgb(18, 32, 47)
$cMuted     = [Drawing.Color]::FromArgb(100, 116, 139)
$cDanger    = [Drawing.Color]::FromArgb(205, 42, 62)
$cEmerald   = [Drawing.Color]::FromArgb(16, 150, 104)
$cAmber     = [Drawing.Color]::FromArgb(210, 118, 10)

$form = New-Object Windows.Forms.Form
$form.Text = '代理配置助手 · Windows v5.1'
$form.ClientSize = New-Object Drawing.Size(1060, 750)
$form.StartPosition = 'CenterScreen'
$form.FormBorderStyle = 'FixedSingle'
$form.MaximizeBox = $false
$form.AutoScaleMode = 'Dpi'
$form.Font = New-Object Drawing.Font('Microsoft YaHei UI', 9.5)
$form.BackColor = $cWorkspace
$iconPath = Join-Path $RuntimeDirectory 'ProxyHelper.ico'
if (Test-Path -LiteralPath $iconPath) { $form.Icon = New-Object Drawing.Icon($iconPath) }

function New-Card($parent, [int]$x, [int]$y, [int]$w, [int]$h) {
    $p = New-Object Windows.Forms.Panel
    $p.SetBounds($x, $y, $w, $h)
    $p.BackColor = $cCard
    $p.Add_Paint({
        param($s, $e)
        $pen = New-Object Drawing.Pen($cBorder, 1)
        $e.Graphics.DrawRectangle($pen, 0, 0, $s.Width - 1, $s.Height - 1)
        $pen.Dispose()
    })
    $parent.Controls.Add($p)
    return $p
}

function Add-Text($parent, [string]$text, [int]$x, [int]$y, [int]$w, [int]$h, [float]$size = 9.5, [bool]$bold = $false, $color = $null) {
    $l = New-Object Windows.Forms.Label
    $l.Text = $text
    $l.SetBounds($x, $y, $w, $h)
    $style = if ($bold) { [Drawing.FontStyle]::Bold } else { [Drawing.FontStyle]::Regular }
    $l.Font = New-Object Drawing.Font('Microsoft YaHei UI', $size, $style)
    $l.ForeColor = if ($color) { $color } else { $cText }
    $l.BackColor = [Drawing.Color]::Transparent
    $parent.Controls.Add($l)
    return $l
}

$script:uiBusy = $false
$script:asyncPending = $false

function Add-ModernBtn($parent, [string]$text, [int]$x, [int]$y, [int]$w, [int]$h, [string]$kind, $handler) {
    $b = New-Object Windows.Forms.Button
    $b.Text = $text
    $b.SetBounds($x, $y, $w, $h)
    $b.FlatStyle = 'Flat'
    $b.Cursor = [Windows.Forms.Cursors]::Hand
    $b.UseVisualStyleBackColor = $false
    switch ($kind) {
        'primary' {
            $b.BackColor = $cAccent; $b.ForeColor = [Drawing.Color]::White
            $b.FlatAppearance.BorderColor = $cAccent
            $b.FlatAppearance.MouseOverBackColor = $cAccentHov
            $b.Font = New-Object Drawing.Font('Microsoft YaHei UI', 9.5, [Drawing.FontStyle]::Bold)
        }
        'danger' {
            $b.BackColor = [Drawing.Color]::FromArgb(254, 241, 243); $b.ForeColor = $cDanger
            $b.FlatAppearance.BorderColor = [Drawing.Color]::FromArgb(245, 198, 205)
            $b.FlatAppearance.MouseOverBackColor = [Drawing.Color]::FromArgb(252, 226, 230)
        }
        default {
            $b.BackColor = [Drawing.Color]::FromArgb(247, 250, 252); $b.ForeColor = $cText
            $b.FlatAppearance.BorderColor = $cBorder
            $b.FlatAppearance.MouseOverBackColor = [Drawing.Color]::FromArgb(230, 243, 245)
        }
    }
    $b.Tag = $handler
    $b.Add_Click({
        if ($script:uiBusy) { return }
        Set-Loading $true '正在执行操作，请稍候…'
        try { & $this.Tag }
        catch {
            $statusLabel.Text = '操作未完成：' + $_.Exception.Message
            $statusLabel.ForeColor = $cDanger
            [void][Windows.Forms.MessageBox]::Show($form, $statusLabel.Text, '操作提示', 'OK', 'Warning')
        }
        finally {
            if (-not $script:asyncPending) { Set-Loading $false }
        }
    })
    $parent.Controls.Add($b)
    return $b
}

# 左侧边栏
$sidebar = New-Object Windows.Forms.Panel
$sidebar.SetBounds(0, 0, 220, 750)
$sidebar.BackColor = $cSidebar
$form.Controls.Add($sidebar)

$null = Add-Text $sidebar '代理配置助手' 20 22 185 28 15 $true $cText
$null = Add-Text $sidebar 'Windows 轻量原生版 · v5.1' 21 52 185 20 8.5 $false $cMuted
$null = Add-Text $sidebar '功能模块' 22 92 160 18 8.5 $true $cMuted

$navMeta = @(
    @{ Title = '概览与连接'; Desc = '自动探测本地活跃代理端口、执行分阶段连通测试并同步系统环境与 Codex' },
    @{ Title = '配置对照'; Desc = '逐项核对当前用户环境、系统全局环境与 ~/.codex/.env，支持复制终端命令' },
    @{ Title = '应用入口'; Desc = '免全局污染单次注入启动 ChatGPT，或生成自定义应用代理/直连快捷方式' },
    @{ Title = '历史与备份'; Desc = '按时间最新排序管理自动备份，支持在线预览、一键回滚恢复与批量删除' },
    @{ Title = '启动项管理'; Desc = '管理登录代理环境自动恢复脚本与助手开机自启动' }
)

$navButtons = @()
$pages = @()

# 右侧顶栏、主舞台与底栏
$headerBar = New-Card $form 220 0 840 68
$headerTitle = Add-Text $headerBar $navMeta[0].Title 24 12 580 26 14 $true $cText
$headerDesc  = Add-Text $headerBar $navMeta[0].Desc 25 40 640 20 9 $false $cMuted
$null = Add-ModernBtn $headerBar '刷新状态' 716 17 100 34 'secondary' { Refresh-Views; $statusLabel.Text = '已刷新当前系统代理、环境变量与备份列表。'; $statusLabel.ForeColor = $cText }

$stagePanel = New-Object Windows.Forms.Panel
$stagePanel.SetBounds(220, 68, 840, 628)
$stagePanel.BackColor = $cWorkspace
$form.Controls.Add($stagePanel)

$footerBar = New-Card $form 220 696 840 54
$loadingBar = New-Object Windows.Forms.ProgressBar
$loadingBar.SetBounds(1, 1, 838, 4)
$loadingBar.MarqueeAnimationSpeed = 24
$loadingBar.Visible = $false
$footerBar.Controls.Add($loadingBar)
$statusLabel = Add-Text $footerBar '准备就绪：支持自动发现本地代理端口、三阶段连接诊断与灵活作用域同步。' 18 14 804 32 9.2 $false $cText

$sideStatusCard = New-Card $sidebar 14 662 192 72
$sideStateLbl = Add-Text $sideStatusCard '检测状态中…' 12 12 168 22 9.5 $true $cAccent
$sideProxyLbl = Add-Text $sideStatusCard '直连模式' 12 38 168 20 8.5 $false $cMuted

for ($i = 0; $i -lt $navMeta.Count; $i++) {
    $page = New-Object Windows.Forms.Panel
    $page.SetBounds(0, 0, 840, 628)
    $page.BackColor = $cWorkspace
    $page.Visible = ($i -eq 0)
    $stagePanel.Controls.Add($page)
    $pages += $page

    $nb = New-Object Windows.Forms.Button
    $nb.Text = '  ' + $navMeta[$i].Title
    $nb.TextAlign = 'MiddleLeft'
    $nb.SetBounds(14, 118 + ($i * 44), 192, 38)
    $nb.FlatStyle = 'Flat'
    $nb.FlatAppearance.BorderSize = 0
    $nb.Cursor = [Windows.Forms.Cursors]::Hand
    $nb.Tag = $i
    $nb.Add_Click({
        if ($script:uiBusy) { return }
        Select-Page ([int]$this.Tag)
    })
    $sidebar.Controls.Add($nb)
    $navButtons += $nb
}

function Select-Page([int]$idx) {
    for ($i = 0; $i -lt $pages.Count; $i++) {
        $active = ($i -eq $idx)
        $pages[$i].Visible = $active
        if ($active) {
            $navButtons[$i].BackColor = $cAccent
            $navButtons[$i].ForeColor = [Drawing.Color]::White
            $navButtons[$i].Font = New-Object Drawing.Font('Microsoft YaHei UI', 9.5, [Drawing.FontStyle]::Bold)
        } else {
            $navButtons[$i].BackColor = $cSidebar
            $navButtons[$i].ForeColor = $cText
            $navButtons[$i].Font = New-Object Drawing.Font('Microsoft YaHei UI', 9.5, [Drawing.FontStyle]::Regular)
        }
    }
    $headerTitle.Text = $navMeta[$idx].Title
    $headerDesc.Text  = $navMeta[$idx].Desc
    Refresh-Views
}

function Set-Loading([bool]$enabled, [string]$msg = '') {
    $script:uiBusy = $enabled
    $sidebar.Enabled = -not $enabled
    $stagePanel.Enabled = -not $enabled
    $headerBar.Enabled = -not $enabled
    $form.UseWaitCursor = $enabled
    $loadingBar.Visible = $enabled
    $loadingBar.Style = if ($enabled) { 'Marquee' } else { 'Blocks' }
    if ($enabled -and $msg) {
        $statusLabel.Text = $msg
        $statusLabel.ForeColor = $cAccent
    }
    $form.Refresh()
    [Windows.Forms.Application]::DoEvents()
}

# -------------------- 页面 0：概览与连接 --------------------
$p0 = $pages[0]
$kpi1 = New-Card $p0 22 16 256 88
$null = Add-Text $kpi1 '系统网络代理' 14 10 220 18 8.8 $false $cMuted
$kpi1Val = Add-Text $kpi1 '未启用' 14 33 228 24 12 $true $cText
$kpi1Sub = Add-Text $kpi1 'Windows Internet Settings' 14 60 228 18 8.2 $false $cMuted

$kpi2 = New-Card $p0 292 16 256 88
$null = Add-Text $kpi2 '多源配置一致性' 14 10 220 18 8.8 $false $cMuted
$kpi2Val = Add-Text $kpi2 '核对中' 14 33 228 24 12 $true $cText
$kpi2Sub = Add-Text $kpi2 '对照环境变量与 Codex .env' 14 60 228 18 8.2 $false $cMuted

$kpi3 = New-Card $p0 562 16 256 88
$null = Add-Text $kpi3 '当前生效环境 & 自恢复' 14 10 220 18 8.8 $false $cMuted
$kpi3Val = Add-Text $kpi3 '未注入' 14 33 228 24 12 $true $cText
$kpi3Sub = Add-Text $kpi3 '登录自动恢复：未启用' 14 60 228 18 8.2 $false $cMuted

$mainCard = New-Card $p0 22 118 796 248
$null = Add-Text $mainCard 'HTTP 代理服务地址（支持直接输入 127.0.0.1:端口 自动补全 http://）' 18 14 540 22 10.5 $true $cText
$field = New-Object Windows.Forms.TextBox
$field.SetBounds(18, 44, 490, 34)
$field.Font = New-Object Drawing.Font('Consolas', 14)
$mainCard.Controls.Add($field)

$null = Add-ModernBtn $mainCard '重新检测' 518 43 126 35 'secondary' { Start-AsyncDetect $true }
$null = Add-ModernBtn $mainCard '三阶段测试' 654 43 124 35 'secondary' { Start-AsyncOperation 'test' }

$null = Add-Text $mainCard '候选活跃端口：' 18 90 105 22 9 $false $cMuted
$candidateCombo = New-Object Windows.Forms.ComboBox
$candidateCombo.DropDownStyle = 'DropDownList'
$candidateCombo.SetBounds(122, 87, 386, 28)
$candidateCombo.Add_SelectedIndexChanged({
    if ($candidateCombo.SelectedItem -and ($candidateCombo.SelectedItem -match '^(http://\S+)')) {
        $field.Text = $Matches[1]
    }
})
$mainCard.Controls.Add($candidateCombo)

$startupOption = New-Object Windows.Forms.CheckBox
$startupOption.Text = '登录后自动恢复代理环境'
$startupOption.SetBounds(18, 128, 220, 26)
$startupOption.Checked = Test-Startup
$mainCard.Controls.Add($startupOption)

$machineOption = New-Object Windows.Forms.CheckBox
$machineOption.Text = '同时写入系统级全局环境（需 UAC 管理员）'
$machineOption.SetBounds(248, 128, 310, 26)
$machineOption.Checked = $true
$mainCard.Controls.Add($machineOption)

$verifyOption = New-Object Windows.Forms.CheckBox
$verifyOption.Text = '应用前先验证连接（推荐）'
$verifyOption.SetBounds(568, 128, 215, 26)
$verifyOption.Checked = $true
$mainCard.Controls.Add($verifyOption)

$null = Add-ModernBtn $mainCard '应用当前配置' 18 176 175 40 'primary' { Start-AsyncOperation 'apply' }
$null = Add-ModernBtn $mainCard '一键检测并应用' 205 176 185 40 'secondary' { Start-AsyncOperation 'auto-apply' }
$null = Add-ModernBtn $mainCard '备份并清除代理' 612 176 166 40 'danger' {
    $inc = $machineOption.Checked
    $tip = if ($inc) { '备份并清除【当前用户 + 系统全局】代理变量、Codex .env 代理项及登录恢复项？（系统代理与 VPN 保留）' } else { '备份并清除【当前用户】代理变量、Codex .env 代理项及登录恢复项？（系统全局环境保持不变）' }
    if ([Windows.Forms.MessageBox]::Show($form, $tip, '确认清除代理', 'YesNo', 'Warning') -ne 'Yes') { return }
    Clear-ProxySettings $inc
    $startupOption.Checked = $false
    $msg = "代理配置已备份并清除（范围：$(if($inc){'用户+系统全局'}else{'仅当前用户'})），已广播环境变更。"
    Write-History "clear · $msg"
    Refresh-Views
    $statusLabel.Text = $msg; $statusLabel.ForeColor = $cEmerald
}

$diagCard = New-Card $p0 22 380 796 142
$null = Add-Text $diagCard '分阶段连接诊断结果与生效提示' 18 12 420 22 10 $true $cText
$diagBox = New-Object Windows.Forms.TextBox
$diagBox.Multiline = $true; $diagBox.ReadOnly = $true; $diagBox.BorderStyle = 'None'
$diagBox.BackColor = [Drawing.Color]::FromArgb(247, 250, 252)
$diagBox.Font = New-Object Drawing.Font('Consolas', 9.5)
$diagBox.SetBounds(18, 38, 760, 88)
$diagBox.Text = "提示：点击【三阶段测试】可依次检测 1.本地 TCP 端口 → 2.HTTP CONNECT 隧道 → 3.外网 HTTPS → 4.OpenAI 节点可达性。`r`n应用配置后请保存工作并完全退出、重新打开 ChatGPT / Codex 桌面端。若无需写入系统级环境，可取消勾选 UAC 选项免弹窗应用。"
$diagCard.Controls.Add($diagBox)

$tipBanner = New-Card $p0 22 536 796 72
$tipBanner.BackColor = [Drawing.Color]::FromArgb(232, 246, 247)
$null = Add-Text $tipBanner "防干扰建议：写入用户或全局环境后，新打开的其他软件（如 ToDesk）也可能继承代理变量。`r`n如需仅让 ChatGPT 走代理而不影响其他软件，可前往左侧【应用入口】使用独立绿色代理方式启动。" 16 13 764 46 9 $false ([Drawing.Color]::FromArgb(16, 86, 94))

# -------------------- 页面 1：配置对照 --------------------
$p1 = $pages[1]
$cfgCard = New-Card $p1 22 16 796 365
$cfgGrid = New-Object Windows.Forms.DataGridView
$cfgGrid.SetBounds(14, 14, 768, 290)
$cfgGrid.AllowUserToAddRows = $false; $cfgGrid.AllowUserToDeleteRows = $false; $cfgGrid.ReadOnly = $true
$cfgGrid.RowHeadersVisible = $false; $cfgGrid.BackgroundColor = $cCard; $cfgGrid.BorderStyle = 'None'
$cfgGrid.AutoSizeColumnsMode = 'Fill'; $cfgGrid.SelectionMode = 'FullRowSelect'; $cfgGrid.RowTemplate.Height = 36
[void]$cfgGrid.Columns.Add('Name', '代理变量')
[void]$cfgGrid.Columns.Add('User', '当前用户环境')
[void]$cfgGrid.Columns.Add('Machine', '系统全局环境')
[void]$cfgGrid.Columns.Add('Env', 'Codex .env')
[void]$cfgGrid.Columns.Add('State', '对照状态')
$cfgGrid.Columns['Name'].FillWeight = 22
$cfgGrid.Columns['State'].FillWeight = 12
$cfgCard.Controls.Add($cfgGrid)

$null = Add-ModernBtn $cfgCard '复制脱敏诊断报告' 14 314 165 36 'secondary' {
    [Windows.Forms.Clipboard]::SetText((Get-Report))
    $statusLabel.Text = '已复制脱敏诊断报告（不含 .env 中其他无关配置）。'; $statusLabel.ForeColor = $cEmerald
}
$null = Add-ModernBtn $cfgCard '打开 .env 文件' 190 314 140 36 'secondary' {
    $ep = Join-Path $HOME '.codex\.env'
    if (Test-Path -LiteralPath $ep) { Start-Process notepad.exe -ArgumentList ('"' + $ep + '"') }
    else { $statusLabel.Text = '尚未创建 .codex\.env，请先应用一次代理配置。'; $statusLabel.ForeColor = $cAmber }
}
$null = Add-ModernBtn $cfgCard '打开配置目录' 342 314 145 36 'secondary' {
    $dir = Join-Path $HOME '.codex'
    [IO.Directory]::CreateDirectory($dir) | Out-Null
    Start-Process explorer.exe -ArgumentList ('"' + $dir + '"')
}

$cmdCard = New-Card $p1 22 396 796 212
$null = Add-Text $cmdCard '终端 PowerShell 与 Git 快捷代理命令（供已打开终端窗口一键粘贴使用）' 18 14 700 22 10 $true $cText
$psCmdBox = New-Object Windows.Forms.TextBox
$psCmdBox.ReadOnly = $true; $psCmdBox.SetBounds(18, 48, 600, 30); $psCmdBox.Font = New-Object Drawing.Font('Consolas', 9.5)
$cmdCard.Controls.Add($psCmdBox)
$null = Add-ModernBtn $cmdCard '复制终端命令' 630 45 148 34 'secondary' {
    [Windows.Forms.Clipboard]::SetText($psCmdBox.Text)
    $statusLabel.Text = '已复制 PowerShell 临时代理环境变量命令。'; $statusLabel.ForeColor = $cEmerald
}

$gitCmdBox = New-Object Windows.Forms.TextBox
$gitCmdBox.ReadOnly = $true; $gitCmdBox.SetBounds(18, 96, 600, 30); $gitCmdBox.Font = New-Object Drawing.Font('Consolas', 9.5)
$cmdCard.Controls.Add($gitCmdBox)
$null = Add-ModernBtn $cmdCard '复制 Git 命令' 630 93 148 34 'secondary' {
    [Windows.Forms.Clipboard]::SetText($gitCmdBox.Text)
    $statusLabel.Text = '已复制 Git 全局 HTTP/HTTPS 代理配置命令。'; $statusLabel.ForeColor = $cEmerald
}
$null = Add-Text $cmdCard '提示：SSH 形式仓库地址（git@github.com:...）不受 HTTP 代理变量控制，需使用 HTTPS 仓库地址或单独配置 SSH ProxyCommand。' 18 146 760 44 8.8 $false $cMuted

# -------------------- 页面 2：应用入口 --------------------
$p2 = $pages[2]
$gptCard = New-Card $p2 22 16 796 140
$null = Add-Text $gptCard 'ChatGPT 独立绿色代理入口（单次进程级注入，免修改全局环境）' 18 14 700 24 10.5 $true $cText
$null = Add-Text $gptCard '使用概览页填写的代理地址单次启动 ChatGPT 或生成桌面绿色快捷方式。启动前请先完全退出已运行的 ChatGPT。' 18 42 760 24 9 $false $cMuted
$null = Add-ModernBtn $gptCard '带代理直接启动 ChatGPT' 18 82 225 40 'primary' {
    $p = Normalize-Proxy $field.Text
    if (-not (Test-ProxyUri $p)) { throw '请先在概览页填写有效的 HTTP 代理地址' }
    $dir = Join-Path $env:LOCALAPPDATA 'ProxyHelper'; [IO.Directory]::CreateDirectory($dir) | Out-Null
    [IO.File]::WriteAllText((Join-Path $dir 'chatgpt-proxy.txt'), $p)
    Launch-ChatGPTWithProxy
    $statusLabel.Text = "已注入代理 ($p) 请求启动 ChatGPT。"; $statusLabel.ForeColor = $cEmerald
}
$null = Add-ModernBtn $gptCard '创建桌面绿色 ChatGPT 快捷方式' 258 82 275 40 'secondary' {
    if (-not $HelperExe) { throw '请从打包后的 ProxyHelper.exe 启动以绑定桌面快捷方式' }
    $p = Normalize-Proxy $field.Text
    if (-not (Test-ProxyUri $p)) { throw '请先在概览页填写有效的 HTTP 代理地址' }
    $null = Get-ChatGPTPath
    $dir = Join-Path $env:LOCALAPPDATA 'ProxyHelper'; [IO.Directory]::CreateDirectory($dir) | Out-Null
    [IO.File]::WriteAllText((Join-Path $dir 'chatgpt-proxy.txt'), $p)
    $shell = New-Object -ComObject WScript.Shell
    $link = $shell.CreateShortcut((Join-Path ([Environment]::GetFolderPath('Desktop')) 'ChatGPT - Green Proxy.lnk'))
    $link.TargetPath = $HelperExe; $link.Arguments = '--chatgpt'; $link.WorkingDirectory = Split-Path $HelperExe
    $link.IconLocation = (Join-Path $RuntimeDirectory 'ChatGPT-Green.ico') + ',0'
    $link.Save()
    $statusLabel.Text = '已在桌面创建「ChatGPT - Green Proxy」快捷方式。'; $statusLabel.ForeColor = $cEmerald
    [void][Windows.Forms.MessageBox]::Show($form, '已在桌面创建绿色代理快捷方式。启动前请完全退出已运行的 ChatGPT。', '创建成功', 'OK', 'Information')
}

$customAppCard = New-Card $p2 22 172 796 436
$null = Add-Text $customAppCard '自定义应用代理 / 直连快捷入口生成器' 18 14 480 24 10.5 $true $cText
$null = Add-Text $customAppCard '勾选应用将生成【· 代理】快捷方式；不勾选则生成强制清空代理变量的【· 直连】快捷方式（如 ToDesk）。' 18 40 620 22 9 $false $cMuted

$appList = New-Object Windows.Forms.CheckedListBox
$appList.SetBounds(18, 72, 760, 285)
$appList.CheckOnClick = $true
$appList.Font = New-Object Drawing.Font('Consolas', 10)
$customAppCard.Controls.Add($appList)

$appListFile = Join-Path $env:LOCALAPPDATA 'ProxyHelper\applications.json'
if (Test-Path -LiteralPath $appListFile) {
    try {
        foreach ($item in ([IO.File]::ReadAllText($appListFile) | ConvertFrom-Json)) {
            $p = [string]$item.Path; if (-not $p) { $p = [string]$item.path }
            if ($p) { [void]$appList.Items.Add($p, [bool]($item.Selected -or $item.selected)) }
        }
    } catch {}
}

$null = Add-ModernBtn $customAppCard '添加应用 (.exe)…' 18 374 155 38 'secondary' {
    $dlg = New-Object Windows.Forms.OpenFileDialog
    $dlg.Filter = '应用程序 (*.exe)|*.exe'; $dlg.Multiselect = $true
    if ($dlg.ShowDialog() -eq 'OK') {
        foreach ($fn in $dlg.FileNames) {
            if (-not $appList.Items.Contains($fn)) { [void]$appList.Items.Add($fn, $true) }
        }
    }
}
$null = Add-ModernBtn $customAppCard '全选' 184 374 80 38 'secondary' { for ($i = 0; $i -lt $appList.Items.Count; $i++) { $appList.SetItemChecked($i, $true) } }
$null = Add-ModernBtn $customAppCard '反选' 274 374 80 38 'secondary' { for ($i = 0; $i -lt $appList.Items.Count; $i++) { $appList.SetItemChecked($i, -not $appList.GetItemChecked($i)) } }
$null = Add-ModernBtn $customAppCard '打开入口目录' 430 374 155 38 'secondary' {
    $ld = Join-Path $env:LOCALAPPDATA 'ProxyHelper\AppLaunchers'
    [IO.Directory]::CreateDirectory($ld) | Out-Null
    Start-Process explorer.exe -ArgumentList ('"' + $ld + '"')
}
$null = Add-ModernBtn $customAppCard '生成应用快捷方式' 598 374 180 38 'primary' {
    $p = Normalize-Proxy $field.Text
    if (-not (Test-ProxyUri $p)) { throw '请先在概览页填写有效的 HTTP 代理地址' }
    if ($appList.Items.Count -eq 0) { throw '请先添加至少一个应用程序 (.exe)' }
    $ld = Join-Path $env:LOCALAPPDATA 'ProxyHelper\AppLaunchers'; [IO.Directory]::CreateDirectory($ld) | Out-Null
    foreach ($old in (Get-ChildItem -LiteralPath $ld -File -ErrorAction SilentlyContinue)) {
        if ($old.Name -match '^app-\d+.*\.(ps1|lnk)$') { Remove-Item -LiteralPath $old.FullName -Force }
    }
    $savedArr = @()
    $shell = New-Object -ComObject WScript.Shell
    for ($i = 0; $i -lt $appList.Items.Count; $i++) {
        $exePath = [string]$appList.Items[$i]
        $sel = $appList.GetItemChecked($i)
        $name = [IO.Path]::GetFileNameWithoutExtension($exePath)
        $savedArr += @{ Name = $name; Path = $exePath; Selected = $sel }
        $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes((@{ Path = $exePath; Proxy = $p; Selected = $sel } | ConvertTo-Json -Compress)))
        $code = @'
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
        $sp = Join-Path $ld "app-$i.ps1"
        [IO.File]::WriteAllText($sp, $code.Replace('__DATA__', $b64), (New-Object Text.UTF8Encoding($true)))
        $safe = $name -replace '[<>:"/\\|?*]', '_'
        $lnk = $shell.CreateShortcut((Join-Path $ld ("app-$i-$safe-" + $(if ($sel) { '代理' } else { '直连' }) + '.lnk')))
        $lnk.TargetPath = "$PSHOME\powershell.exe"
        $lnk.Arguments = '-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $sp + '"'
        $lnk.IconLocation = "$exePath,0"
        $lnk.Save()
    }
    ConvertTo-Json -InputObject $savedArr | Set-Content -Encoding UTF8 $appListFile
    Write-History "launchers · $p · 生成 $($savedArr.Count) 个应用专属快捷入口"
    $statusLabel.Text = "已生成 $($savedArr.Count) 个应用快捷方式，点击「打开入口目录」即可使用。"; $statusLabel.ForeColor = $cEmerald
}

# -------------------- 页面 3：历史与备份（内嵌表格 + 一键恢复 + 预览） --------------------
$p3 = $pages[3]
$bkCard = New-Card $p3 22 16 796 368
$bkTitleLbl = Add-Text $bkCard '自动备份管理（按时间最新排序）' 16 12 360 22 10.5 $true $cText

$bkGrid = New-Object Windows.Forms.DataGridView
$bkGrid.SetBounds(16, 42, 764, 266)
$bkGrid.AllowUserToAddRows = $false; $bkGrid.AllowUserToDeleteRows = $false; $bkGrid.RowHeadersVisible = $false
$bkGrid.BackgroundColor = $cCard; $bkGrid.BorderStyle = 'FixedSingle'; $bkGrid.SelectionMode = 'FullRowSelect'
$chkCol = New-Object Windows.Forms.DataGridViewCheckBoxColumn; $chkCol.Name = 'Sel'; $chkCol.HeaderText = '选'; $chkCol.Width = 42
[void]$bkGrid.Columns.Add($chkCol)
[void]$bkGrid.Columns.Add('Date', '创建时间'); $bkGrid.Columns['Date'].Width = 148; $bkGrid.Columns['Date'].ReadOnly = $true
[void]$bkGrid.Columns.Add('Kind', '备份类型'); $bkGrid.Columns['Kind'].Width = 128; $bkGrid.Columns['Kind'].ReadOnly = $true
[void]$bkGrid.Columns.Add('Size', '大小');     $bkGrid.Columns['Size'].Width = 82;  $bkGrid.Columns['Size'].ReadOnly = $true
[void]$bkGrid.Columns.Add('Path', '完整路径'); $bkGrid.Columns['Path'].Width = 340; $bkGrid.Columns['Path'].ReadOnly = $true
$bkCard.Controls.Add($bkGrid)

$null = Add-ModernBtn $bkCard '全选' 16 318 76 36 'secondary' { foreach ($r in $bkGrid.Rows) { $r.Cells[0].Value = $true } }
$null = Add-ModernBtn $bkCard '取消全选' 100 318 92 36 'secondary' { foreach ($r in $bkGrid.Rows) { $r.Cells[0].Value = $false } }
$null = Add-ModernBtn $bkCard '预览当前行' 202 318 118 36 'secondary' {
    if ($bkGrid.SelectedRows.Count -eq 0) { throw '请先在列表中点击选择一行备份' }
    $p = [string]$bkGrid.SelectedRows[0].Cells['Path'].Value
    $txt = [IO.File]::ReadAllText($p)
    if ($txt.Length -gt 3500) { $txt = $txt.Substring(0, 3500) + "`r`n...(已截断)" }
    [void][Windows.Forms.MessageBox]::Show($form, $(if ($txt) { $txt } else { '（空文件）' }), "备份预览 - $([IO.Path]::GetFileName($p))", 'OK', 'Information')
}
$null = Add-ModernBtn $bkCard '恢复当前行备份' 330 318 152 36 'primary' {
    if ($bkGrid.SelectedRows.Count -eq 0) { throw '请先在列表中点击选择要恢复的备份行' }
    $p = [string]$bkGrid.SelectedRows[0].Cells['Path'].Value
    $k = [string]$bkGrid.SelectedRows[0].Cells['Kind'].Value
    if ([Windows.Forms.MessageBox]::Show($form, "确认回滚恢复此【$k】备份？恢复前会自动备份当前配置。", '确认恢复备份', 'YesNo', 'Question') -ne 'Yes') { return }
    $msg = Restore-BackupFile $p
    Write-History "restore · $([IO.Path]::GetFileName($p)) · $msg"
    Refresh-Views
    $statusLabel.Text = $msg; $statusLabel.ForeColor = $cEmerald
}
$null = Add-ModernBtn $bkCard '删除勾选备份' 620 318 160 36 'danger' {
    $bkGrid.EndEdit() | Out-Null
    $paths = @($bkGrid.Rows | Where-Object { $_.Cells[0].Value -eq $true } | ForEach-Object { [string]$_.Cells['Path'].Value })
    if (-not $paths.Count) { throw '请先勾选要删除的备份文件' }
    if ([Windows.Forms.MessageBox]::Show($form, "永久删除选中的 $($paths.Count) 个备份？当前配置和历史日志将保留。", '确认永久删除', 'YesNo', 'Warning') -ne 'Yes') { return }
    $allowed = @(Get-BackupFiles | ForEach-Object { $_.FullName })
    $machinePaths = @($paths | Where-Object { $allowed -contains $_ -and [IO.Path]::GetDirectoryName($_) -eq $env:ProgramData })
    $count = 0; $failures = @()
    foreach ($path in $paths) {
        if (($allowed -contains $path) -and ($machinePaths -notcontains $path)) {
            try { Remove-Item -LiteralPath $path -Force; $count++ } catch { $failures += $_.Exception.Message }
        }
    }
    if ($machinePaths.Count) {
        $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject @($machinePaths) -Compress)))
        $code = @'
$ErrorActionPreference = 'Stop'
try {
    $paths = @([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('__PATHS__')) | ConvertFrom-Json)
    foreach ($p in $paths) {
        $f = Get-Item -LiteralPath $p -Force
        if ($f.DirectoryName -eq $env:ProgramData -and $f.Name -like 'ProxyHelper-machine-backup-*.json') { Remove-Item -LiteralPath $f.FullName -Force }
    }
    exit 0
} catch { exit 1 }
'@
        $cmd = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($code.Replace('__PATHS__', $b64)))
        $proc = Start-Process -FilePath "$PSHOME\powershell.exe" -ArgumentList @('-NoProfile', '-EncodedCommand', $cmd) -Verb RunAs -WindowStyle Hidden -PassThru
        $proc = Wait-Elevated $proc
        foreach ($mp in $machinePaths) { if (-not (Test-Path -LiteralPath $mp)) { $count++ } else { $failures += $mp } }
    }
    Write-History "删除备份 $count 个；失败 $($failures.Count) 个"
    Refresh-Views
    $statusLabel.Text = "已删除 $count 个备份文件。"; $statusLabel.ForeColor = $cEmerald
}

$histCard = New-Card $p3 22 396 796 214
$null = Add-Text $histCard '操作历史审计日志（最新记录置顶）' 16 12 360 22 10.5 $true $cText
$null = Add-ModernBtn $histCard '打开日志目录' 530 8 122 30 'secondary' {
    $dir = Join-Path $env:LOCALAPPDATA 'ProxyHelper'; [IO.Directory]::CreateDirectory($dir) | Out-Null
    Start-Process explorer.exe -ArgumentList ('"' + $dir + '"')
}
$null = Add-ModernBtn $histCard '清空日志' 662 8 118 30 'secondary' {
    $lp = Join-Path $env:LOCALAPPDATA 'ProxyHelper\history.log'
    if (Test-Path -LiteralPath $lp) { Remove-Item -LiteralPath $lp -Force }
    Refresh-Views
    $statusLabel.Text = '已清空操作历史记录。'; $statusLabel.ForeColor = $cEmerald
}
$histBox = New-Object Windows.Forms.TextBox
$histBox.Multiline = $true; $histBox.ReadOnly = $true; $histBox.ScrollBars = 'Vertical'
$histBox.Font = New-Object Drawing.Font('Consolas', 9)
$histBox.SetBounds(16, 44, 764, 154)
$histCard.Controls.Add($histBox)

# -------------------- 页面 4：启动项管理 --------------------
$p4 = $pages[4]
$stCard = New-Card $p4 22 16 796 260
$startupStatusLbl = Add-Text $stCard '' 18 16 760 54 11 $true $cText
$null = Add-Text $stCard '启用「登录代理环境自动恢复」后，每次登录系统会自动运行隐藏脚本刷新当前用户代理变量；移除启动项不会清除已生效配置。' 18 76 760 40 9.2 $false $cMuted

$null = Add-ModernBtn $stCard '安装 / 更新登录环境恢复项' 18 128 235 40 'primary' { Start-AsyncOperation 'startup' }
$null = Add-ModernBtn $stCard '移除登录环境恢复项' 268 128 195 40 'danger' {
    if ([Windows.Forms.MessageBox]::Show($form, '确认移除登录环境恢复启动项？当前环境变量与 .env 将保留。', '确认移除', 'YesNo', 'Question') -ne 'Yes') { return }
    Remove-Startup
    $startupOption.Checked = $false
    Write-History 'startup-remove · 移除登录恢复启动项'
    Refresh-Views
    $statusLabel.Text = '已移除登录环境恢复启动项。'; $statusLabel.ForeColor = $cEmerald
}
$null = Add-ModernBtn $stCard '查看启动脚本目录' 478 128 165 40 'secondary' {
    $dir = Join-Path $env:LOCALAPPDATA 'ProxyHelper'; [IO.Directory]::CreateDirectory($dir) | Out-Null
    Start-Process explorer.exe -ArgumentList ('"' + $dir + '"')
}

$appAutoChk = New-Object Windows.Forms.CheckBox
$appAutoChk.Text = '登录 Windows 后自动打开代理配置助手主界面（与后台代理环境恢复相互独立）'
$appAutoChk.SetBounds(18, 196, 680, 30)
$rkInit = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -ErrorAction SilentlyContinue
$appAutoChk.Checked = ($null -ne $rkInit -and ($rkInit.PSObject.Properties.Name -contains 'ProxyHelperApp'))
$appAutoChk.Add_Click({
    if ($script:uiBusy) { return }
    try {
        if (-not $HelperExe) { throw '请从打包后的 ProxyHelper.exe 运行以设置开机自启动' }
        $rk = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
        if (-not (Test-Path $rk)) { New-Item -Path $rk -Force | Out-Null }
        if ($appAutoChk.Checked) {
            New-ItemProperty -Path $rk -Name 'ProxyHelperApp' -Value ('"' + $HelperExe + '"') -PropertyType String -Force | Out-Null
        } else {
            Remove-ItemProperty -Path $rk -Name 'ProxyHelperApp' -ErrorAction SilentlyContinue
        }
        $statusLabel.Text = '已更新助手开机自启动设置。'; $statusLabel.ForeColor = $cEmerald
    } catch {
        $appAutoChk.Checked = -not $appAutoChk.Checked
        [void][Windows.Forms.MessageBox]::Show($form, $_.Exception.Message, '设置提示', 'OK', 'Warning')
    }
})
$stCard.Controls.Add($appAutoChk)

$pathCard = New-Card $p4 22 292 796 170
$null = Add-Text $pathCard '托管配置文件路径清单' 18 14 400 22 10.5 $true $cText
$pathInfoBox = New-Object Windows.Forms.TextBox
$pathInfoBox.Multiline = $true; $pathInfoBox.ReadOnly = $true; $pathInfoBox.BorderStyle = 'None'
$pathInfoBox.BackColor = [Drawing.Color]::FromArgb(247, 250, 252)
$pathInfoBox.Font = New-Object Drawing.Font('Consolas', 9.5)
$pathInfoBox.SetBounds(18, 44, 760, 108)
$pathInfoBox.Text = "Codex 配置：$(Join-Path $HOME '.codex\.env')`r`n运行数据目录：$(Join-Path $env:LOCALAPPDATA 'ProxyHelper')`r`n登录恢复脚本：$(Join-Path $env:LOCALAPPDATA 'ProxyHelper\Set-ProxyEnv.ps1')`r`n应用快捷入口：$(Join-Path $env:LOCALAPPDATA 'ProxyHelper\AppLaunchers')"
$pathCard.Controls.Add($pathInfoBox)

# ==================== 快速状态刷新（纯本地读取，永不阻塞主线程网络） ====================

function Refresh-Views {
    $settings = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction SilentlyContinue
    $sysOn = ($null -ne $settings -and $settings.ProxyEnable -eq 1 -and [bool]$settings.ProxyServer)
    $sysAddr = if ($sysOn) { Normalize-Proxy ([string]$settings.ProxyServer -replace '^.*https?=([^;]+).*$', '$1') } else { '未启用' }

    $envPath = Join-Path $HOME '.codex\.env'
    $envMap = Parse-EnvMap $envPath

    $cfgGrid.Rows.Clear()
    $allEmpty = $true
    $allSynced = $true
    foreach ($k in $script:proxyKeys) {
        $u = [Environment]::GetEnvironmentVariable($k, 'User')
        $m = [Environment]::GetEnvironmentVariable($k, 'Machine')
        $e = $envMap[$k]
        if ($u -or $m -or $e) { $allEmpty = $false }
        $rowSame = ([bool]$u -and ($u -eq $e) -and (-not $machineOption.Checked -or $m -eq $u))
        if (-not $rowSame) { $allSynced = $false }
        $st = if ($rowSame) { '一致' } elseif (-not $u -and -not $m -and -not $e) { '未设置' } else { '差异' }
        [void]$cfgGrid.Rows.Add($k, $(if ($u) { $u } else { '未设置' }), $(if ($m) { $m } else { '未设置' }), $(if ($e) { $e } else { '未设置' }), $st)
    }
    if ($allEmpty) { $allSynced = $false }

    $userHttp = [Environment]::GetEnvironmentVariable('HTTP_PROXY', 'User')
    $hasStartup = Test-Startup

    $kpi1Val.Text = $sysAddr
    $kpi1Val.ForeColor = if ($sysOn) { $cEmerald } else { $cMuted }
    $kpi2Val.Text = if ($allSynced) { '已同步一致' } elseif ($allEmpty) { '未注入（干净）' } else { '存在差异' }
    $kpi2Val.ForeColor = if ($allSynced) { $cEmerald } elseif ($allEmpty) { $cMuted } else { $cAmber }
    $kpi3Val.Text = if ($userHttp) { $userHttp } else { '未注入代理' }
    $kpi3Sub.Text = "登录自动恢复：$(if($hasStartup){'已启用'}else{'未启用'})"

    $sideStateLbl.Text = if ($allSynced) { '● 代理环境已同步' } elseif ($allEmpty) { '○ 当前未注入代理' } else { '▲ 配置存在差异' }
    $sideStateLbl.ForeColor = if ($allSynced) { $cEmerald } elseif ($allEmpty) { $cMuted } else { $cAmber }
    $sideProxyLbl.Text = if ($userHttp) { $userHttp } else { '直连模式' }

    $eff = Normalize-Proxy $field.Text
    if (-not $eff) { $eff = if ($userHttp) { $userHttp } elseif ($sysOn) { $sysAddr } else { 'http://127.0.0.1:7890' } }
    $psCmdBox.Text  = "`$env:HTTP_PROXY=`"$eff`"; `$env:HTTPS_PROXY=`"$eff`"; `$env:ALL_PROXY=`"$eff`"; `$env:NO_PROXY=`"localhost,127.0.0.1,::1`""
    $gitCmdBox.Text = "git config --global http.proxy `"$eff`" && git config --global https.proxy `"$eff`""

    # 刷新备份表格
    $bks = @(Get-BackupFiles)
    $bkTitleLbl.Text = "自动备份管理（共 $($bks.Count) 个，按时间最新排序）"
    $navButtons[3].Text = "  历史与备份 ($($bks.Count))"
    $bkGrid.Rows.Clear()
    foreach ($f in $bks) {
        [void]$bkGrid.Rows.Add($false, $f.CreationTime.ToString('yyyy-MM-dd HH:mm:ss'), $f.BackupKind, "$($f.Length) B", $f.FullName)
    }

    # 刷新历史记录
    $lp = Join-Path $env:LOCALAPPDATA 'ProxyHelper\history.log'
    if (Test-Path -LiteralPath $lp) {
        $arr = @([IO.File]::ReadAllLines($lp) | Where-Object { $_.Trim() -ne '' })
        [Array]::Reverse($arr)
        $histBox.Text = ($arr | Select-Object -First 120) -join "`r`n"
    } else {
        $histBox.Text = '暂无历史操作记录。'
    }

    $startupStatusLbl.Text = "登录环境恢复启动项：$(if($hasStartup){'已安装启用'}else{'未安装'})`r`n作用范围：当前 Windows 用户登录会话自动执行恢复脚本。"
}

# ==================== 异步端口探测与三阶段验证调度 ====================

$script:asyncTimer = New-Object Windows.Forms.Timer
$script:asyncTimer.Interval = 90
$script:asyncKind = ''
$script:asyncTask = $null

function Start-AsyncDetect([bool]$updateStatus = $true) {
    $cands = @(Get-CandidateUrls)
    if ($cands.Count -eq 0) {
        if ($updateStatus) {
            $statusLabel.Text = '未发现任何候选 HTTP 代理端口。请先开启代理软件，或手动输入 http://127.0.0.1:端口。'
            $statusLabel.ForeColor = $cAmber
        }
        return
    }
    $script:asyncPending = $true
    $script:asyncKind = if ($updateStatus) { 'detect-manual' } else { 'detect-silent' }
    if ($updateStatus) { Set-Loading $true '正在异步探测本地活跃代理端口与 HTTP CONNECT 协议…' }
    $script:asyncTask = [ProxyConnection]::ProbeCandidatesAsync([string[]]$cands)
    $script:asyncTimer.Start()
}

function Start-AsyncOperation([string]$mode) {
    if ($mode -eq 'auto-apply') {
        $found = Find-Proxy
        if (-not $found) {
            $statusLabel.Text = '未检测到可用本地代理端口，请先开启代理软件或手动填写地址。'
            $statusLabel.ForeColor = $cDanger
            return
        }
        $field.Text = $found
        $mode = 'apply'
    }

    $proxy = Normalize-Proxy $field.Text
    if (-not (Test-ProxyUri $proxy)) {
        $statusLabel.Text = '请输入有效的 http://主机:端口（端口 1–65535，不支持账号密码）。'
        $statusLabel.ForeColor = $cDanger
        return
    }
    $field.Text = $proxy

    # 如果用户取消了「应用前验证连接」且当前是 apply 或 startup，可直接写入无需等待外网请求
    if (($mode -in @('apply', 'startup')) -and (-not $verifyOption.Checked)) {
        if ($mode -eq 'startup') {
            Set-Startup $proxy
            $startupOption.Checked = $true
            Write-History "startup · $proxy · 已更新登录恢复启动项（跳过外网验证）"
            Refresh-Views
            $statusLabel.Text = "已更新登录恢复启动项 → $proxy。"; $statusLabel.ForeColor = $cEmerald
        } else {
            $msg = Apply-Proxy $proxy $machineOption.Checked $startupOption.Checked
            Refresh-Views
            $statusLabel.Text = $msg; $statusLabel.ForeColor = $cEmerald
            [void][Windows.Forms.MessageBox]::Show($form, $msg, '应用完成', 'OK', 'Information')
        }
        return
    }

    $script:opMode = $mode
    $script:opProxy = $proxy
    $script:asyncPending = $true
    $script:asyncKind = 'verify'
    Set-Loading $true '正在异步执行分阶段连接验证（本地端口 → HTTP CONNECT → 外网 HTTPS）…'
    $script:asyncTask = [ProxyConnection]::TestDetailed($proxy, ($mode -eq 'test'))
    $script:asyncTimer.Start()
}

$script:asyncTimer.Add_Tick({
    if ($null -eq $script:asyncTask -or (-not $script:asyncTask.IsCompleted)) { return }
    $script:asyncTimer.Stop()
    $kind = $script:asyncKind
    $script:asyncPending = $false

    try {
        if ($kind -like 'detect-*') {
            $rawOut = [string]$script:asyncTask.Result
            $parts = $rawOut -split "`n"
            $winner = $parts[0].Trim()
            $candidateCombo.Items.Clear()
            for ($i = 1; $i -lt $parts.Count; $i++) {
                $seg = $parts[$i].Trim()
                if (-not $seg) { continue }
                $kv = $seg -split '\|', 2
                $tag = if ($kv[1] -eq 'OK') { '可用' } else { '不可用' }
                [void]$candidateCombo.Items.Add("$($kv[0])  [$tag]")
            }
            if ($winner) {
                $script:cachedDetected = $winner
                if (-not $field.Text.Trim() -or $kind -eq 'detect-manual') { $field.Text = $winner }
                if ($kind -eq 'detect-manual') {
                    $statusLabel.Text = "已检测到可用 HTTP CONNECT 代理：$winner（尚未写入配置）。"
                    $statusLabel.ForeColor = $cEmerald
                }
            } elseif ($kind -eq 'detect-manual') {
                $statusLabel.Text = '扫描完成，未找到可通过 HTTP CONNECT 握手的活跃代理端口。'
                $statusLabel.ForeColor = $cAmber
            }
        } elseif ($kind -eq 'verify') {
            $res = [string[]]$script:asyncTask.Result
            $head = $res[0]
            $bodyLines = if ($res.Length -gt 1) { $res[1..($res.Length - 1)] } else { @() }
            $diagBox.Text = ($bodyLines -join "`r`n")

            if (-not $head.StartsWith('OK|')) {
                $errMsg = '连接验证未通过，未修改现有配置：' + ($bodyLines -join ' ')
                Write-History "$($script:opMode)-blocked · $($script:opProxy) · $errMsg"
                $statusLabel.Text = $errMsg
                $statusLabel.ForeColor = $cDanger
                [void][Windows.Forms.MessageBox]::Show($form, ($bodyLines -join "`r`n") + "`r`n`r`n提示：如需离线或强制写入，可取消勾选「应用前先验证连接」。", '代理连接验证未通过', 'OK', 'Warning')
                return
            }

            $ms = $head.Split('|')[1]
            switch ($script:opMode) {
                'test' {
                    $msg = "连接测试通过（总耗时 $ms ms）。仅测试，未修改系统配置。"
                    Write-History "test · $($script:opProxy) · $msg"
                    $statusLabel.Text = $msg; $statusLabel.ForeColor = $cEmerald
                }
                'startup' {
                    Set-Startup $script:opProxy
                    $startupOption.Checked = $true
                    $msg = "已验证并更新登录环境恢复启动项 → $($script:opProxy)。"
                    Write-History "startup · $($script:opProxy) · $msg"
                    $statusLabel.Text = $msg; $statusLabel.ForeColor = $cEmerald
                    [void][Windows.Forms.MessageBox]::Show($form, $msg, '更新完成', 'OK', 'Information')
                }
                'apply' {
                    $msg = Apply-Proxy $script:opProxy $machineOption.Checked $startupOption.Checked
                    $statusLabel.Text = $msg; $statusLabel.ForeColor = $cEmerald
                    [void][Windows.Forms.MessageBox]::Show($form, $msg, '应用完成', 'OK', 'Information')
                }
            }
        }
    } catch {
        $statusLabel.Text = '操作失败：' + $_.Exception.Message
        $statusLabel.ForeColor = $cDanger
        Write-History $statusLabel.Text
        [void][Windows.Forms.MessageBox]::Show($form, $statusLabel.Text, '操作失败', 'OK', 'Error')
    } finally {
        Set-Loading $false
        Refresh-Views
    }
})

$form.KeyPreview = $true
$form.Add_KeyDown({
    if ($_.KeyCode -eq 'Escape' -and -not $script:uiBusy) { Select-Page 0; $_.Handled = $true }
    if ($_.Control -and $_.KeyCode -eq 'R' -and -not $script:uiBusy) { Refresh-Views; $_.Handled = $true }
})

# 初始化快速预填（0 网络等待，窗口秒开，随后异步扫描活跃端口）
$quickCands = @(Get-CandidateUrls)
if ($quickCands.Count -gt 0) { $field.Text = $quickCands[0] }
Select-Page 0
$form.Add_Shown({ Start-AsyncDetect $false })
[void]$form.ShowDialog()
