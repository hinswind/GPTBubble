# Run only a test-owned bridge on a pipe. All Store, process discovery and
# network boundaries are test doubles. No application activation is available.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$dir = Join-Path ([IO.Path]::GetTempPath()) "Reload $([guid]::NewGuid())"
. (Join-Path $root 'Watch-CodexLaunch.ps1')
$tokens = $errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'Start-CodexPage.ps1'),[ref]$tokens,[ref]$errors)
if ($errors) { throw ($errors | Out-String) }
foreach ($name in 'Start-QuotaSession','Get-LivePageSession','Request-PageReload') {
    $fn = $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name }, $true)
    . ([scriptblock]::Create($fn.Extent.Text.Replace('$PSScriptRoot','$script:dir')))
}
$owner = [Diagnostics.Process]::GetCurrentProcess()
$runtime = [pscustomobject]@{App=$owner.Path;Node=(Get-Command node.exe).Source}
$line = '"'+$owner.Path+'" --remote-debugging-address=127.0.0.1 --remote-debugging-port=56789'
$row = [pscustomobject]@{ProcessId=$owner.Id; SessionId=$owner.SessionId; CreationDate=$owner.StartTime; CommandLine=$line}
$listener = [pscustomobject]@{LocalAddress='127.0.0.1'; OwningProcess=$owner.Id}
$CheckOnly = $false
$multiple = $false
function Get-DesktopRoots { $row; if ($multiple) { $row } }
function Get-NetTCPConnection { $listener }
function Get-CimInstance {
    [pscustomobject]@{ProcessId=$bridge.Id; ExecutablePath=$runtime.Node; CommandLine=('node "' + $bridge.StartInfo.ArgumentList[0] + '" 56789 --bubble')}
}
function Write-PageStatus($message) { if ($message -match '额度数据已显示') { $script:ready++ } }
function Start-StoreClient { throw 'Unexpected activation' }
function Request-LaunchExit { throw 'Unexpected exit request' }
function Assert-Rejected {
    try { $null = Get-LivePageSession $runtime $owner } catch { return }
    throw 'Unsafe target accepted'
}
$multiple=$true
Assert-Rejected
$multiple=$false
$row.CommandLine=$line+' --other'
Assert-Rejected
$row.CommandLine=$line
$listener.OwningProcess=0
Assert-Rejected
$listener.OwningProcess=$owner.Id
$listener.LocalAddress='0.0.0.0'
Assert-Rejected
$listener.LocalAddress='127.0.0.1'
$session = Get-LivePageSession $runtime $owner
'PASS: ambiguous launch, additional arguments, wrong owner and exposed port rejected'
$feed=Join-Path $dir 'Watch-CodexUsage.ps1'
$node=Join-Path $dir 'codex-page.mjs'
$null=[IO.Directory]::CreateDirectory($dir)
try {
    [IO.File]::WriteAllText($feed,@'
param($CommandQueue)
'{"kind":"usage"}'
$cmd=''
while ($cmd -ne 'stop') { $null=$CommandQueue.TryDequeue([ref]$cmd); Start-Sleep -Milliseconds 30 }
'@)
    [IO.File]::WriteAllText($node,@'
process.stdin.once('data',()=>console.log('ready'));
process.stdin.once('end',()=>process.exit(0));
setTimeout(()=>process.exit(2),7000);
'@)
    $script:ready = 0
    $before = @(Get-Job | ForEach-Object Id)
    for ($i=1;$i -le 2;$i++) {
        $result = Start-QuotaSession $runtime $session {
            if ($script:ready -eq $i) {
                $script:previousBridge = $bridge.Id
                $null = Request-PageReload $runtime
            }
        }
        if ($result -ne 'reload' -or $owner.HasExited -or (Get-Process -Id $script:previousBridge -ErrorAction SilentlyContinue)) { throw 'Failed bridge handoff' }
        if (@(Get-Job | Where-Object Id -NotIn $before).Count) { throw 'Leaked usage job' }
        $session = Get-LivePageSession $runtime $owner
    }
    'PASS: two restarts on the same owner, no leftover bridges or usage jobs'
} finally {
    $owner.Dispose()
    foreach ($path in $feed,$node) { if ([IO.File]::Exists($path)) { Remove-Item -LiteralPath $path } }
    [IO.Directory]::Delete($dir)
}
