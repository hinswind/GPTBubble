# Loaded by Start-CodexPage.ps1. Only fresh plain or verified update launches are eligible.
function Get-DesktopRoots([int]$sessionId) {
    # Do not filter unknown/inaccessible main processes out of an ambiguous launch.
    Get-CimInstance Win32_Process -Filter "Name='ChatGPT.exe' AND SessionId=$sessionId" -Property ProcessId,CreationDate,ExecutablePath,CommandLine,SessionId |
        Where-Object { $_.CommandLine -notmatch '(?:^|\s)--type=' }
}

function Test-UpdateRestart($root) {
    # Match only the Store updater's launch. Never replay its token or treat
    # a link, file or another option as a restart.
    if (-not $root.ExecutablePath -or -not $root.CommandLine) { return $false }
    $exe = [regex]::Escape($root.ExecutablePath)
    $token = '[a-zA-Z0-9_{][a-zA-Z0-9_.{}-]*'
    return $root.CommandLine.Trim() -match ('^(?:"{0}"|{0})\s+--codex-update-attempt(?:(?:=|\s+)(?:"{1}"|{1}))?$' -f $exe,$token)
}

function Find-UpdatedStore($root) {
    # The new process can appear before AppX has published its new path.
    # Only retry Store discovery. Its delay counts against the launch deadline.
    $attempts = if (Test-UpdateRestart $root) { 6 } else { 1 }
    for ($i = 1; $i -le $attempts; $i++) {
        try {
            $store = Find-DesktopRuntime -StoreOnly
            if ($store.App -eq $root.ExecutablePath -or $i -eq $attempts) { return $store }
        } catch {
            if ($i -eq $attempts) { throw }
        }
        Start-Sleep -Milliseconds 600
    }
}

function Get-SettledRoots([int]$sessionId, [switch]$AtLogon) {
    # A second launch normally hands off to the first instance and exits.
    # Give Windows time to finish that handoff before choosing a process.
    $samples = if ($AtLogon) { 16 } else { 4 }
    for ($attempt = 0; $attempt -lt $samples; $attempt++) {
        $roots = @(Get-DesktopRoots $sessionId)
        if ($roots.Count -lt 2) { break }
        if ($samples -eq 4 -and $roots.Count -eq 2 -and
            ((Test-UpdateRestart $roots[0]) -or (Test-UpdateRestart $roots[1]))) { $samples = 16 }
        if ($attempt -lt $samples-1) { Start-Sleep -Milliseconds 150 }
    }
    $roots | Sort-Object @{Expression={ if ($_.CreationDate) { $_.CreationDate.ToUniversalTime() } }},ProcessId
}

function Get-DesktopTrayState {
    [CodexLaunchGuard]::TrayState()
}

function Wait-DesktopVacancy([int]$sessionId, [switch]$AfterExit) {
    # Called under the shared manual/automatic launch lease. Abandon this launch
    # immediately if the original icon or the login task wins the race.
    $clear = 0
    $until = [Environment]::TickCount64 + 12000
    $attempts = if ($AfterExit) { 65 } else { 8 }
    for ($attempt = 0; $attempt -lt $attempts -and [Environment]::TickCount64 -lt $until; $attempt++) {
        if (@(Get-DesktopRoots $sessionId).Count) { return $false }
        if ((Get-DesktopTrayState) -eq 'missing') {
            $clear++
            if ($clear -eq 2) { return $true }
        } else { $clear = 0 }
        Start-Sleep -Milliseconds 180
    }
    return $false
}

function Request-DesktopTrayRefresh($app, $runtime) {
    [CodexLaunchGuard]::RequestTrayRefresh($app, $runtime.App, $app.StartTime.ToFileTimeUtc())
}

$script:trayMonitor = @{ next = 0L; missing = $null; lastRequest = $null }
function Sync-DesktopTray($app, $runtime) {
    $now = [Environment]::TickCount64
    $monitor = $script:trayMonitor
    if ($now -lt $monitor.next) { return }
    $monitor.next = $now + 4000
    try {
        $state = Get-DesktopTrayState
        if ($state -ne 'missing') {
            $monitor.missing = $null
            if ($state -eq 'registered') { $monitor.lastRequest = $null }
            return
        }
        if ($app.HasExited -or ([DateTime]::UtcNow - $app.StartTime.ToUniversalTime()).TotalSeconds -lt 6) { return }
        $key = "$($app.Id)/$($app.StartTime.ToFileTimeUtc())"
        # Two missing samples on the same process, one request per outage.
        if ($monitor.missing -ne $key) { $monitor.missing = $key; return }
        if ($monitor.lastRequest -eq $key) { return }
        $created = $false
        $repair = [Threading.Mutex]::new($false, 'Local\GPTBubbleTrayRepair', [ref]$created)
        try {
            if (-not $created) { return }
            $roots = @(Get-DesktopRoots $app.SessionId)
            if ($roots.Count -ne 1 -or -not (Test-RootIdentity $roots[0] $app $runtime)) { return }
            $result = Request-DesktopTrayRefresh $app $runtime
            if ($result -eq 'no-host') { $monitor.next = $now + 30000; return }
            $monitor.lastRequest = $key
            if ($result -eq 'requested') {
                Start-Sleep -Milliseconds 350
                $result = Get-DesktopTrayState
            }
            if (Get-Command Write-GPTBubbleLog -ErrorAction SilentlyContinue) {
                Write-GPTBubbleLog 'INFO' "Codex 托盘重新登记结果 $result（PID=$($app.Id)）"
            }
        } finally { $repair.Dispose() }
    } catch {
        # A shell restart or an exiting client must not disrupt the quota session.
        $monitor.next = $now + 30000
    }
}

function Get-OtherTrayOwner($app) {
    [CodexLaunchGuard]::OtherTrayOwner($app.Id)
}

function Get-NewDuplicate($roots, $app, $runtime, $otherId, $armed, $now, $idle) {
    if ($roots.Count -ne 2 -or $otherId -eq $app.Id -or $app.HasExited) { return }
    $original = @($roots | Where-Object ProcessId -eq $app.Id)
    $extra = @($roots | Where-Object ProcessId -eq $otherId)
    if ($original.Count -ne 1 -or $extra.Count -ne 1 -or
        -not (Test-RootIdentity $original[0] $app $runtime) -or
        $extra[0].SessionId -ne $app.SessionId) { return }
    if ((Get-LaunchDecision $extra $runtime $armed ([DateTime]::MinValue) $now $idle) -ne 'candidate') { return }
    $age = ($now - $extra[0].CreationDate.ToUniversalTime()).TotalMilliseconds
    if ($idle -ge $age) { return $extra[0] }
}

function Sync-DesktopOwner($app, $runtime, $guard) {
    Sync-DesktopTray $app $runtime
    $now = [Environment]::TickCount64
    if ($now -lt $guard.next) { return }
    $guard.next = $now + 900
    try {
        $otherId = Get-OtherTrayOwner $app
        if (-not $otherId) { $guard.seen = 0; return }
        if ($otherId -eq $guard.seen) { return }
        $guard.seen = $otherId
        $roots = @(Get-SettledRoots $app.SessionId)
        $extra = Get-NewDuplicate $roots $app $runtime $otherId $guard.armed ([DateTime]::UtcNow) ([CodexLaunchGuard]::IdleMilliseconds())
        if (-not $extra -or [CodexLaunchGuard]::MainWindows($app.Id) -ne 1) { return }
        if ([CodexLaunchGuard]::MainWindows($otherId) -eq 0) {
            # A tray host can be created just before the new window appears.
            $guard.seen = 0
            return
        }
        $duplicate = [Diagnostics.Process]::GetProcessById($otherId)
        try {
            if (-not (Test-RootIdentity $extra $duplicate $runtime)) { return }
            $age = ([DateTime]::UtcNow - $duplicate.StartTime.ToUniversalTime()).TotalMilliseconds
            $since = [Environment]::TickCount64 - [long][Math]::Ceiling($age)
            if ($app.HasExited -or (Get-OtherTrayOwner $app) -ne $otherId) { return }
            $result = Request-LaunchExit $duplicate $runtime $since
            if (Get-Command Write-GPTBubbleLog -ErrorAction SilentlyContinue) {
                Write-GPTBubbleLog 'INFO' "重复普通启动 $result（PID=$otherId），保留 PID=$($app.Id)"
            }
        } finally { $duplicate.Dispose() }
    } catch {
        # The transient second process may have already exited on its own.
        $guard.next = $now + 4000
    }
}

function Start-BubbleFallback($app, $runtime, [switch]$PageOwner, $commands = $null, $latest = $null, [switch]$Prepare) {
    # Reuse the same launch lease and the legacy bar's own single-instance lock.
    # A dedicated STA lets us keep checking the tray and the owner while WPF runs.
    $lease = $space = $pipeline = $null
    $started = $false
    try {
        if (-not $PageOwner) {
            $created = $false
            $lease = [Threading.Mutex]::new($false, 'Local\GPTBubblePage', [ref]$created)
            if (-not $created) { return }
        }
        if ($app.HasExited) { return }
        $roots = @(Get-SettledRoots $app.SessionId)
        if ($roots.Count -ne 1 -or -not (Test-RootIdentity $roots[0] $app $runtime)) { return }
        $control = [hashtable]::Synchronized(@{
            App=$app; Stop=$false; Dismissed=$false; Commands=$commands; Latest=$latest; Ready=$false
            Preparing=$Prepare.IsPresent
        })
        $space = [runspacefactory]::CreateRunspace()
        $space.ApartmentState = 'STA'
        $space.ThreadOptions = 'ReuseThread'
        $space.Open()
        $pipeline = [PowerShell]::Create()
        $pipeline.Runspace = $space
        # Chromium can cover a layered WS_CHILD even while it is first in
        # z-order and passes hit testing. Keep the fallback on its own surface.
        $null = $pipeline.AddCommand((Join-Path $PSScriptRoot 'CodexUsageOverlay.ps1')).
            AddParameter('Fallback',$control).AddParameter('Floating')
        $pending = $pipeline.BeginInvoke()
        $started = $true
        if (-not $Prepare) { Write-PageStatus "已请求顶部居中 Bubble（PID=$($app.Id)）" }
        return @{Control=$control; Space=$space; Pipeline=$pipeline; Pending=$pending; Lease=$lease}
    } catch {
        Write-PageStatus "Bubble 初始化失败（$($_.Exception.GetType().Name)）"
    } finally {
        if (-not $started) {
            if ($pipeline) { $pipeline.Dispose() }
            if ($space) { $space.Dispose() }
            if ($lease) { $lease.Dispose() }
        }
    }
}

function Stop-BubbleFallback($bubble) {
    if (-not $bubble) { return }
    $bubble.Control.Stop = $true
    try {
        # Wait for the old window to disappear before allowing a DOM bar to show.
        $null = $bubble.Pipeline.EndInvoke($bubble.Pending)
        if ($bubble.Pipeline.HadErrors) { Write-PageStatus 'Bubble 运行异常' }
    } catch {
        Write-PageStatus "Bubble 已停止（$($_.Exception.GetType().Name)）"
    } finally {
        $bubble.Pipeline.Dispose()
        $bubble.Space.Dispose()
        if ($bubble.Lease) { $bubble.Lease.Dispose() }
    }
}

function Invoke-VerifiedPageLoop($runtime, $session, $guard, $stopSignal = $null) {
    # One owner for the whole lifetime, including retries. Never activate or
    # close the desktop here. Revalidate identity and port before every retry.
    $owner = $session.AppProcess
    $expectedPort = $session.Port
    $delay = 2
    $backup = $null
    $retry = $false
    try {
        while (!$owner.HasExited -and !($stopSignal -and $stopSignal.WaitOne(0))) {
            $startedAt = [Environment]::TickCount64
            try {
                if ($retry) {
                    $session = Get-LivePageSession $runtime $owner
                    if ($session.Port -ne $expectedPort) { throw 'Page endpoint changed' }
                    if ($backup) {
                        Stop-BubbleFallback $backup
                        $dismissed = $backup.Control.Dismissed
                        $backup = $null
                        if ($dismissed) { return }
                    }
                    Write-PageStatus '已核验原窗口，正在重连内嵌条'
                }
                $result = Start-QuotaSession $runtime $session {
                    Sync-DesktopOwner $owner $runtime $guard
                } -StopSignal $stopSignal
                if ($result -ne 'reload') { return }
                $delay = 2
            } catch {
                if ($owner.HasExited) { return }
                if ([Environment]::TickCount64 - $startedAt -gt 60000) { $delay = 2 }
                $reason = "$($_.Exception.GetType().Name) / $($_.InvocationInfo.ScriptLineNumber)"
                Write-PageStatus "内嵌连接中断（$reason），$delay 秒后重试"
                if ($delay -ge 8 -and !$backup) {
                    $backup = Start-BubbleFallback $owner $runtime -PageOwner
                }
                for ($i=0; $i -lt $delay; $i++) {
                    if (($stopSignal -and $stopSignal.WaitOne(0)) -or
                        ($backup -and $backup.Control.Dismissed) -or $owner.WaitForExit(1000)) { return }
                }
                $delay = [Math]::Min(60, 2 * $delay)
            }
            $retry = $true
        }
    } finally { if ($backup) { Stop-BubbleFallback $backup } }
}

function Connect-ExistingQuotaPage($app, $stopSignal) {
    $created = $false
    $lease = [Threading.Mutex]::new($false, 'Local\GPTBubblePage', [ref]$created)
    try {
        if (!$created) { return $false }
        $desktop = Find-DesktopRuntime
        $session = Get-LivePageSession $desktop $app
        $guard = @{armed=[DateTime]::UtcNow; next=0L; seen=0}
        Write-PageStatus '已核验现有增强窗口，正在连接'
        Invoke-VerifiedPageLoop $desktop $session $guard $stopSignal
        return $true
    } catch {
        Write-PageStatus "现有窗口未能接入（$($_.Exception.GetType().Name) / $($_.InvocationInfo.ScriptLineNumber)）"
        return $false
    } finally { $lease.Dispose() }
}

function Wait-DesktopExit($app, $runtime, $stop = $null, $guard = $null, [switch]$Fallback, [switch]$PageOwner, [switch]$UpdateRestart) {
    if (-not $guard) { $guard = @{armed=[DateTime]::UtcNow; next=0L; seen=0} }
    $bubble = $null
    $reported = $false
    $attempts = if ($UpdateRestart) { 6 } else { 1 }
    # A disconnected renderer expires its bar within 20 s plus one 4 s tick.
    $startAfter = if ($PageOwner) { [Environment]::TickCount64 + 25000 } else { 0L }
    try {
        while (-not $app.HasExited) {
            if ($stop -and $stop.WaitOne(0)) { return }
            if ($Fallback -and [Environment]::TickCount64 -ge $startAfter) {
                $bubble = Start-BubbleFallback $app $runtime -PageOwner:$PageOwner
                # Allow the previous page owner time to release its lease.
                # A started bar, including one the user dismisses, is never retried.
                $attempts--
                $Fallback = -not $bubble -and $attempts -gt 0
            }
            if ($bubble -and -not $reported -and $bubble.Control.Ready) {
                Write-PageStatus "顶部居中 Bubble 已显示额度（PID=$($app.Id)）"
                $reported = $true
            }
            if ($app.WaitForExit(1000)) { break }
            Sync-DesktopOwner $app $runtime $guard
        }
    } finally { Stop-BubbleFallback $bubble }
}

function Get-LaunchDecision($roots, $runtime, $started, $logon, $now, $idleMs, $updateSince = $started) {
    if ($roots.Count -ne 1) { return 'ambiguous' }
    $root = $roots[0]
    if ($root.ExecutablePath -ne $runtime.App -or -not $root.CreationDate) { return 'unknown' }
    $birth = $root.CreationDate.ToUniversalTime()
    $age = ($now - $birth).TotalMilliseconds
    # The manifest starts ChatGPT.exe with no switches. Do not drop links, files or options.
    $command = ([string]$root.CommandLine).Trim()
    if ($command -ne $runtime.App -and $command -ne ('"' + $runtime.App + '"')) {
        if (-not (Test-UpdateRestart $root)) { return 'arguments' }
        # Updates never inherit the extended login window. A recovering watcher
        # must not restart an already running client, even if it is still young.
        if ($birth -gt $updateSince -and $age -ge 0 -and $age -le [CodexLaunchGuard]::NormalLimitMs -and
            $idleMs -ge $age) { return 'update-candidate' }
        return 'update-restart'
    }
    $limit = [CodexLaunchGuard]::LaunchLimitMs($birth, $started, $logon)
    if ($birth -lt $started -and ($limit -eq [CodexLaunchGuard]::NormalLimitMs -or $idleMs -lt $age)) { return 'existing' }
    if ($age -lt 0 -or $age -gt $limit) { return 'stale' }
    if ($age -gt [CodexLaunchGuard]::NormalLimitMs -and $idleMs -lt $age) { return 'recent-input' }
    return 'candidate'
}

function Test-RootIdentity($root, $app, $runtime) {
    # WMI rounds the creation time to microseconds. Restart Manager uses the exact FILETIME.
    return ($root.ProcessId -eq $app.Id -and $app.SessionId -eq $root.SessionId -and
        $app.Path -eq $runtime.App -and -not $app.HasExited -and
        [Math]::Abs(($app.StartTime.ToUniversalTime() - $root.CreationDate.ToUniversalTime()).Ticks) -lt 10)
}

function New-LaunchActivity($app, $started, $logon, [bool]$requireIdle = $false) {
    [CodexLaunchGuard+LaunchActivity]::new($app, $started, $logon, $requireIdle)
}

function Wait-LaunchWindow($app, $activity, $stop) {
    while (-not $app.HasExited -and [DateTime]::UtcNow -lt $activity.UntilUtc) {
        $count = [CodexLaunchGuard]::MainWindows($app.Id)
        if ($count -eq 1) { return $true }
        if ($count -ne 0) { break }
        if ($stop.WaitOne(60)) { break }
    }
    return $false
}

function Request-LaunchExit($app, $runtime, $visibleSince, $activity = $null) {
    return [CodexLaunchGuard]::RequestNewCodexExit($app, $runtime.App,
        $app.StartTime.ToUniversalTime().ToFileTimeUtc(), $visibleSince, $false, $activity)
}

function Resolve-ActivationRace($roots, $owner, $runtime, [int]$port, [DateTime]$start) {
    # Called only after matching the PID returned by Windows to the owner of
    # the loopback listener chosen for this launch. The existing instance wins.
    if ($roots.Count -ne 2 -or $owner.HasExited -or $owner.StartTime -lt $start) { return }
    $own = @($roots | Where-Object ProcessId -eq $owner.Id)
    $other = @($roots | Where-Object ProcessId -ne $owner.Id)
    if ($own.Count -ne 1 -or $other.Count -ne 1 -or
        -not (Test-RootIdentity $own[0] $owner $runtime) -or
        $own[0].CommandLine -notmatch "(?:^|\s)--remote-debugging-port=$port(?:\s|$)" -or
        $other[0].ExecutablePath -ne $runtime.App -or $other[0].SessionId -ne $owner.SessionId -or
        -not $other[0].CreationDate -or -not $other[0].CommandLine) { return }
    $age = ([DateTime]::UtcNow - $owner.StartTime.ToUniversalTime()).TotalMilliseconds
    if ($age -lt 0 -or $age -gt 6000) { return }
    $since = [Environment]::TickCount64 - [long][Math]::Ceiling($age)
    $live = @(Get-DesktopRoots $owner.SessionId)
    $survivor = @($live | Where-Object { $_.ProcessId -eq $other[0].ProcessId -and
        $_.CreationDate -eq $other[0].CreationDate -and $_.ExecutablePath -eq $runtime.App })
    if ($live.Count -ne 2 -or $survivor.Count -ne 1 -or $owner.Id -notin $live.ProcessId) { return }
    $result = Request-LaunchExit $owner $runtime $since
    if ($result -eq 'accepted') { $null = $owner.WaitForExit(5000) }
    if (Get-Command Write-GPTBubbleLog -ErrorAction SilentlyContinue) {
        Write-GPTBubbleLog 'INFO' "启动冲突，仅本次增强实例请求退出 $result（PID=$($owner.Id)）"
    }
}

function Invoke-LaunchTakeover($app, $runtime, $started, $logon, $stop, [switch]$UpdateRestart) {
    $created = $false
    $lease = [Threading.Mutex]::new($false, 'Local\GPTBubblePage', [ref]$created)
    try {
        if (-not $created) { return 'already-managed' }
        $sessionId = $app.SessionId
        if ($UpdateRestart) { $logon = [DateTime]::MinValue }
        $activity = New-LaunchActivity $app $started $logon $UpdateRestart.IsPresent
        try {
            # Discovery only needed the Store identity. Check all page
            # dependencies once, while the input guard is active.
            $runtime = Find-DesktopRuntime
            $port = New-PagePort
            if (-not (Wait-LaunchWindow $app $activity $stop)) { return 'no-single-window' }
            # Explorer may still be initializing its notification area. Recheck
            # identity and input after waiting, immediately before requesting exit.
            $trayDeadline = [DateTime]::UtcNow.AddSeconds(8)
            while ($true) {
                $tray = Get-DesktopTrayState
                if ($tray -eq 'registered' -or (-not $UpdateRestart -and $tray -eq 'missing')) { break }
                if ((-not $activity.IsLogon -and -not $UpdateRestart) -or $app.HasExited -or [DateTime]::UtcNow -ge $trayDeadline -or
                    [DateTime]::UtcNow -ge $activity.UntilUtc) { return 'tray-unavailable' }
                if ($stop.WaitOne(250)) { return 'cancelled' }
            }
            $roots = @(Get-DesktopRoots $sessionId)
            $decision = Get-LaunchDecision $roots $runtime $started $logon ([DateTime]::UtcNow) ([CodexLaunchGuard]::IdleMilliseconds())
            if ($decision -eq 'stale') { return 'launch-expired' }
            $expected = if ($UpdateRestart) { 'update-candidate' } else { 'candidate' }
            if ($decision -ne $expected -or -not (Test-RootIdentity $roots[0] $app $runtime)) { return 'changed' }
            if ($stop.WaitOne(0)) { return 'cancelled' }
            $exitWait = if ($activity.IsLogon) { 20000 } else { 5000 }
            $result = Request-LaunchExit $app $runtime 0 $activity
        } finally { $activity.Dispose() }
        if ($result -ne 'accepted') { return $result }
        if (-not $app.WaitForExit($exitWait)) { return 'still-running' }
        if (@(Get-DesktopRoots $sessionId).Count) { return 'another-instance' }

        Write-GPTBubbleLog 'INFO' '新实例已正常退出，正在启动页面增强'
        Invoke-PageSession $runtime $port -RestoreOnLaunchError
        return 'finished'
    } finally { $lease.Dispose() }
}

function Get-FirstWatchLogon($started, $logon, [string]$directory) {
    # Run-GPTBubble owns the runner mutex. Record the logon once so a health
    # restart cannot gain another extended opportunity to close an existing app.
    if ([CodexLaunchGuard]::LaunchLimitMs($started,$started,$logon) -eq [CodexLaunchGuard]::NormalLimitMs) {
        return [DateTime]::MinValue
    }
    try {
        $null = [IO.Directory]::CreateDirectory($directory)
        $path = Join-Path $directory 'last-logon.txt'
        $key = $logon.Ticks.ToString()
        if ([IO.File]::Exists($path) -and [IO.File]::ReadAllText($path) -eq $key) { return [DateTime]::MinValue }
        [IO.File]::WriteAllText($path,$key,[Text.Encoding]::UTF8)
        return $logon
    } catch { return [DateTime]::MinValue }
}

function Find-WatchStore($started, $logon) {
    # The AppX service can still be starting when the scheduled task fires.
    # Retry discovery only, before claiming any launch or touching a client.
    $atLogon = [CodexLaunchGuard]::LaunchLimitMs($started,$started,$logon) -gt [CodexLaunchGuard]::NormalLimitMs
    for ($attempt = 0; ; $attempt++) {
        try { return Find-DesktopRuntime -StoreOnly }
        catch {
            if (-not $atLogon -or $attempt -ge 4) { throw }
            Start-Sleep -Milliseconds (500 -shl $attempt)
        }
    }
}

function Watch-CodexLaunch([switch]$CheckOnly) {
    $self = [Diagnostics.Process]::GetCurrentProcess()
    $started = $self.StartTime.ToUniversalTime()
    # An update may already have opened its new process while the old page
    # bridge is draining. Use the original watcher's birth for this path only.
    $updateSince = $started
    $attemptedUpdatePath = $null
    $sessionId = $self.SessionId
    Add-Type -Path (Join-Path $PSScriptRoot 'CodexLaunchGuard.cs')
    $logon = [CodexLaunchGuard]::LogonUtc()
    # Verify the Store identity even if the page-specific runtime is unavailable.
    # Full preflight is still mandatory before requesting any exit.
    if ($CheckOnly) {
        $runtime = Find-DesktopRuntime
        $roots = @(Get-DesktopRoots $sessionId)
        $decision = Get-LaunchDecision $roots $runtime $started $logon ([DateTime]::UtcNow) ([CodexLaunchGuard]::IdleMilliseconds())
        if (-not $roots.Count) { $decision = 'waiting' }
        return [pscustomobject]@{ Version=$runtime.Version; MainCount=$roots.Count; Decision=$decision; Tray=(Get-DesktopTrayState); AppId=$runtime.Launcher }
    }
    $runtime = Find-WatchStore $started $logon
    $logon = Get-FirstWatchLogon $started $logon (Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'GPTBubble')
    Write-GPTBubbleLog 'INFO' "冷启动和托盘监视就绪，商店版 $($runtime.Version)"
    $stop = [Threading.EventWaitHandle]::new($false, 'ManualReset', 'Local\GPTBubbleStopWatch')
    try {
        while (-not $stop.WaitOne(0)) {
            # Cheap idle check. Read process arguments only once a possible launch appears.
            $found = $false
            foreach ($process in [Diagnostics.Process]::GetProcessesByName('ChatGPT')) {
                try { if ($process.SessionId -eq $sessionId) { $found = $true } }
                catch { } finally { $process.Dispose() }
            }
            if (-not $found) {
                $null = $stop.WaitOne(350)
                continue
            }
            $app = $null
            $guard = $null
            $fallback = $false
            $updateRestart = $false
            try {
                $atLogon = $logon -ne [DateTime]::MinValue -and ([DateTime]::UtcNow - $logon).TotalSeconds -le 135
                $roots = @(Get-SettledRoots $sessionId -AtLogon:$atLogon)
                if (-not $roots.Count) { $null = $stop.WaitOne(500); continue }
                if ($roots.Count -eq 1 -and $roots[0].ExecutablePath -ne $runtime.App) {
                    $runtime = Find-UpdatedStore $roots[0]
                }
                $decision = Get-LaunchDecision $roots $runtime $started $logon ([DateTime]::UtcNow) ([CodexLaunchGuard]::IdleMilliseconds()) $updateSince
                if ($decision -eq 'update-candidate' -and $runtime.App -eq $attemptedUpdatePath) {
                    # A repeated updater activation for this Store build must
                    # not start a restart loop. Keep the update token private.
                    $decision = 'update-restart'
                }
                $app = [Diagnostics.Process]::GetProcessById($roots[0].ProcessId)
                $null = $app.Handle
                if ($roots.Count -eq 2 -and $roots[0].CreationDate -and $roots[1].CreationDate -and
                    $roots[0].CreationDate.ToUniversalTime() -lt $roots[1].CreationDate.ToUniversalTime()) {
                    # Simultaneous login and icon launches: retain the oldest. The
                    # second one is eligible only if it appeared after we started.
                    $guard = @{armed=$started; next=0L; seen=0}
                }
                if ($decision -in @('candidate','update-candidate') -and (Test-RootIdentity $roots[0] $app $runtime)) {
                    if ($stop.WaitOne(0)) { return }
                    $fallback = $true
                    $updateRestart = $decision -eq 'update-candidate'
                    $since = $started
                    if ($updateRestart) {
                        $since = $updateSince
                        $attemptedUpdatePath = $runtime.App
                        Write-GPTBubbleLog 'INFO' "已识别商店更新重启，检查页面增强条件（PID=$($app.Id)）"
                    }
                    $decision = Invoke-LaunchTakeover $app $runtime $since $logon $stop -UpdateRestart:$updateRestart
                    $fallback = $decision -notin @('finished','already-managed','cancelled','another-instance','already-exited')
                    # A previous page helper may be releasing its lease. Retry
                    # binding Bubble under the lease, never the exit request.
                    if ($updateRestart -and $decision -eq 'already-managed') { $fallback = $true }
                    if ($fallback) {
                        Write-PageStatus "本次未启用页面增强（$decision）"
                    }
                } elseif ($decision -in @('candidate','update-candidate')) {
                    $decision = 'changed'
                } elseif ($decision -eq 'update-restart') {
                    # Already active, timed out, or previously attempted update.
                    $updateRestart = Test-RootIdentity $roots[0] $app $runtime
                    $fallback = $updateRestart
                    if (-not $updateRestart) { $decision = 'changed' }
                } elseif ($decision -in @('existing','stale','recent-input')) {
                    $fallback = $true
                } elseif ($decision -eq 'arguments' -and
                    $roots[0].CommandLine -match '(?:^|\s)--remote-debugging-address=127\.0\.0\.1\s+--remote-debugging-port=\d+\s*$') {
                    # Reattach after a watcher restart only if nobody owns the page.
                    $fallback = -not (Connect-ExistingQuotaPage $app $stop)
                }
                Write-GPTBubbleLog 'INFO' "冷启动处理结果 $decision（PID=$($app.Id)）"
            } catch {
                # Never repeat a failed relaunch or expose process arguments in logs.
                if ($app) { Write-PageStatus '本次增强未完成，已停止重试。详见 GPTBubble.log' }
                Write-GPTBubbleLog 'WARN' "已跳过本轮接管 $($_.Exception.GetType().Name)（行 $($_.InvocationInfo.ScriptLineNumber)）"
                if (-not $app -or $app.HasExited) { $null = $stop.WaitOne(6500) }
            }
            # Any competing launch already present at this point stays protected.
            $started = [DateTime]::UtcNow
            $logon = [DateTime]::MinValue
            if ($app) {
                try {
                    # One decision per original process, including vetoes and tray restores.
                    Wait-DesktopExit $app $runtime $stop $guard -Fallback:$fallback -UpdateRestart:$updateRestart
                } finally { $app.Dispose() }
            }
        }
    } finally { $stop.Dispose() }
}
