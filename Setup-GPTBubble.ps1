[CmdletBinding()]
param([switch]$CheckOnly)

$ErrorActionPreference = 'Stop'
try {
    Write-Host 'GPTBubble 安装检查' -ForegroundColor Cyan
    Write-Host "安装目录：$PSScriptRoot"
    Write-Host '请先完整解压到固定目录。安装后不要移动或删除该目录。'
    if ($PSVersionTable.PSEdition -ne 'Core' -or $PSVersionTable.PSVersion.Major -lt 7) {
        throw '需要 PowerShell 7，请用 Install.cmd 启动安装。'
    }
    $missing = @()
    if (-not (Get-Command node.exe -ErrorAction SilentlyContinue)) {
        $missing += 'Node.js：在终端运行 winget install --id OpenJS.NodeJS.LTS --exact，然后重新打开 Install.cmd。'
    }
    $codex = Get-Command codex.cmd -ErrorAction SilentlyContinue
    if (-not $codex) {
        $missing += 'Codex CLI：安装 Node.js 后，在终端运行 npm.cmd install -g @openai/codex，然后重新打开 Install.cmd。'
    }
    foreach ($file in @('Start-CodexPage.ps1','Watch-CodexLaunch.ps1','CodexLaunchGuard.cs','codex-page.mjs','quota-bar.mjs','session-usage.mjs',
        'CodexUsageOverlay.ps1','Watch-CodexUsage.ps1','Get-CodexUsage.ps1','Run-GPTBubble.ps1','Launch-GPTBubble.vbs','Install-Startup.ps1')) {
        if (-not (Test-Path -LiteralPath (Join-Path $PSScriptRoot $file))) {
            $missing += "发行包缺少 $file，请完整解压后重试。"
        }
    }
    if ($missing.Count) {
        $missing | ForEach-Object { Write-Host $_ -ForegroundColor Yellow }
        throw '环境尚未准备好，完成上述步骤后重新安装。'
    }
    $check = & (Join-Path $PSScriptRoot 'Start-CodexPage.ps1') -Watch -CheckOnly
    Write-Host "环境与文件检查通过。Codex $($check.Version)"
    if ($CheckOnly) { return }
    Write-Host '安装后将监视 Codex 冷启动，正常退出新实例并重开一次，通过本机调试端口加载页面额度条。已打开的会话不会重启。'
    Write-Host '接下来检查你自己的 Codex CLI 登录状态（网页登录不代表 CLI 已登录）。'
    & $codex.Source login status
    if ($LASTEXITCODE -ne 0) {
        $answer = Read-Host '尚未登录。输入 Y 打开官方登录流程，或输入其他内容取消'
        if ($answer -notmatch '^(?i)y$') { throw '安装已取消，尚未注册启动项。' }
        & $codex.Source login
        if ($LASTEXITCODE -ne 0) { throw '登录未完成，请重新运行 Install.cmd。' }
    }
    Write-Host '验证账号能否读取 ChatGPT 用量…'
    $usage = & (Join-Path $PSScriptRoot 'Get-CodexUsage.ps1') | ConvertFrom-Json
    if (-not $usage.rateLimits) { throw '该账号未返回 ChatGPT 用量，请使用 ChatGPT 账号登录，而非 API Key。' }
    & (Join-Path $PSScriptRoot 'Install-Startup.ps1') | Out-Null
    Write-Host '安装完成。下次从原图标或 Windows 登录自启动打开 Codex 时将尝试加载页面额度条。' -ForegroundColor Green
    Write-Host '安装终端现在可以关闭。双击 start-overlay.cmd 可手动启动。'
}
catch {
    Write-Host "安装未完成：$($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
