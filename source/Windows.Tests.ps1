$ErrorActionPreference = 'Stop'

$winScript = Join-Path $PSScriptRoot '../Windows/ProxyHelper.ps1'
$desktopBackend = Join-Path $PSScriptRoot '../desktop/backend.ps1'

# 1. 验证两个核心 PowerShell 脚本均包含 UTF-8 BOM（防止 Windows PowerShell 5.1 中文乱码报错）
foreach ($scriptFile in @($winScript, $desktopBackend)) {
    $bytes = [IO.File]::ReadAllBytes($scriptFile)
    if ($bytes.Length -lt 3 -or $bytes[0] -ne 0xEF -or $bytes[1] -ne 0xBB -or $bytes[2] -ne 0xBF) {
        throw "Missing UTF-8 BOM in $scriptFile"
    }
    $tokens = $null; $errors = $null
    $parsedAst = [System.Management.Automation.Language.Parser]::ParseFile($scriptFile, [ref]$tokens, [ref]$errors)
    if ($errors.Count) { throw "Syntax error in ${scriptFile}: $($errors.Message -join '; ')" }

    $innerScripts = @($parsedAst.FindAll({
        param($n)
        $n -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $n.Value.TrimStart().StartsWith('$ErrorActionPreference')
    }, $true))
    if ($innerScripts.Count -lt 3) { throw "Expected >= 3 embedded helper scripts in $scriptFile, found $($innerScripts.Count)" }
    foreach ($item in $innerScripts) {
        $t = $null; $e = $null
        [System.Management.Automation.Language.Parser]::ParseInput($item.Value, [ref]$t, [ref]$e) | Out-Null
        if ($e.Count) { throw "Embedded script syntax error in ${scriptFile}: $($e.Message -join '; ')" }
    }
}

# 2. 提取核心函数并在隔离沙盒中执行完整单元测试
$tokens = $null; $errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($winScript, [ref]$tokens, [ref]$errors)
$targetFuncs = @('Normalize-Proxy', 'Test-ProxyUri', 'Parse-EnvMap', 'Set-Startup', 'Test-Startup', 'Remove-Startup', 'Get-BackupFiles', 'Restore-BackupFile', 'Broadcast-Environment')
$functions = $ast.FindAll({
    param($n)
    $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in $targetFuncs
}, $true)
foreach ($f in $functions) { Invoke-Expression $f.Extent.Text }
$script:proxyKeys = @('HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'NO_PROXY', 'NODE_USE_ENV_PROXY')

# 验证地址规范化与合法性校验
if ((Normalize-Proxy '127.0.0.1:7890') -ne 'http://127.0.0.1:7890') { throw 'Normalize-Proxy failed on bare host:port' }
if ((Normalize-Proxy 'http://127.0.0.1:7891/') -ne 'http://127.0.0.1:7891') { throw 'Normalize-Proxy failed on trailing slash' }
if (-not (Test-ProxyUri 'http://127.0.0.1:18080')) { throw 'Valid URI rejected' }
if (Test-ProxyUri 'socks5://127.0.0.1:1080') { throw 'SOCKS5 URI should be rejected' }
if (Test-ProxyUri 'http://user:pass@127.0.0.1:8080') { throw 'UserInfo URI should be rejected' }
if (Test-ProxyUri 'http://127.0.0.1:65536') { throw 'Out-of-range port should be rejected' }

# Mock Windows 注册表 cmdlets 以支持跨平台离线验证
function Test-Path {
    param($Path, $LiteralPath)
    if ($Path -like 'HKCU:*') { return $true }
    if ($LiteralPath) { return (Microsoft.PowerShell.Management\Test-Path -LiteralPath $LiteralPath) }
    return (Microsoft.PowerShell.Management\Test-Path -Path $Path)
}
$script:runEntry = $null
function Get-ItemProperty {
    param($Path, $ErrorAction)
    if ($script:runEntry) { [pscustomobject]@{ ProxyHelper = $script:runEntry } } else { [pscustomobject]@{} }
}
function New-Item { param($Path, [switch]$Force) if ($Path -notlike 'HKCU:*') { throw 'Unexpected registry path' } }
function New-ItemProperty {
    param($Path, $Name, $Value, $PropertyType, [switch]$Force)
    if ($Name -ne 'ProxyHelper') { throw 'Unexpected registry name' }
    $script:runEntry = $Value
}
function Remove-ItemProperty {
    param($Path, $Name, $ErrorAction)
    if ($Name -ne 'ProxyHelper') { throw 'Unexpected registry name' }
    $script:runEntry = $null
}
function Broadcast-Environment {}

$taskRoot = Join-Path ([IO.Path]::GetTempPath()) ('ProxyHelper-Windows-Test-' + [Guid]::NewGuid())
$previousLocal = $env:LOCALAPPDATA
$previousHome = $HOME
$env:LOCALAPPDATA = $taskRoot
try {
    # 验证 Parse-EnvMap 支持 export 前缀与单双引号清理
    $mockEnv = Join-Path $taskRoot 'sample.env'
    [IO.Directory]::CreateDirectory($taskRoot) | Out-Null
    [IO.File]::WriteAllText($mockEnv, "OTHER=keep`r`nexport HTTP_PROXY=`"http://127.0.0.1:7890`"`r`nhttps_proxy='http://127.0.0.1:7890'`r`n")
    $parsed = Parse-EnvMap $mockEnv
    if ($parsed['HTTP_PROXY'] -ne 'http://127.0.0.1:7890' -or $parsed['HTTPS_PROXY'] -ne 'http://127.0.0.1:7890') {
        throw 'Parse-EnvMap quote/export parsing failed'
    }

    # 验证启动项安装、更新备份、恢复与卸载
    Set-Startup 'http://127.0.0.1:18080'
    if (-not (Test-Startup)) { throw 'Startup not installed' }
    $scriptPath = Join-Path $taskRoot 'ProxyHelper/Set-ProxyEnv.ps1'
    if (-not (Test-Path -LiteralPath $scriptPath)) { throw 'Script not created' }
    $code = [IO.File]::ReadAllText($scriptPath)
    if ($code -notmatch "FromBase64String\('([^']+)'\)") { throw 'Missing startup values' }
    $values = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Matches[1])) | ConvertFrom-Json
    if ($values.HTTP_PROXY -ne 'http://127.0.0.1:18080') { throw 'Incorrect proxy' }

    Set-Startup 'http://127.0.0.1:18081'
    $scriptBackups = @(Get-ChildItem (Join-Path $taskRoot 'ProxyHelper') -Filter 'Set-ProxyEnv.ps1.backup-*')
    if ($scriptBackups.Count -ne 1) { throw 'Missing Set-ProxyEnv backup' }

    # 验证一键恢复备份
    $restoreMsg = Restore-BackupFile $scriptBackups[0].FullName
    if ($restoreMsg -notlike '*已恢复*') { throw 'Restore-BackupFile failed' }
    $restoredCode = [IO.File]::ReadAllText($scriptPath)
    if ($restoredCode -notmatch "FromBase64String\('([^']+)'\)") { throw 'Restored script invalid' }
    $restoredValues = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Matches[1])) | ConvertFrom-Json
    if ($restoredValues.HTTP_PROXY -ne 'http://127.0.0.1:18080') { throw 'Restored proxy mismatch' }

    Remove-Startup
    if (Test-Startup) { throw 'Startup not removed' }
    if (Test-Path -LiteralPath $scriptPath) { throw 'Script not removed' }

    'PASS: UTF-8 BOM, AST syntax (Windows + Desktop backend + embedded scripts), URI normalize/validate, .env parser, startup lifecycle and backup restore verified'
} finally {
    $env:LOCALAPPDATA = $previousLocal
    if (Microsoft.PowerShell.Management\Test-Path -LiteralPath $taskRoot) {
        Remove-Item -LiteralPath $taskRoot -Recurse -Force
    }
}
