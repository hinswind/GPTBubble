# Windows only. pwsh -NoProfile -STA -File tests/Test-UpdateRestart.ps1
# Requires the same Playwright/Chrome as page.test.mjs. Never load the installed
# watcher, activate a Store app, open a debugging port or show a desktop window.
param([switch]$MissingOnStart,[switch]$ShortLoss,[switch]$FlapDuringResume)
if ($ShortLoss -and ($MissingOnStart -or $FlapDuringResume)) {throw 'Short loss never enters the fallback handoff'}
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
$root=Split-Path -Parent $PSScriptRoot
$node=(Get-Command node.exe -CommandType Application | Select-Object -First 1).Source
$playwright=& $node -p 'require.resolve("playwright")'
if ($LASTEXITCODE -or -not $playwright) {throw 'Set NODE_PATH to the existing Playwright modules directory'}
$key=[guid]::NewGuid().ToString('N')
$dir=Join-Path ([IO.Path]::GetTempPath()) "QuotaSimulation-$key"
$workerName="QuotaSim$($key.Substring(0,8))"
$exe=Join-Path $dir "$workerName.exe"
$pageLease="Local\SimPage-$key"
$barLease="Local\SimBar-$key"
$stopName="Local\SimStop-$key"
$timer=[Diagnostics.Stopwatch]::StartNew()
$script:clients=@()
$script:stages=@()
$script:activations=$script:ready=$script:bubbles=0
$expectedReady=if ($MissingOnStart) {1} else {2}
$script:client=$null
function Report-Step($message) {
    [Console]::WriteLine(('{0,6:N1}s  {1}' -f $timer.Elapsed.TotalSeconds,$message))
}
function Read-Project($path) { [IO.File]::ReadAllText((Join-Path $root $path)) }
function Write-Fixture($name,$value) { [IO.File]::WriteAllText((Join-Path $dir $name),$value) }
function Test-Marker($name) { [IO.File]::Exists((Join-Path $dir $name)) }

# Import only the three startup functions, leaving the real Store activation
# entry point out of scope. Give the watcher and both display modes private locks.
. (Join-Path $root 'Watch-CodexLaunch.ps1')
$tokens=$errors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'Start-CodexPage.ps1'),[ref]$tokens,[ref]$errors)
if ($errors) {throw ($errors | Out-String)}
foreach ($name in 'Start-DesktopSession','Start-QuotaSession','Invoke-PageSession') {
    $fn=$ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name},$true)
    . ([scriptblock]::Create($fn.Extent.Text.Replace('$PSScriptRoot','$script:dir')))
}
foreach ($name in 'Watch-CodexLaunch','Invoke-LaunchTakeover','Start-BubbleFallback') {
    $body=(Get-Command $name).ScriptBlock.ToString().Replace('Local\GPTBubblePage',$pageLease).
        Replace('Local\GPTBubbleStopWatch',$stopName).Replace('$PSScriptRoot','$script:dir').
        Replace("GetProcessesByName('ChatGPT')","GetProcessesByName('$workerName')").
        Replace('[CodexLaunchGuard]::LogonUtc()','[DateTime]::MinValue')
    $body=$body -replace '(?m)^\s*Add-Type -Path .+$',''
    if ($body -match 'GPTBubblePage|GPTBubbleStopWatch|ChatGPT|Add-Type') {throw 'Unexpected production target'}
    . ([scriptblock]::Create("function $name {$body}"))
}
function Get-FirstWatchLogon { [datetime]::MinValue }
function Find-DesktopRuntime([switch]$StoreOnly) { [pscustomobject]@{App=$exe;Version='fixture';Node=$node} }
function New-PagePort { 55123 }
function Start-Process { throw 'No shell activation allowed' }
function Get-DesktopRoots($sessionId) {
    if ($script:client.HasExited) {return}
    Get-CimInstance Win32_Process -Filter "ProcessId=$($script:client.Id) AND Name='$workerName.exe' AND SessionId=$sessionId" -Property ProcessId,SessionId,CreationDate,ExecutablePath,CommandLine
}
function Get-DesktopTrayState { if ($script:client.HasExited) {'missing'} else {'registered'} }
function Get-NetTCPConnection {
    # The enhanced worker has no server. CDP runs on the headless browser pipe.
    [pscustomobject]@{LocalAddress='127.0.0.1';OwningProcess=$script:client.Id}
}
function Start-FixtureClient([string]$arguments) {
    if ($script:client -and -not $script:client.HasExited) {throw 'Concurrent client launch'}
    $p=[Diagnostics.Process]::new()
    $p.StartInfo.FileName=$exe
    $p.StartInfo.Arguments=$arguments
    $p.StartInfo.UseShellExecute=$false
    $p.StartInfo.CreateNoWindow=$true
    if (-not $p.Start()) {throw 'Cannot start fixture'}
    $script:clients+=$p
    $script:client=$p
    Report-Step "Fixture PID=$($p.Id), live clients=1"
}
function Complete-FixtureClient {
    $p=$script:client
    if ($p.HasExited) {throw "Unexpected worker exit $($p.ExitCode)"}
    $signal=[Threading.EventWaitHandle]::OpenExisting("Local\GPTBubbleFixture-$($p.Id)")
    try { $null=$signal.Set() } finally { $signal.Dispose() }
    if (-not $p.WaitForExit(3000) -or $p.ExitCode -ne 0) {throw 'Fixture did not finish'}
}
function Wait-LaunchWindow($app,$activity,$stop) {
    if ($app.Id -ne [CodexLaunchGuard]::FixturePid -or $activity.IsLogon) {throw 'Unexpected update owner'}
    return $app.WaitForInputIdle(2000)
}
function Start-StoreClient([int]$port) {
    if ($port -ne 55123 -or ++$script:activations -ne 1 -or $script:client.ExitCode -ne 42) {throw 'Unsafe relaunch'}
    Report-Step 'PASS: Windows accepted the normal exit and the previous update worker exited'
    Start-FixtureClient "--remote-debugging-address=127.0.0.1 --remote-debugging-port=$port"
    return $script:client.Id
}
function Write-GPTBubbleLog($level,$message) {
    if ($level -ne 'INFO' -or $message -match 'synthetic-123') {throw "Watcher error: $message"}
    if ($message -match '冷启动处理结果 (\S+)（PID=') {
        $decision=$Matches[1]
        $script:stages+=$decision
        if ($decision -eq 'arguments' -and $script:stages.Count -eq 1) {
            Complete-FixtureClient
            Report-Step 'Old version exited. Simulating Store update activation'
            Start-FixtureClient '--codex-update-attempt=synthetic-123'
            [CodexLaunchGuard]::FixturePid=$script:client.Id
        } else {
            $null=$stop.Set()
            if ($decision -ne 'finished') {throw "Unexpected decision $decision"}
        }
    }
}
function Write-PageStatus($message) {
    Report-Step $message
    if ($message -like '*额度数据已显示*') {$script:ready++}
    if ($message -like '已请求顶部居中 Bubble*') {$script:bubbles++}
}
function Sync-DesktopOwner($app) {
    if (Test-Marker 'failed.txt') {throw [IO.File]::ReadAllText((Join-Path $dir 'failed.txt'))}
    if ($timer.Elapsed.TotalSeconds -gt 65) {throw 'Fixture timeout'}
    if ((Test-Marker 'resumed.ok') -and $script:ready -eq $expectedReady) {Complete-FixtureClient}
}

function New-SimulatedPage {
    # Use the unmodified main loop, isolated world, handoff timer and quota bar.
    # Replace only target discovery/transport with the fixture's private CDP pipe.
    $bridge=Read-Project 'codex-page.mjs'
    $bridge=$bridge.Substring(0,$bridge.IndexOf('function listPages(')) +
        "import { listPages, connect, finishFixture } from './update-renderer.mjs';" + [Environment]::NewLine +
        $bridge.Substring($bridge.IndexOf('export function bindQuota('))
    $bridge=$bridge.Replace('await Promise.all([...sessions.values()].map(s => s.close()));',
        'await Promise.all([...sessions.values()].map(s => s.close())); await finishFixture();')
    if ($bridge -match 'http\.get|new WebSocket' -or -not $bridge.Contains('await finishFixture()')) {throw 'Unexpected transport'}
    Write-Fixture 'codex-page.mjs' $bridge
    Write-Fixture 'quota-bar.mjs' (Read-Project 'quota-bar.mjs')
    Write-Fixture 'session-usage.mjs' (Read-Project 'session-usage.mjs')
    Write-Fixture 'update-renderer.mjs' (Read-Project 'tests\update-renderer.mjs')
    if ($MissingOnStart) {Write-Fixture 'no-menu.flag' '1'}
    if ($ShortLoss) {Write-Fixture 'short.flag' '1'}
    if ($FlapDuringResume) {Write-Fixture 'flap.flag' '1'}
    Write-Fixture 'Watch-CodexUsage.ps1' @'
param($CommandQueue)
'{"kind":"usage","data":{"rateLimits":{"primary":{"usedPercent":7,"windowDurationMins":300,"resetsAt":2000000000},"secondary":{"usedPercent":37,"windowDurationMins":10080,"resetsAt":2000001000},"credits":{"balance":"62100.98"}},"rateLimitResetCredits":{"availableCount":2,"credits":[]}}}'
$cmd=''
while ($cmd -ne 'stop') {
    $null=$CommandQueue.TryDequeue([ref]$cmd)
    Start-Sleep -Milliseconds 80
}
'@
    # No real overlay, no AppData writes. Measure and paint the actual XAML
    # into memory only, then verify the fill and track on the hidden STA.
    $overlay=(Read-Project 'CodexUsageOverlay.ps1').Replace('Local\CodexUsageOverlay',$barLease).
        Replace('Local\GPTBubblePage',$pageLease).
        Replace('[CodexWindowFinder]::FindLargestVisibleWindow()','[IntPtr]::Zero').
        Replace('$window.Show()', "throw 'Visible WPF not allowed'").
        Replace("[Environment]::GetFolderPath('LocalApplicationData')",'$PSScriptRoot').
        Replace('    $state = "$count|$expiry|$color"','    return').
        Replace('    $usageTimer.Stop()',@'
    $usageTimer.Stop()
    if (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'flap.flag')) {
        # Keep the close acknowledgment pending across multiple 200ms page polls.
        Start-Sleep -Milliseconds 1000
    }
    [IO.File]::WriteAllText((Join-Path $PSScriptRoot 'wpf.closed'),'ok')
'@).Replace('$codexWindow = [CodexWindowFinder]::FindLargestVisibleWindow($Fallback.App.Id)',@'
    $codexWindow = [IntPtr]::Zero
    if ($Fallback.Preparing) {throw 'Display attempted before handoff'}
    if ($script:hasData -and -not $Fallback.ContainsKey('Checked')) {
        $Fallback.Checked=$true
        try {
            if (-not $Floating -or -not $script:sharedFeed -or $window.IsVisible -or $periodText.Text -ne '每周' -or
                $percentText.Text -ne '63%' -or $resetCreditCountText.Text -ne '2') {throw 'Wrong shared quota or mode'}
            $size=[Windows.Size]::new(224,26)
            $bar.Measure($size)
            $bar.Arrange([Windows.Rect]::new(0,0,224,26))
            $bar.UpdateLayout()
            $bitmap=[Windows.Media.Imaging.RenderTargetBitmap]::new(224,26,96,96,[Windows.Media.PixelFormats]::Pbgra32)
            $bitmap.Render($bar)
            $pixel=[byte[]]::new(4)
            $bitmap.CopyPixels([Windows.Int32Rect]::new(85,8,1,1),$pixel,4,0)
            if ($pixel[3] -lt 250 -or $pixel[1] -lt $pixel[2]+18) {throw 'Missing green fill'}
            $bitmap.CopyPixels([Windows.Int32Rect]::new(152,8,1,1),$pixel,4,0)
            if ($pixel[3] -lt 250 -or [Math]::Abs($pixel[2]-227) -gt 5) {throw 'Missing track'}
            [IO.File]::WriteAllText((Join-Path $PSScriptRoot 'wpf.ready'),[DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds().ToString())
        } catch { [IO.File]::WriteAllText((Join-Path $PSScriptRoot 'failed.txt'),$_.Exception.Message) }
    }
'@)
    if ($overlay -match '::FindLargestVisibleWindow\(|LocalApplicationData|\$window.Show\(') {throw 'Unmocked desktop access'}
    Write-Fixture 'CodexUsageOverlay.ps1' $overlay
}
function New-FixtureGuard {
    # Restrict Restart Manager to the one short-lived test worker. This class
    # can never target a real client. Only the input stamps and visibility are synthetic.
    $code=(Read-Project 'CodexLaunchGuard.cs').Replace('!app.ProcessName.Equals("ChatGPT",',
        "app.Id != FixturePid || !app.ProcessName.Equals(""$workerName"",").
        Replace('MainWindows(app.Id) != 1','MainWindows(app.Id) != 0').
        Replace('GetLastInputInfo(ref stamp)','FixtureStamp(ref stamp)').
        Replace('GetLastInputInfo(ref state)','FixtureStamp(ref state)').
        Replace('private static extern bool GetLastInputInfo(ref InputStamp stamp);',@'
    private static extern bool GetLastInputInfo(ref InputStamp stamp);
    public static int FixturePid;
    private static readonly uint Tick = unchecked((uint)Environment.TickCount - 30000u);
    private static bool FixtureStamp(ref InputStamp stamp) { stamp.Tick = Tick; return true; }
'@)
    if ($code.Contains('"ChatGPT"') -or -not $code.Contains('app.Id != FixturePid')) {throw 'Fixture guard not pinned'}
    if ('CodexLaunchGuard' -as [type]) {throw 'Run this test in a fresh pwsh process'}
    Add-Type -TypeDefinition $code
}
if (Test-Path -LiteralPath $dir) {throw 'Fixture directory exists'}
$null=[IO.Directory]::CreateDirectory($dir)
try {
    New-FixtureGuard
    New-SimulatedPage
    $compiler=Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    & $compiler /nologo /target:winexe "/out:$exe" (Join-Path $PSScriptRoot 'RestartWorker.cs')
    if ($LASTEXITCODE) {throw 'Worker build failed'}
    Start-FixtureClient 'fixture'
    Watch-CodexLaunch
    if (Test-Marker 'failed.txt') {throw [IO.File]::ReadAllText((Join-Path $dir 'failed.txt'))}
    if (($script:stages -join ',') -ne 'arguments,finished' -or $script:activations -ne 1 -or
        $script:clients.Count -ne 3 -or $script:ready -ne $expectedReady -or $script:bubbles -ne [int](-not $ShortLoss)) {throw 'Wrong sequence or count'}
    if ((Test-Marker 'dom.ready') -eq $MissingOnStart.IsPresent) {throw 'Unexpected initial DOM state'}
    if ($FlapDuringResume -and -not (Test-Marker 'flap.ok')) {throw 'Did not exercise the close race'}
    foreach ($name in 'wpf.closed','resumed.ok','clean.ok') {
        if (-not (Test-Marker $name)) {throw "Missing proof $name"}
    }
    foreach ($name in 'wpf.ready','standby.ok') {
        if ((Test-Marker $name) -eq $ShortLoss.IsPresent) {throw "Unexpected handoff state for $name"}
    }
    foreach ($name in $pageLease,$barLease) {
        $lease=$null
        if ([Threading.Mutex]::TryOpenExisting($name,[ref]$lease)) {$lease.Dispose();throw 'Leaked private lease'}
    }
    if ($ShortLoss) {
        Report-Step 'PASS: short loss, cancelled hidden WPF before display, centered DOM recovery and cleanup'
        return
    }
    $elapsed=[long][IO.File]::ReadAllText((Join-Path $dir 'wpf.ready')) - [long][IO.File]::ReadAllText((Join-Path $dir 'lost.ms'))
    Report-Step "PASS: missing on start=$MissingOnStart, toolbar flap=$FlapDuringResume, one activation, WPF rendered after ${elapsed}ms, hidden standby, release, centered DOM recovery and cleanup"
} finally {
    if (Test-Marker 'failed.txt') {Report-Step ([IO.File]::ReadAllText((Join-Path $dir 'failed.txt')))}
    if ($script:client -and -not $script:client.HasExited -and $script:client.Id -ne [CodexLaunchGuard]::FixturePid) {
        try { Complete-FixtureClient } catch { }
    }
    foreach ($p in $script:clients) {
        $null=$p.WaitForExit(9000)
        $p.Dispose()
    }
    foreach ($file in "$workerName.exe",'codex-page.mjs','update-renderer.mjs','quota-bar.mjs','session-usage.mjs','CodexUsageOverlay.ps1',
        'Watch-CodexUsage.ps1','no-menu.flag','short.flag','flap.flag','flap.ok','dom.ready','lost.ms','wpf.ready','standby.ok','wpf.closed','resumed.ok','clean.ok','failed.txt') {
        $path=Join-Path $dir $file
        if (Test-Path -LiteralPath $path) {Remove-Item -LiteralPath $path}
    }
    [IO.Directory]::Delete($dir)
}
