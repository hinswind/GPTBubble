# 只读检查启动器以及真实的 app-server → 监视任务 → Node 数据线路。不重启客户端。
param([switch]$SimulateBridgeFailure)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = Split-Path -Parent $PSScriptRoot
$launcher = Join-Path $root 'Start-CodexPage.ps1'
$check = & $launcher -CheckOnly
Write-Output "PASS: store version $($check.Version), already open=$($check.AlreadyOpen)"
$tokens = $null; $parseErrors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($launcher,[ref]$tokens,[ref]$parseErrors)
if ($parseErrors) { throw ($parseErrors | Out-String) }
$fn = $ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Start-QuotaSession'}, $true)
# 数据探针只接收本地 stdin，不打开端口，不记录数据。
$source = $fn.Extent.Text.Replace('$PSScriptRoot', '$root').Replace("'codex-page.mjs'", "'tests\page-data-probe.mjs'")
. ([scriptblock]::Create($source))
function Write-PageStatus([string]$message) { }
$runtime = [pscustomobject]@{ Node = (Get-Command node.exe).Source }
$testSession = [pscustomobject]@{ Port=0; AppProcess=[Diagnostics.Process]::GetCurrentProcess() }
if ($SimulateBridgeFailure) { $testSession.Port = -1 }
$before = @(Get-Job | ForEach-Object Id)
$children = @{}
try {
    Start-QuotaSession $runtime $testSession {
        if ($children.Count) { return }
        foreach ($child in (Get-CimInstance Win32_Process -Filter "ParentProcessId=$PID AND (Name='node.exe' OR Name='codex.exe')")) {
            if ($child.CommandLine -match 'app-server\s+--listen\s+stdio://') {
                $children[$child.ProcessId] = Get-Process -Id $child.ProcessId
            }
        }
    }
    if ($SimulateBridgeFailure) { throw 'Failure did not reach the session owner' }
    Write-Output 'PASS: real rate-limit data reached Node, filtered and refreshed through the command queue'
} catch {
    if (-not $SimulateBridgeFailure -or $_.Exception.Message -ne '页面连接已断开。') { throw }
    Write-Output 'PASS: simulated renderer failure reached the session owner'
} finally {
    $testSession.AppProcess.Dispose()
}
if ($children.Count -ne 1) { throw 'Expected one test quota service' }
foreach ($child in $children.Values) {
    try { if (-not $child.HasExited) { throw 'Quota service survived the bridge' } }
    finally { $child.Dispose() }
}
if (@(Get-Job | Where-Object Id -NotIn $before).Count) { throw 'Leftover quota job' }
Write-Output 'PASS: quota job and its service exited'
