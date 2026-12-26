[CmdletBinding()]
param([switch]$CheckOnly, [switch]$ApplyBuild)
# Only the project-owned, task-supervised native watcher supports a safe handoff.
# Neither the task nor a process tree is ever stopped here.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$exe = Join-Path $PSScriptRoot 'GPTBubble.exe'
$launcher = Join-Path $PSScriptRoot 'Launch-GPTBubble.vbs'
$wscript = Join-Path $env:WINDIR 'System32\wscript.exe'
$sessionId = [Diagnostics.Process]::GetCurrentProcess().SessionId
$task = @{TaskPath='\'; TaskName='GPTBubble'}
$staged = $null
$stop = $null
$created = $false
$lock = [Threading.Mutex]::new($false,'Local\GPTBubbleMaintenance',[ref]$created)
if (!$created) { $lock.Dispose(); throw '另一次助手更新仍在进行。' }

function Get-ManagedWatcher {
    $workers = @(Get-CimInstance Win32_Process -Filter "Name='GPTBubble.exe' AND SessionId=$sessionId")
    if ($workers.Count -ne 1 -or $workers[0].ExecutablePath -ne $exe -or
        $workers[0].CommandLine -notmatch ('^"{0}"\s+--watch\s*$' -f [regex]::Escape($exe))) {
        throw '未找到唯一的本项目原生监视器，保留现状。'
    }
    $item = $workers[0]
    $parent = Get-CimInstance Win32_Process -Filter "ProcessId=$($item.ParentProcessId) AND SessionId=$sessionId"
    if (!$parent -or $parent.ExecutablePath -ne $wscript -or
        $parent.CommandLine -notmatch ('^"{0}"\s+"{1}"\s*$' -f [regex]::Escape($wscript),[regex]::Escape($launcher)) -or
        $parent.CreationDate -gt $item.CreationDate) { throw '无法确认监视器的启动入口。' }
    $p = Get-Process -Id $item.ProcessId
    $null = $p.Handle
    if ($p.HasExited -or $p.Path -ne $exe -or [Math]::Abs(($p.StartTime - $item.CreationDate).TotalMilliseconds) -gt 2) {
        throw '助手身份已变化。'
    }
    return $p
}

function Get-DesktopSnapshot([string]$file) {
    $details = & $file --check | Out-String
    if ($LASTEXITCODE -ne 0) { throw '助手自检失败，未通过启动检查。' }
    if ($details -match 'roots=Some\(0\)') { return 'idle' }
    if ($details -notmatch 'roots=Some\(1\)' -or
        $details -notmatch 'pid=(\d+) kind=3 verified_loopback=true windows=\d+ active=true current_package=true') {
        throw '无法确认唯一、可原地连接的 Codex 实例，跳过重启。'
    }
    $client = Get-Process -Id ([int]$Matches[1])
    if ($client.ProcessName -ne 'ChatGPT' -or !$client.Responding -or $client.SessionId -ne $sessionId) {
        throw 'Codex 窗口暂不可用。'
    }
    return "$($client.Id)/$($client.StartTime.ToFileTimeUtc())"
}

try {
    $job = Get-ScheduledTask @task
    if ($job.State -ne 'Running' -or @($job.Actions).Count -ne 1 -or
        $job.Actions[0].Execute -ne $wscript -or $job.Actions[0].Arguments -ne ('"' + $launcher + '"') -or
        $job.Actions[0].WorkingDirectory -ne $PSScriptRoot -or !(Test-Path -LiteralPath $launcher)) {
        throw '计划任务不属于当前目录或未运行，跳过重启。'
    }
    $old = Get-ManagedWatcher
    $before = Get-DesktopSnapshot $exe
    if ($ApplyBuild) {
        $compiled = Join-Path $PSScriptRoot 'native\target\release\GPTBubble.exe'
        $staged = Join-Path $PSScriptRoot ("GPTBubble-stage-{0}.exe" -f [guid]::NewGuid().ToString('N'))
        [IO.File]::Copy($compiled,$staged)
        if ((Get-DesktopSnapshot $staged) -ne $before) { throw '检查新版本时 Codex 已变化，保留旧助手。' }
    }
    if ($before -ne 'idle') {
        $null = & $exe --reload-check | Out-String
        if ($LASTEXITCODE -ne 0) { throw '额度条已退出或由其他入口管理，保留现状。' }
    }
    if (![Threading.EventWaitHandle]::TryOpenExisting('Local\GPTBubbleStopWatch',[ref]$stop)) {
        throw '找不到正常停止信号，保留正在运行的助手。'
    }
    if ((Get-DesktopSnapshot $exe) -ne $before -or $old.HasExited -or
        (Test-Path -LiteralPath (Join-Path $env:LOCALAPPDATA 'GPTBubble\stopped.session'))) {
        throw '运行状态变化或已主动退出，取消更新。'
    }
    if ($CheckOnly) {
        return [pscustomobject]@{Ready=$true; Worker=$old.Id; Desktop=$before}
    }
    if (!$stop.Set()) { throw '助手未收到停止请求。' }
    $stop.Dispose()
    $stop = $null
    if (!$old.WaitForExit(15000)) { throw '助手尚未正常退出，未强制停止任何进程。' }

    # The supervisor exits on its own. A scheduled health check may have
    # already relaunched the watcher while the previous one was draining.
    try {
        if ($staged) { [IO.File]::Move($staged,$exe,$true) }
    } finally {
        $until = [Environment]::TickCount64 + 10000
        do {
            $state = (Get-ScheduledTask @task).State
            if ($state -eq 'Ready') { Start-ScheduledTask @task; break }
            if ($state -ne 'Running') { throw '计划任务当前不可用。' }
            if (Get-Process -Name GPTBubble -ErrorAction SilentlyContinue | Where-Object {
                $_.Path -eq $exe -and $_.SessionId -eq $sessionId
            }) { break }
            Start-Sleep -Milliseconds 200
        } while ([Environment]::TickCount64 -lt $until)
    }
    $until = [Environment]::TickCount64 + 25000
    do {
        Start-Sleep -Milliseconds 400
        $running = @(Get-Process -Name GPTBubble -ErrorAction SilentlyContinue | Where-Object {
            $_.SessionId -eq $sessionId -and $_.Path -eq $exe -and $_.Id -ne $old.Id
        })
        if ($running.Count -ne 1) { continue }
        if ($before -ne 'idle') {
            # The reload event is available before the first quota response.
            $status = Join-Path $env:LOCALAPPDATA 'GPTBubble\page-status.txt'
            if (![IO.File]::Exists($status) -or
                [IO.File]::GetLastWriteTimeUtc($status) -lt $running[0].StartTime.ToUniversalTime() -or
                (Get-Content -LiteralPath $status -Raw -Encoding utf8 -ErrorAction SilentlyContinue) -notmatch '\[Native\] 已启用内嵌额度条') { continue }
            $null = & $exe --reload-check | Out-String
            if ($LASTEXITCODE -ne 0) { continue }
        }
        $new = Get-ManagedWatcher
        if (!$new.HasExited -and $new.Id -eq $running[0].Id -and (Get-DesktopSnapshot $exe) -eq $before) {
            return [pscustomobject]@{PreviousWorker=$old.Id; Worker=$new.Id; Desktop=$before}
        }
        break
    } while ([Environment]::TickCount64 -lt $until)
    throw '未能核验助手重启结果，已停止重试，请查看 GPTBubble.log。'
} finally {
    if ($stop) { $stop.Dispose() }
    if ($staged -and [IO.File]::Exists($staged)) { [IO.File]::Delete($staged) }
    $lock.Dispose()
}
