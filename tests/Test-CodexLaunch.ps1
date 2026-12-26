# No live client access. Both the launch and the shutdown boundaries are test doubles.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'Watch-CodexLaunch.ps1')
Add-Type -Path (Join-Path $root 'CodexLaunchGuard.cs')
function Assert-Equal($value, $expected) {
    if ($value -ne $expected) { throw "Expected '$expected', got '$value' at $((Get-PSCallStack)[1].ScriptLineNumber)" }
}
$now = [DateTime]::UtcNow
$started = $now.AddMinutes(-10)
$logon = $now.AddHours(-3)
$runtime = [pscustomobject]@{App='C:\Test Directory\ChatGPT.exe'}
$one = [pscustomobject]@{ProcessId=112; SessionId=1; CreationDate=$now.AddSeconds(-1); ExecutablePath=$runtime.App; CommandLine=('"'+$runtime.App+'"')}
Assert-Equal (Get-LaunchDecision @($one) $runtime $started $logon $now 0) 'candidate'
Assert-Equal (Get-LaunchDecision @($one) $runtime $now $logon $now 2000) 'existing'
Assert-Equal (Get-LaunchDecision @($one) $runtime $now $now.AddSeconds(-10) $now 2000) 'candidate'
Assert-Equal (Get-LaunchDecision @($one) $runtime $now.AddSeconds(2) $now.AddSeconds(-10) $now.AddSeconds(2) 5000) 'candidate'
Assert-Equal (Get-LaunchDecision @($one) $runtime $now $now.AddSeconds(-10) $now 500) 'existing'
Assert-Equal (Get-LaunchDecision @($one) $runtime $started $logon $now.AddSeconds(6) 20000) 'stale'
Assert-Equal (Get-LaunchDecision @($one,$one) $runtime $started $logon $now 0) 'ambiguous'
Assert-Equal (Get-LaunchDecision @() $runtime $started $logon $now 0) 'ambiguous'
foreach ($suffix in @(' --codex-update-attempt=1234-abcd',' --codex-update-attempt "id_12"',' --codex-update-attempt')) {
    $update = $one.PSObject.Copy()
    $update.CommandLine += $suffix
    Assert-Equal (Get-LaunchDecision @($update) $runtime $now $logon $now 0) 'update-restart'
    Assert-Equal (Get-LaunchDecision @($update) $runtime $started $logon $now 2000) 'update-candidate'
    Assert-Equal (Get-LaunchDecision @($update) $runtime $now $logon $now 2000 $started) 'update-candidate'
    Assert-Equal (Get-LaunchDecision @($update) $runtime $now $logon $now 2000) 'update-restart'
    Assert-Equal (Get-LaunchDecision @($update) $runtime $started $logon $now 999) 'update-restart'
    Assert-Equal (Get-LaunchDecision @($update) $runtime $started $logon $now -1) 'update-restart'
    Assert-Equal (Get-LaunchDecision @($update) $runtime $started $logon $now.AddSeconds(5) 6000) 'update-candidate'
    Assert-Equal (Get-LaunchDecision @($update) $runtime $started $logon $now.AddMilliseconds(5001) 9000) 'update-restart'
}
foreach ($suffix in @(' --remote-debugging-port=1',' codex://chat',' --type=renderer',' --user-data-dir=test',' file.txt',
    ' --codex-update-attempt=abc codex://chat',' --codex-update-attempt=abc --user-data-dir=test',
    ' --codex-update-attempt-more=123',' --codex-update-attempt --hidden',' --codex-update-attempt=abc file.txt')) {
    $other = $one.PSObject.Copy()
    $other.CommandLine += $suffix
    Assert-Equal (Get-LaunchDecision @($other) $runtime $started $logon $now 0) 'arguments'
}
$other.ExecutablePath = 'D:\Elsewhere\ChatGPT.exe'
Assert-Equal (Get-LaunchDecision @($other) $runtime $started $logon $now 0) 'unknown'
Write-Output 'PASS: normal launch, logon race, existing, input, too late, ambiguous, special actions, foreign executable'

# Feed synthetic activity flags only. No desktop input, sleep or live window.
$interacted = [CodexLaunchGuard+LaunchActivity].GetMethod('Interacted',[Reflection.BindingFlags]'NonPublic,Static')
foreach ($sample in @(
    @($false,$false,$true, $false,20L,$false), # typing elsewhere
    @($true, $false,$false,$false,20L,$false), # just gained focus
    @($true, $false,$true, $true, 20L,$false), # mouse movement
    @($true, $true, $true, $true, 20L,$true),  # click or drag
    @($true, $false,$true, $false,20L,$true),  # typing or scroll
    @($true, $false,$true, $true,150L,$true)   # missed samples
)) {
    Assert-Equal ($interacted.Invoke($null, $sample[0..4])) $sample[5]
}
Write-Output 'PASS: other windows and pointer movement permit launch, clicks, stationary input and sampling gaps veto it'

$app = [pscustomobject]@{ Id=112; SessionId=1; StartTime=$one.CreationDate; Path=$runtime.App; HasExited=$false }
$app | Add-Member -MemberType ScriptMethod -Name WaitForExit -Value { param($timeout)
    $script:steps += 'wait'
    return ($script:scenario -ne 'timeout')
}
function New-PagePort { return 55000 }
function New-LaunchActivity {
    $script:probe = [Threading.ManualResetEvent]::new($false)
    $script:probe | Add-Member NoteProperty IsLogon $false
    return $script:probe
}
function Find-DesktopRuntime {
    $script:checks++
    Assert-Equal $script:probe.SafeWaitHandle.IsClosed $false
    return $script:runtime
}
function Write-GPTBubbleLog { }
function Get-DesktopTrayState { if ($script:scenario -eq 'shell-error') { return 'unknown' }; return 'missing' }
function Get-DesktopRoots {
    if ($script:steps -contains 'wait') {
        if ($script:scenario -eq 'competing') { return $one }
        return
    }
    if ($script:scenario -eq 'multiple') { return $one, $one }
    return $one
}
function Wait-LaunchWindow {
    if ($script:scenario -eq 'hidden') { return 0 }
    return [Environment]::TickCount64
}
function Request-LaunchExit($app,$runtime,$since,$activity) {
    Assert-Equal $activity $script:probe
    Assert-Equal $activity.SafeWaitHandle.IsClosed $false
    $script:steps += 'request'
    if ($script:scenario -eq 'veto') { return 'declined-351' }
    if ($script:scenario -eq 'input') { return 'input-in-window' }
    return 'accepted'
}
function Invoke-PageSession($runtime,$port,[switch]$RestoreOnLaunchError) {
    Assert-Equal $script:probe.SafeWaitHandle.IsClosed $true
    Assert-Equal $port 55000
    Assert-Equal $RestoreOnLaunchError.IsPresent $true
    $script:steps += 'launch'
    if ($script:scenario -eq 'fail') { throw 'simulated failure' }
}
# Use a private lease so the test cannot interfere with any live bar.
$takeover = (Get-Command Invoke-LaunchTakeover).ScriptBlock.ToString().Replace('Local\GPTBubblePage', "Local\GPTBubbleTest$PID")
$invoke = [scriptblock]::Create($takeover)
$stop = [Threading.ManualResetEvent]::new($false)
try {
    $lease = [Threading.Mutex]::new($false, "Local\GPTBubbleTest$PID")
    try { Assert-Equal (& $invoke $app $runtime $started $logon $stop) 'already-managed' }
    finally { $lease.Dispose() }
    foreach ($test in @(
        @('hidden','no-single-window',''), @('multiple','changed',''), @('reused','changed',''),
        @('cancel','cancelled',''), @('shell-error','tray-unavailable',''),
        @('veto','declined-351','request'), @('input','input-in-window','request'),
        @('expired','launch-expired',''),
        @('timeout','still-running','request,wait'), @('competing','another-instance','request,wait'),
        @('fail','simulated failure','request,wait,launch'), @('normal','finished','request,wait,launch')
    )) {
        $script:scenario = $test[0]
        $script:steps = @()
        $script:checks = 0
        $one.CreationDate = [DateTime]::UtcNow.AddSeconds(-1)
        if ($script:scenario -eq 'expired') { $one.CreationDate = [DateTime]::UtcNow.AddSeconds(-7) }
        $app.StartTime = $one.CreationDate
        if ($script:scenario -eq 'reused') { $app.StartTime = $app.StartTime.AddSeconds(-1) }
        if ($script:scenario -eq 'cancel') { $null = $stop.Set() } else { $null = $stop.Reset() }
        try { $result = & $invoke $app $runtime $started $logon $stop }
        catch { $result = $_.Exception.Message }
        Assert-Equal $result $test[1]
        Assert-Equal ($script:steps -join ',') $test[2]
        Assert-Equal $script:checks 1
        Assert-Equal $script:probe.SafeWaitHandle.IsClosed $true
    }
} finally { $stop.Dispose() }
Write-Output 'PASS: duplicate entry, invisible, changed identity, veto, cancel, input, timeout, competing launch, failure and exact shutdown-before-open order'

$tokens=$null; $errors=$null
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'Start-CodexPage.ps1'),[ref]$tokens,[ref]$errors)
if ($errors) { throw ($errors | Out-String) }
$definition = $ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Start-DesktopSession'}, $true)
. ([scriptblock]::Create($definition.Extent.Text))
function Write-PageStatus { }
function Start-StoreClient([int]$port) {
    Assert-Equal $port 55000
    $script:steps += 'enhanced'
    if ($script:case -eq 'pid-mismatch') { return 1234 }
    if ($script:case -eq 'late-completion') { throw [TimeoutException]::new('late completion') }
    throw [ArgumentException]::new('launch rejected')
}
function Start-Process($FilePath,$ArgumentList) {
    Assert-Equal $FilePath (Join-Path $env:WINDIR 'explorer.exe')
    Assert-Equal $ArgumentList 'shell:AppsFolder\OpenAI.Codex_2p2nqsd0c76g0!App'
    $script:steps += 'original'
}
function Get-DesktopRoots {
    $script:observations++
    if ($script:case -eq 'midway' -and $script:observations -eq 2) { return $one }
    if ($script:case -eq 'existing' -or ($script:case -eq 'competing' -and $script:steps.Count)) { return $one }
}
function Get-DesktopTrayState {
    if ($script:case -eq 'tray-present' -or ($script:case -eq 'tray-delayed' -and $script:observations -lt 3)) { return 'registered' }
    return 'missing'
}
function Get-NetTCPConnection { [pscustomobject]@{LocalAddress='127.0.0.1';OwningProcess=1235} }
function Get-Process { [pscustomobject]@{Id=1235} }
function Start-Sleep { }
foreach ($item in @(
    @('existing','Codex 进程或托盘尚未退出，跳过重复启动。',''),
    @('midway','Codex 进程或托盘尚未退出，跳过重复启动。',''),
    @('tray-present','Codex 进程或托盘尚未退出，跳过重复启动。',''),
    @('tray-delayed','launch rejected','enhanced,original'),
    @('late-completion','late completion','enhanced'),
    @('competing','launch rejected','enhanced'),
    @('error','launch rejected','enhanced,original'),
    @('pid-mismatch','临时端口不属于本次启动的 Codex，已取消连接。','enhanced')
)) {
    $script:case = $item[0]
    $script:steps = @()
    $script:observations = 0
    $message = $null
    try { Start-DesktopSession ([pscustomobject]@{Launcher=[CodexLaunchGuard]::AppId}) 55000 -RestoreOnLaunchError }
    catch { $message = $_.Exception.Message }
    Assert-Equal $message $item[1]
    Assert-Equal ($script:steps -join ',') $item[2]
    if ($script:case -eq 'tray-delayed') { Assert-Equal $script:observations 6 }
}
Write-Output 'PASS: no duplicate activation, original app ID recovery and exact PID matching'

# A live shell can finish forwarding a second click during either observation.
$one.CreationDate = [DateTime]::Now.AddSeconds(-1)
$app.StartTime = $one.CreationDate
$own = $one.PSObject.Copy()
$own.CommandLine += ' --remote-debugging-address=127.0.0.1 --remote-debugging-port=55000'
$native = $one.PSObject.Copy()
$native.ProcessId = 431
$startedAt = $app.StartTime.AddMilliseconds(-10)
$script:liveRoots = @($native,$own)
function Get-DesktopRoots {
    $script:observations++
    if ($script:case -eq 'handoff' -and $script:observations -gt 1) { return $native }
    return $script:liveRoots
}
$script:observations = 0
$script:case = 'handoff'
$settled = @(Get-SettledRoots 1)
Assert-Equal $settled.Count 1
Assert-Equal $settled[0].ProcessId 431
$script:case = 'simultaneous'
$script:steps = @()
function Request-LaunchExit($owner, $runtime, $since) {
    $script:steps += "exit-$($owner.Id)"
    return 'accepted'
}
Resolve-ActivationRace @($native,$own) $app $runtime 55001 $startedAt
Resolve-ActivationRace @($native,$own) $app $runtime 55000 $app.StartTime.AddMilliseconds(1)
Resolve-ActivationRace @($own,$native,$native) $app $runtime 55000 $startedAt
$script:liveRoots = @($own)
Resolve-ActivationRace @($native,$own) $app $runtime 55000 $startedAt
Assert-Equal $script:steps.Count 0
$script:liveRoots = @($own,$native)
Resolve-ActivationRace @($native,$own) $app $runtime 55000 $startedAt
Assert-Equal ($script:steps -join ',') 'exit-112,wait'
Write-Output 'PASS: concurrent activation yields only the new helper-owned process, never the native session'

$script:tray = 'registered'
$script:sent = 0
function Get-DesktopTrayState { return $script:tray }
function Request-DesktopTrayRefresh { $script:sent++; return 'requested' }
function Test-TrayPoll {
    $script:trayMonitor.next = 0
    Sync-DesktopTray $app $runtime
}
$app.StartTime = [DateTime]::Now.AddMinutes(-10)
$one.CreationDate = $app.StartTime
Test-TrayPoll
$script:tray = 'missing'
Test-TrayPoll
Test-TrayPoll
Assert-Equal $script:sent 0
$script:liveRoots = @($one)
$script:tray = 'registered'
Test-TrayPoll
$script:tray = 'missing'
Test-TrayPoll
Assert-Equal $script:sent 0
Test-TrayPoll
Test-TrayPoll
Assert-Equal $script:sent 1
$script:tray = 'registered'
Test-TrayPoll
$script:tray = 'unknown'
Test-TrayPoll
Test-TrayPoll
Assert-Equal $script:sent 1
Write-Output 'PASS: tray repair waits for one stable client, skips healthy or uncertain icons and does not loop'

$armed = [DateTime]::UtcNow.AddSeconds(-2)
$now = [DateTime]::UtcNow
$native.CreationDate = $now.AddSeconds(-1)
$both = @($one,$native)
$script:case = 'simultaneous'
$script:liveRoots = @($native,$one)
$ordered = @(Get-SettledRoots 1)
Assert-Equal $ordered[0].ProcessId $app.Id
Assert-Equal (Get-NewDuplicate $both $app $runtime 431 $armed $now 1500).ProcessId 431
Assert-Equal (Get-NewDuplicate $both $app $runtime 431 $now $now 1500) $null
Assert-Equal (Get-NewDuplicate $both $app $runtime 431 $armed $now 50) $null
Assert-Equal (Get-NewDuplicate $both $app $runtime 112 $armed $now 1500) $null
$native.CommandLine += ' --codex-update-attempt=synthetic'
Assert-Equal (Get-NewDuplicate $both $app $runtime 431 $armed $now 1500) $null
$native.CommandLine = $one.CommandLine
Assert-Equal (Get-NewDuplicate $both $app $runtime 431 $armed $now.AddSeconds(8) 10000) $null
$native.SessionId = 2
Assert-Equal (Get-NewDuplicate $both $app $runtime 431 $armed $now 1500) $null
$native.SessionId = 1
$native.CommandLine += ' codex://chat'
Assert-Equal (Get-NewDuplicate $both $app $runtime 431 $armed $now 1500) $null
Write-Output 'PASS: oldest instance preserved, no action against existing, interactive, cross-session or deep-link launches'

# Simulate both entry points all the way through activation, including the
# late second process before the shell forwards the click to the first one.
function Start-StoreClient([int]$port) {
    Assert-Equal $port 55000
    $script:steps += 'activate'
    $app.StartTime = [DateTime]::Now
    $own.CreationDate = $app.StartTime
    return $app.Id
}
function Get-Process($Id) { Assert-Equal $Id $app.Id; return $app }
function Get-NetTCPConnection { [pscustomobject]@{LocalAddress='127.0.0.1';OwningProcess=$app.Id} }
function Get-DesktopRoots {
    if (-not $script:steps.Count) { return }
    $script:observations++
    if ($script:observations -eq 1) { return $own,$native }
    return $own
}
$app.SessionId = [Diagnostics.Process]::GetCurrentProcess().SessionId
$own.SessionId = $app.SessionId
$script:tray = 'missing'
foreach ($auto in @($false,$true)) {
    $script:steps = @()
    $script:observations = 0
    $session = Start-DesktopSession $runtime 55000 -RestoreOnLaunchError:$auto
    Assert-Equal ($script:steps -join ',') 'activate'
    Assert-Equal $session.AppProcess.Id 112
    Assert-Equal $session.Port 55000
    Assert-Equal $script:observations 2
}
Write-Output 'PASS: exactly one activation and one verified owner after a transient double launch'

# The departing page owner may still have the lease. Retry binding only.
# Once a bar has started, dismissal must not trigger another one.
function Sync-DesktopOwner { }
function Start-BubbleFallback {
    $script:binds++
    if ($script:binds -gt $script:busyPolls) {
        return @{Control=@{Ready=$true;Dismissed=$true}}
    }
}
function Stop-BubbleFallback($bubble) { if ($bubble) { $script:stops++ } }
$survivor = [pscustomobject]@{Id=431;HasExited=$false}
$survivor | Add-Member ScriptMethod WaitForExit {
    $script:waits++
    return ($script:waits -ge 9)
}
foreach ($busyPolls in @(2,10)) {
    $script:binds=$script:stops=$script:waits=0
    $script:steps=@()
    Wait-DesktopExit $survivor $runtime -Fallback -UpdateRestart
    Assert-Equal $script:binds ([Math]::Min(6,$busyPolls+1))
    Assert-Equal $script:stops ([int]($busyPolls -lt 6))
    Assert-Equal $script:steps.Count 0
}
Write-Output 'PASS: bounded update lease handoff, no duplicate after dismissal, no Codex activation'
