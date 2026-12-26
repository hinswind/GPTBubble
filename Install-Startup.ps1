[CmdletBinding()]
param(
    [switch]$Uninstall,
    [switch]$NoStart
)

$ErrorActionPreference = 'Stop'

$projectDirectory = Split-Path -Parent $PSCommandPath
$runnerScript = Join-Path $projectDirectory 'Run-GPTBubble.ps1'
$launcherScript = Join-Path $projectDirectory 'Launch-GPTBubble.vbs'
$pwshPath = 'C:\Program Files\PowerShell\7\pwsh.exe'
$wscriptPath = Join-Path $env:SystemRoot 'System32\wscript.exe'
$taskName = 'GPTBubble'
$startupDirectory = [Environment]::GetFolderPath('Startup')
$legacyShortcutPath = Join-Path $startupDirectory 'Codex Usage Overlay.lnk'

if ($Uninstall) {
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
    $watchStop = $null
    if ([Threading.EventWaitHandle]::TryOpenExisting('Local\GPTBubbleStopWatch', [ref]$watchStop)) {
        try { $null = $watchStop.Set() } finally { $watchStop.Dispose() }
    }
    if (Test-Path -LiteralPath $legacyShortcutPath) {
        Remove-Item -LiteralPath $legacyShortcutPath -Force
    }
    [pscustomobject]@{
        TaskName = $taskName
        Installed = $false
        Message = '已移除计划任务和旧版启动快捷方式。'
    }
    return
}

if (-not (Test-Path -LiteralPath $pwshPath)) {
    throw "未找到 PowerShell 7：$pwshPath"
}
if (-not (Test-Path -LiteralPath $runnerScript)) {
    throw "未找到启动器：$runnerScript"
}
if (-not (Test-Path -LiteralPath $launcherScript)) {
    throw "未找到无窗口启动器：$launcherScript"
}
if (-not (Test-Path -LiteralPath $wscriptPath)) {
    throw "未找到 Windows Script Host：$wscriptPath"
}

$currentUser = [Security.Principal.WindowsIdentity]::GetCurrent().Name
$arguments = '"{0}"' -f $launcherScript
$action = New-ScheduledTaskAction `
    -Execute $wscriptPath `
    -Argument $arguments `
    -WorkingDirectory $projectDirectory
$trigger = New-ScheduledTaskTrigger -AtLogOn -User $currentUser
$healthTrigger = New-ScheduledTaskTrigger `
    -Once `
    -At (Get-Date).AddMinutes(1) `
    -RepetitionInterval (New-TimeSpan -Minutes 1)
$principal = New-ScheduledTaskPrincipal `
    -UserId $currentUser `
    -LogonType Interactive `
    -RunLevel Limited
$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -StartWhenAvailable `
    -MultipleInstances IgnoreNew `
    -ExecutionTimeLimit ([TimeSpan]::Zero) `
    -RestartCount 20 `
    -RestartInterval (New-TimeSpan -Minutes 1)
$task = New-ScheduledTask `
    -Action $action `
    -Trigger @($trigger, $healthTrigger) `
    -Principal $principal `
    -Settings $settings `
    -Description 'GPTBubble 仅在 Codex 新启动时尝试重开一次，加载页面额度条。'

$existingTask = Get-ScheduledTask -TaskName $taskName -TaskPath '\' -ErrorAction SilentlyContinue
if ($existingTask -and $existingTask.State -eq 'Running') {
    # Never stop the scheduled process tree to update a running installation.
    # The restart helper validates the existing task and preserves its triggers.
    & (Join-Path $projectDirectory 'Restart-GPTBubble.ps1') -CheckOnly:$NoStart | Out-Null
    return [pscustomobject]@{
        TaskName = $existingTask.TaskName
        State = $existingTask.State
        User = $currentUser
        RestartCount = $existingTask.Settings.RestartCount
        RestartInterval = $existingTask.Settings.RestartInterval
        HealthCheckInterval = $existingTask.Triggers.Repetition.Interval | Where-Object { $_ } | Select-Object -First 1
        Launcher = $wscriptPath
        LogPath = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'GPTBubble\GPTBubble.log'
    }
}

Register-ScheduledTask -TaskName $taskName -InputObject $task -Force | Out-Null

# Remove the old one-shot startup entry only after the resilient task is registered.
if (Test-Path -LiteralPath $legacyShortcutPath) {
    Remove-Item -LiteralPath $legacyShortcutPath -Force
}
$stopMarkerPath = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'GPTBubble\stopped.session'
if (Test-Path -LiteralPath $stopMarkerPath) {
    Remove-Item -LiteralPath $stopMarkerPath -Force
}

if (-not $NoStart) {
    Start-ScheduledTask -TaskName $taskName
}

$registeredTask = Get-ScheduledTask -TaskName $taskName
[pscustomobject]@{
    TaskName = $registeredTask.TaskName
    State = $registeredTask.State
    User = $currentUser
    RestartCount = $registeredTask.Settings.RestartCount
    RestartInterval = $registeredTask.Settings.RestartInterval
    HealthCheckInterval = 'PT1M'
    Launcher = $wscriptPath
    LogPath = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'GPTBubble\GPTBubble.log'
}
