Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
$root=Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'Watch-CodexLaunch.ps1')
Add-Type -Path (Join-Path $root 'CodexLaunchGuard.cs')
# Even the minute-by-minute recovery task must not get a second long window.
$dir=Join-Path ([IO.Path]::GetTempPath()) ("SimLogon-"+[guid]::NewGuid())
$now=[DateTime]::UtcNow
try {
    if ((Get-FirstWatchLogon $now $now $dir) -ne $now -or
        (Get-FirstWatchLogon $now.AddSeconds(30) $now $dir) -ne [DateTime]::MinValue -or
        (Get-FirstWatchLogon $now.AddSeconds(95) $now $dir) -ne [DateTime]::MinValue) {throw 'Logon claim failed'}
} finally {
    if (Test-Path -LiteralPath (Join-Path $dir 'last-logon.txt')) {Remove-Item -LiteralPath (Join-Path $dir 'last-logon.txt')}
    if (Test-Path -LiteralPath $dir) {[IO.Directory]::Delete($dir)}
}
function Get-FirstWatchLogon($started,$logon) {
    if ($script:condition -eq 'recovery') {return [DateTime]::MinValue}
    return $logon
}

# Only test the PowerShell control flow. Replace every live OS boundary before evaluation.
$watch=(Get-Command Watch-CodexLaunch).ScriptBlock.ToString()
$take=(Get-Command Invoke-LaunchTakeover).ScriptBlock.ToString()
$watch=$watch.Replace('[Diagnostics.Process]::GetCurrentProcess()', '$script:selfStub').
    Replace('[Diagnostics.Process]::GetProcessById($roots[0].ProcessId)', '$script:proc').
    Replace("[Diagnostics.Process]::GetProcessesByName('ChatGPT')", '@($script:proc)').
    Replace('[CodexLaunchGuard]::LogonUtc()', '$script:login').
    Replace('[CodexLaunchGuard]::IdleMilliseconds()', '$script:idle').
    Replace('[DateTime]::UtcNow', '$script:clock')
$watch=$watch -replace '(?m)^\s*Add-Type .+$','' -replace '(?m)^\s*\$stop = \[Threading.EventWaitHandle\].+$','$stop = [Threading.ManualResetEvent]::new($false)'
$take=$take.Replace('[DateTime]::UtcNow', '$script:clock').Replace('[CodexLaunchGuard]::IdleMilliseconds()', '$script:idle').
    Replace('Local\GPTBubblePage', "Local\GPTBubbleSim-$([guid]::NewGuid())")
if (($watch+$take) -match 'Diagnostics.Process|CodexLaunchGuard|GPTBubbleStopWatch|GPTBubblePage|Add-Type') {throw 'Unmocked OS call'}
$loop=[scriptblock]::Create($watch)
. ([scriptblock]::Create("function Invoke-LaunchTakeover {$take}"))
# Run the real page handoff with a synthetic Store activation and renderer.
$tokens=$errors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'Start-CodexPage.ps1'),[ref]$tokens,[ref]$errors)
if ($errors) {throw ($errors | Out-String)}
$page=$ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-PageSession'},$true)
. ([scriptblock]::Create($page.Extent.Text))
$envStub=[pscustomobject]@{App='X:\Sim\ChatGPT.exe';Version='simulation'}
function Find-DesktopRuntime([switch]$StoreOnly) {
    if ($StoreOnly -and $script:condition -eq 'store' -and ++$script:discoveries -le 3) { throw 'AppX starting' }
    if ($StoreOnly -and $script:condition -eq 'update-handoff') {
        $script:discoveries++
        if ($script:discoveries -eq 2) { throw 'Package registration in progress' }
        if ($script:discoveries -lt 4) { return $script:previous }
    }
    if (-not $StoreOnly -and $script:condition -in @('dependency','update-dependency')) { throw 'Node unavailable' }
    $script:envStub
}
function Write-PageStatus($message) { if ($message -match 'synthetic-123') {throw 'Leaked token'} }
function Write-GPTBubbleLog($level,$message){
    if ($message -match 'synthetic-123') {throw 'Leaked token'}
    if ($level -eq 'WARN' -and $script:condition -in @('dependency','update-dependency')) { $script:decision='preflight'; return }
    if ($level -ne 'INFO') { throw $message }
    if ($message -match '冷启动处理结果 (\S+)（PID=') {$script:decision=$Matches[1]}
}
function Get-DesktopRoots {
    if (++$script:reads -gt 50) { throw 'unbounded loop' }
    if ($script:state -eq 'off') {return}
    $script:row
    if ($script:condition -eq 'update-handoff' -and $script:reads -lt 9) { $script:other }
    if($script:condition -eq 'two' -or ($script:condition -in @('race','update-race') -and $script:reads -gt 1) -or
        ($script:condition -eq 'forward' -and $script:reads -lt 10)){ $script:other }
}
function Get-DesktopTrayState {
    if ($script:state -eq 'off') {
        if ($script:condition -eq 'slow-tray' -and $script:reads -lt 17) {return 'registered'}
        $script:clears++
        return 'missing'
    }
    if ($script:condition -eq 'explorer' -and ++$script:trayPolls -le 2) {return 'unknown'}
    if ($script:condition -eq 'update-tray') { $script:clock=$script:clock.AddSeconds(7); return 'missing' }
    return 'registered'
}
function Wait-DesktopExit($app,$runtime,$stop,$guard,[switch]$Fallback,[switch]$UpdateRestart,[switch]$PageOwner){
    if (-not $stop) {
        if ($app.Id -ne 700004 -or $script:state -ne 'enhanced') {throw 'Unexpected replacement client'}
        if ($Fallback) {throw 'Duplicate bar after a healthy activation'}
        if ($script:condition -eq 'update-disconnect') {
            if ($script:tries -ne 2) {throw 'Expected one successful reattach'}
            $script:state='reconnected'
        }
        return
    }
    if ($UpdateRestart.IsPresent -ne ($script:condition -like 'update*')) {throw 'Unexpected update handling'}
    if ($script:condition -eq 'update-repeat' -and $app.Id -eq 700001) {
        if ($script:decision -ne 'finished' -or $Fallback) {throw 'First update was not enhanced'}
        $script:clock=$script:clock.AddSeconds(1)
        $script:state='ordinary'
        $script:row.CreationDate=$script:proc.StartTime=$script:clock.AddMilliseconds(-500)
        $script:row.ProcessId=$script:proc.Id=700003
        return
    }
    $script:backup=[int]$Fallback.IsPresent
    $null=$stop.Set()
}
function New-LaunchActivity($app,$started,$logon,$requireIdle) {
    $limit=[CodexLaunchGuard]::LaunchLimitMs($app.StartTime,$started,$logon)
    if ($script:condition -like 'update*' -and ($limit -ne 6000 -or -not $requireIdle)) {throw 'Update guard weakened'}
    $probe=[Threading.ManualResetEvent]::new($false)
    $probe | Add-Member NoteProperty IsLogon ($limit -gt 6000)
    $probe | Add-Member NoteProperty UntilUtc ($app.StartTime.AddMilliseconds($limit))
    return $probe
}
function New-PagePort { 55123 }
function Start-Sleep($Milliseconds) { $script:clock=$script:clock.AddMilliseconds($Milliseconds) }
function Wait-LaunchWindow {
    $script:clock=$script:clock.AddMilliseconds($script:elapsed)
    if($script:condition -in @('new-input','update-input')){$script:idle=0}
    if($script:condition -eq 'update-changed'){$script:row.CommandLine='"'+$envStub.App+'"'}
    return ($script:condition -notin @('hidden','update-hidden'))
}
function Request-LaunchExit($app) {
    if ($app.Id -ne 700001 -or $script:state -ne 'ordinary') {throw 'unexpected exit'}
    $script:requests++
    if ($script:condition -in @('veto','update-veto')) {return 'declined-351'}
    return 'accepted'
}
function Start-DesktopSession($runtime,$port,[switch]$RestoreOnLaunchError){
    if ($args.Count -or $port -ne 55123 -or -not $RestoreOnLaunchError) {throw 'Unexpected activation arguments'}
    if($script:state -ne 'off' -or !(Wait-DesktopVacancy 909 -AfterExit) -or $script:clears -ne 2) {throw 'not vacant'}
    $script:launches++
    $script:state='enhanced'
    $replacement=[pscustomobject]@{Id=700004;HasExited=$false}
    $replacement | Add-Member ScriptMethod WaitForExit {param($ms) $false}
    $replacement | Add-Member ScriptMethod Dispose {}
    [pscustomobject]@{AppProcess=$replacement;Port=$port}
}
function Get-LivePageSession($runtime,$app) {
    if ($app.Id -ne 700004) {throw 'Unexpected reconnect owner'}
    [pscustomobject]@{AppProcess=$app;Port=55123}
}
function Start-QuotaSession($runtime,$session) {
    if ($script:condition -eq 'update-disconnect' -and ++$script:tries -eq 1) {throw 'Simulated renderer disconnect'}
}
function Sync-DesktopOwner {throw 'No live tray access'}
function Start-Process {throw 'No real launches'}
function Get-CimInstance {throw 'No live processes'}
function Test-Login($name,$assistant,$client,$observed,$elapsed,$idle,$condition,$expected,$requests,$launches,$backup) {
    $script:login=[datetime]::UtcNow.Date
    $script:clock=$script:login.AddMilliseconds($observed)
    $script:idle=$idle; $script:elapsed=$elapsed; $script:condition=$condition
    $script:backup=-1; $script:trayPolls=0; $script:discoveries=0; $script:state='ordinary'; $script:decision=''; $script:reads=0; $script:requests=0; $script:launches=0; $script:clears=0
    $script:selfStub=[pscustomobject]@{StartTime=$script:login.AddMilliseconds($assistant);SessionId=909}
    $birth=$script:login.AddMilliseconds($client)
    $script:row=[pscustomobject]@{ProcessId=700001;SessionId=909;CreationDate=$birth;ExecutablePath=$envStub.App;CommandLine=('"'+$envStub.App+'"')}
    if($condition -eq 'link'){$script:row.CommandLine+=' codex://test'}
    if($condition -like 'update*'){$script:row.CommandLine+=' --codex-update-attempt=synthetic-123'}
    $script:other=$script:row.PSObject.Copy();$script:other.ProcessId=700002;$script:other.CreationDate=$birth.AddMilliseconds(10)
    if ($condition -eq 'update-handoff') {
        $script:previous=[pscustomobject]@{App='X:\Previous\ChatGPT.exe';Version='previous'}
        $script:other.ExecutablePath=$script:previous.App
        $script:other.CreationDate=$birth.AddHours(-6)
        $script:other.CommandLine='"'+$script:previous.App+'" --remote-debugging-address=127.0.0.1 --remote-debugging-port=55123'
    }
    $script:proc=[pscustomobject]@{Id=700001;SessionId=909;StartTime=$birth;Path=$envStub.App;HasExited=$false;Handle=123}
    $script:proc|Add-Member ScriptMethod Dispose {}
    $script:proc|Add-Member ScriptMethod WaitForExit {
        param($timeout)
        if($script:condition -eq 'slow-exit' -and $timeout -lt 15000){return $false}
        if($script:condition -in @('timeout','update-timeout')){return $false}
        $script:state=if($script:condition -in @('click','update-click')){'native-winner'}else{'off'}
        return $true
    }
    $script:tries=0
    & $loop
    if ($condition -eq 'update-disconnect' -and $script:state -ne 'reconnected') {throw 'Renderer did not reconnect'}
    if ($condition -eq 'update-handoff' -and ($script:reads -lt 9 -or $script:discoveries -ne 4)) {
        throw 'Did not wait for the previous process and delayed Store registration'
    }
    $actual="$script:decision/$script:requests/$script:launches"
    if($script:backup -ne $backup -or $actual -ne "$expected/$requests/$launches" -or $script:state -eq 'off'){throw "$name failed: $actual backup=$script:backup ending $script:state"}
    "PASS $name -> $actual ($script:state, fallback=$script:backup)"
}
# Times in ms from login: watcher, app, observation, additional delay, idle.
# Expected outcome, exit requests, enhanced launches, request for bound fallback.
Test-Login watcher-first   1000 5000 5350 1700 99999 none finished 1 1 0
Test-Login simultaneous    2000 2000 4750  500 99999 none finished 1 1 0
Test-Login app-first       3500 2000 6100  500 99999 none finished 1 1 0
Test-Login ahead-2501ms    4501 2000 7100  500 99999 none finished 1 1 0
Test-Login ahead-30s      32000 2000 36000 5000 99999 none finished 1 1 0
Test-Login late-login     61000 52000 65500 3000 99999 none finished 1 1 0
Test-Login slow-window     1000 2500 4500 35000 99999 none finished 1 1 0
Test-Login both-late      85000 90000 92500 9000 99999 none finished 1 1 0
Test-Login app-age-6001ms  1000 2500 4500 4001 99999 none finished 1 1 0
Test-Login app-age-44900ms 1000 2500 4500 42900 99999 none finished 1 1 0
Test-Login app-age-45001ms 1000 2500 4500 43001 99999 none launch-expired 0 0 1
Test-Login past-90s       92000 91000 94500 100 99999 none existing 0 0 1
Test-Login normal-slow     1000 98000 104001 100 99999 none stale 0 0 1
Test-Login previous-login  2000 -1000 3600 100 99999 none existing 0 0 1
Test-Login user-active     2600 1000 4200  200   200 none existing 0 0 1
Test-Login user-started    2600 1000 4200  200 99999 new-input changed 0 0 1
Test-Login user-while-slow 1000 2000 4000 9800 99999 new-input changed 0 0 1
Test-Login task-recovery  61000 49000 63500 100 99999 recovery existing 0 0 1
Test-Login tray-only       1500 3000 4250 44000 99999 hidden no-single-window 0 0 1
Test-Login app-login-link  1500 3000 4250  300 99999 link arguments 0 0 0
Test-Login store-update    1000 96500 97000 0 99999 update finished 1 1 0
Test-Login update-once     1000 96500 97000 0 99999 update-repeat update-restart 1 1 1
Test-Login update-at-logon 1000  2500  3100 5500 99999 update changed 0 0 1
Test-Login update-recovery 98000 96500 99000 0 99999 update update-restart 0 0 1
Test-Login update-active   1000 96500 97000 0   150 update update-restart 0 0 1
Test-Login update-new-input 1000 96500 97000 1000 99999 update-input changed 0 0 1
Test-Login update-changed  1000 96500 97000 0 99999 update-changed changed 0 0 1
Test-Login update-no-page  1000 96500 97000 0 99999 update-dependency preflight 0 0 1
Test-Login update-broken   1000 96500 97000 0 99999 update-disconnect finished 1 1 0
Test-Login update-hidden   1000 96500 97000 0 99999 update-hidden no-single-window 0 0 1
Test-Login update-no-tray  1000 96500 97000 0 99999 update-tray tray-unavailable 0 0 1
Test-Login update-race     1000 96500 97000 0 99999 update-race changed 0 0 1
Test-Login update-veto     1000 96500 97000 0 99999 update-veto declined-351 1 0 1
Test-Login update-timeout  1000 96500 97000 0 99999 update-timeout still-running 1 0 1
Test-Login update-click    1000 96500 97000 0 99999 update-click another-instance 1 0 0
Test-Login updated-running 490000 96500 492000 0 0 update update-restart 0 0 1
Test-Login appx-fresh 1000 96500 97000 0 99999 update-handoff finished 1 1 0
Test-Login appx-handoff 1000 96500 97000 0 0 update-handoff update-restart 0 0 1
Test-Login icon-in-gap     1500 3000 4250  300 99999 click another-instance 1 0 0
Test-Login double-root     1500 3000 4250  300 99999 two ambiguous 0 0 0
Test-Login new-competitor  1500 3000 4250  300 99999 race changed 0 0 1
Test-Login exit-refused    1500 3000 4250  300 99999 veto declined-351 1 0 1
Test-Login exit-timeout    1500 3000 4250  300 99999 timeout still-running 1 0 1
Test-Login slow-exit       1500 3000 4250  300 99999 slow-exit finished 1 1 0
Test-Login slow-tray       1500 3000 4250  300 99999 slow-tray finished 1 1 0
Test-Login late-explorer   1500 3000 4250  300 99999 explorer finished 1 1 0
Test-Login late-store      1000 1600 4500 14000 99999 store finished 1 1 0
Test-Login slow-forward    1000 1600 4500 14000 99999 forward finished 1 1 0
Test-Login page-unavailable 1000 1600 4500 1000 99999 dependency preflight 0 0 1
