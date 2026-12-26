# Exercise the real STA and PowerShell/Node handoff with private locks and a
# synthetic owner. No real process or desktop window can match this fixture.
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
$root=Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'Watch-CodexLaunch.ps1')
$key=[guid]::NewGuid().ToString('N')
$dir=Join-Path ([IO.Path]::GetTempPath()) "BubbleTest-$key"
$leaseName="Local\PageTest-$key"
$binding=(Get-Command Start-BubbleFallback).ScriptBlock.ToString().
    Replace('Local\GPTBubblePage',$leaseName).Replace('$PSScriptRoot','$script:dir')
. ([scriptblock]::Create("function Start-BubbleFallback {$binding}"))
$tokens=$errors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'Start-CodexPage.ps1'),[ref]$tokens,[ref]$errors)
if ($errors) { throw ($errors | Out-String) }
$fn=$ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Start-QuotaSession'},$true)
. ([scriptblock]::Create($fn.Extent.Text.Replace('$PSScriptRoot','$script:dir')))
$runtime=[pscustomobject]@{App='X:\simulation\ChatGPT.exe';Node=(Get-Command node.exe).Source}
$fake=[pscustomobject]@{Id=999999999;SessionId=900;Path=$runtime.App;StartTime=[DateTime]::Now;HasExited=$false}
$row=[pscustomobject]@{ProcessId=$fake.Id;SessionId=$fake.SessionId;CreationDate=$fake.StartTime;ExecutablePath=$fake.Path;CommandLine=('"'+$fake.Path+'" --codex-update-attempt=demo')}
$session=[pscustomobject]@{AppProcess=$fake;Port=0}
$script:messages=@()
$script:multiple=$false
function Get-DesktopRoots { $script:row; if ($script:multiple) { $script:row } }
function Write-PageStatus($message) {
    if ($message -like '已挂载到*' -and $bubble) { throw 'Page announced before Bubble was released' }
    $script:messages+=$message
}
$overlay=Get-Content -LiteralPath (Join-Path $root 'CodexUsageOverlay.ps1') -Encoding utf8 -Raw
$overlay=$overlay.Replace('Local\CodexUsageOverlay',"Local\OverlayTest-$key").
    Replace('Local\GPTBubblePage',$leaseName).
    Replace('[CodexWindowFinder]::FindLargestVisibleWindow($Fallback.App.Id)','[IntPtr]::Zero').
    Replace('[CodexWindowFinder]::FindLargestVisibleWindow()','[IntPtr]::Zero').
    Replace('    $state = "$count|$expiry|$color"','    return').
    Replace('$window.Show()', "throw 'attempt to show a real window'").
    Replace('    Receive-UsageEvents',@'
    Receive-UsageEvents
    if ($script:hasData) { $Fallback.Painted=$true; $Fallback.Floating=[bool]$Floating }
    if ($Fallback.ContainsKey('TestExit')) {
        $exitItem.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.MenuItem]::ClickEvent))
        return
    }
'@)
if ($overlay.Contains('[CodexWindowFinder]::FindLargestVisibleWindow(')) {throw 'Unmocked window finder'}
$feed='{"kind":"usage","data":{"rateLimits":{"primary":{"usedPercent":1,"windowDurationMins":300,"resetsAt":1800000000}}}}'
$queue=[Collections.Concurrent.ConcurrentQueue[string]]::new()
$hostFile=Join-Path $dir 'CodexUsageOverlay.ps1'
$dataFile=Join-Path $dir 'Watch-CodexUsage.ps1'
$bridgeFile=Join-Path $dir 'codex-page.mjs'
$null=[IO.Directory]::CreateDirectory($dir)
$b=$null
try {
    [IO.File]::WriteAllText($hostFile,$overlay)
    [IO.File]::WriteAllText($dataFile,("param("+'$CommandQueue'+")"+[Environment]::NewLine+"'$feed'"+[Environment]::NewLine+@'
$command=''
while ($command -ne 'stop') {
    $null=$CommandQueue.TryDequeue([ref]$command)
    Start-Sleep -Milliseconds 50
}
'@))
    [IO.File]::WriteAllText($bridgeFile,@'
import {createInterface} from 'node:readline';
if(process.argv[2]!=='0'||process.argv[3]!=='--bubble')process.exit(1);
setTimeout(()=>process.exit(2),15000);
console.log('waiting');
console.log('fallback');
// Emulate an older renderer queuing fallback again before Stop-BubbleFallback finishes.
setTimeout(()=>{ console.log('resume'); console.log('fallback'); },1900);
createInterface({input:process.stdin}).on('line',line=>{
  if(JSON.parse(line).kind==='resume'){
    console.log('ready');
    // A later, independent outage is allowed. Then simulate a lost resume message.
    console.log('waiting');
    console.log('fallback');
    setTimeout(()=>console.log('mounted'),1300);
    setTimeout(()=>console.log('exit'),2300);
    setTimeout(()=>process.exit(0),2600);
  }
});
'@)
    $script:multiple=$true
    if (Start-BubbleFallback $fake $runtime -commands $queue) { throw 'Multiple owners allowed' }
    $script:multiple=$false
    $row.CreationDate=$fake.StartTime.AddSeconds(-1)
    if (Start-BubbleFallback $fake $runtime -commands $queue) { throw 'Reused PID allowed' }
    $row.CreationDate=$fake.StartTime
    $b=Start-BubbleFallback $fake $runtime -commands $queue -latest $feed
    if (-not $b) {throw "Cannot start fallback: $messages"}
    if (Start-BubbleFallback $fake $runtime -commands $queue) {throw 'Second bar allowed'}
    $until=[DateTime]::UtcNow.AddSeconds(12)
    while (-not $b.Pending.IsCompleted -and -not $b.Control.ContainsKey('Painted') -and [DateTime]::UtcNow -lt $until) { Start-Sleep -Milliseconds 80 }
    if (-not $b.Control.ContainsKey('Painted')) {
        if ($b.Pending.IsCompleted) { $null=$b.Pipeline.EndInvoke($b.Pending) }
        throw "Shared feed did not arrive: $($b.Pipeline.Streams.Error | Out-String)"
    }
    if (-not $b.Control.Floating -or $b.Control.Ready) { throw 'Expected floating fallback, hidden bar must not report ready' }
    $b.Control.TestExit=$true
    if (-not $b.Pending.AsyncWaitHandle.WaitOne(4000) -or -not $b.Control.Dismissed) {throw 'Dismiss did not terminate WPF'}
    Stop-BubbleFallback $b
    $b=$null
    'PASS: single bound owner, shared data and explicit dismissal in hidden WPF'
    $script:messages=@()
    Start-QuotaSession $runtime $session
    if ($messages.Count -ne 5 -or $messages[0] -notlike '*Bubble*' -or $messages[1] -notlike '*额度数据已显示*' -or
        $messages[2] -notlike '等待*' -or $messages[3] -notlike '*Bubble*' -or $messages[4] -notlike '已挂载到*') {
        throw "Handoff did not complete: $messages"
    }
    'PASS: stale fallback ignored, new outage allowed, missing resume recovered and WPF released'
    $b=Start-BubbleFallback $fake $runtime
    if(-not $b) {throw 'No standalone fallback'}
    Start-Sleep -Milliseconds 1200
    $fake.HasExited=$true
    if (-not $b.Pending.AsyncWaitHandle.WaitOne(5000)) { throw 'Fallback did not follow process exit' }
    if ($b.Pipeline.HadErrors) {throw ($b.Pipeline.Streams.Error | Out-String)}
    'PASS: standalone fallback exits with its original owner'
} finally {
    if ($b) {Stop-BubbleFallback $b}
    foreach($path in @($hostFile,$dataFile,$bridgeFile)) {
        if(Test-Path -LiteralPath $path){Remove-Item -LiteralPath $path}
    }
    [IO.Directory]::Delete($dir)
}
