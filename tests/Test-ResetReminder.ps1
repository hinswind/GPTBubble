$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$tokens = $null; $parseErrors = $null
$overlay = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'CodexUsageOverlay.ps1'), [ref]$tokens, [ref]$parseErrors)
if ($parseErrors) { throw ($parseErrors | Out-String) }
Add-Type -AssemblyName PresentationFramework
foreach ($name in @('Update-ResetCreditBadge', 'Get-UiBrush')) {
    $function = $overlay.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name }, $true)
    . ([scriptblock]::Create($function.Extent.Text))
}
function Write-ResetBadgeState { param($count, $expiry, $color) }
$resetCreditBadge = [Windows.Controls.Border]::new()
$resetCreditCountText = [Windows.Controls.TextBlock]::new()
$resetCreditToolTipText = [Windows.Controls.TextBlock]::new()
$epoch = 1800000000L
$data = [pscustomobject]@{ rateLimitResetCredits = [pscustomobject]@{
    availableCount = 2
    credits = @(
        [pscustomobject]@{status='available'; expiresAt=$epoch + 4*86400},
        [pscustomobject]@{status='available'; expiresAt=$epoch + 20*86400}
    )
} }
# 同一份缓存数据，仅推进时间：绿色 → 橙色 → 红色 → 下一笔绿色。
foreach ($case in @(@(0,'#FF6FC68A'), @(86400,'#FFF0A84F'), @(259200,'#FFE47D76'), @(345600,'#FF6FC68A'))) {
    Update-ResetCreditBadge $data ($epoch + $case[0])
    if ($resetCreditBadge.Background.ToString() -ne $case[1]) { throw "Unexpected color at $($case[0])" }
}
$data.rateLimitResetCredits.availableCount = 0
Update-ResetCreditBadge $data $epoch
if ($resetCreditBadge.Visibility -ne 'Collapsed') { throw 'Zero count must hide badge' }
Write-Output 'PASS: cached expiry crosses green/orange/red and switches to next credit'

$watcherPath = Join-Path $root 'Watch-CodexUsage.ps1'
$watcher = [Management.Automation.Language.Parser]::ParseFile($watcherPath, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors) { throw ($parseErrors | Out-String) }
$resolver = $watcher.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Resolve-CodexRuntime'}, $true)
$fakeServer = (Join-Path $PSScriptRoot 'UnresponsiveServer.ps1').Replace("'", "''")
$pwsh = (Join-Path $PSHOME 'pwsh.exe').Replace("'", "''")
$replacement = "function Resolve-CodexRuntime { [pscustomobject]@{Executable='$pwsh'; Script='$fakeServer'; PackageRoot=`$null} }"
$source = $watcher.Extent.Text.Replace($resolver.Extent.Text, $replacement)
$marker = Join-Path $env:TEMP "gptbubble-$([guid]::NewGuid()).marker"
$previousMarker = $env:GPTBUBBLE_TEST_MARKER
$env:GPTBUBBLE_TEST_MARKER = $marker
$queue = [Collections.Concurrent.ConcurrentQueue[string]]::new()
$job = $null
$timedOut = $false; $refreshed = $false; $reads = 0
try {
    $job = Start-ThreadJob -ScriptBlock { param($source, $queue) & ([scriptblock]::Create($source)) -CommandQueue $queue -RequestTimeoutSeconds 2 } -ArgumentList $source,$queue
    $deadline = [DateTime]::UtcNow.AddSeconds(17)
    while ([DateTime]::UtcNow -lt $deadline -and $reads -lt 3) {
        if ($job.Output.Count) {
            foreach ($line in @(Receive-Job $job)) {
                $event = $line | ConvertFrom-Json
                if ($event.kind -eq 'error' -and $event.message -match '超过 2 秒') { $timedOut = $true }
                if ($event.kind -eq 'usage' -and $event.data.recovered) { $reads = $event.data.reads }
            }
        }
        if ($reads -eq 1 -and -not $refreshed -and [IO.File]::ReadAllText($marker) -eq 'second-read') {
            foreach ($i in 1..20) { $queue.Enqueue('refresh') }
            $refreshed = $true
        }
        Start-Sleep -Milliseconds 50
    }
    if (-not $timedOut -or -not $refreshed -or $reads -ne 3) { throw "Recovery failed: timeout=$timedOut refresh=$refreshed reads=$reads" }
    Start-Sleep -Milliseconds 1300
    if ($job.Output.Count -or $job.State -ne 'Running') { throw 'Redundant reads or unexpected exit after refresh burst' }
    $queue.Enqueue('stop')
    if (-not (Wait-Job $job -Timeout 4) -or $job.State -ne 'Completed') { throw 'Watcher did not shut down' }
    Write-Output 'PASS: timeout recovery, large stderr, in-flight updates, coalesced refresh and clean stop'

    $once = & ([scriptblock]::Create($source)) -Once -RequestTimeoutSeconds 4 | ConvertFrom-Json
    if ($once.reads -ne 1 -or -not $once.recovered) { throw 'One-shot response changed' }
    Write-Output 'PASS: one-shot output contains only the result'
}
finally {
    if ($job) {
        $queue.Enqueue('stop')
        Wait-Job $job -Timeout 5 | Out-Null
        Remove-Job $job -Force
    }
    $env:GPTBUBBLE_TEST_MARKER = $previousMarker
    if (Test-Path -LiteralPath $marker) { Remove-Item -LiteralPath $marker }
}

# A missing executable must still allow an immediate stop during reconnect.
$missing = (Join-Path $PSScriptRoot "$([guid]::NewGuid()).exe").Replace("'", "''")
$failedSource = $source.Replace("Executable='$pwsh'", "Executable='$missing'")
$queue = [Collections.Concurrent.ConcurrentQueue[string]]::new()
$job = Start-ThreadJob -ScriptBlock {
    param($source, $queue)
    & ([scriptblock]::Create($source)) -CommandQueue $queue
} -ArgumentList $failedSource,$queue
try {
    $deadline = [DateTime]::UtcNow.AddSeconds(5)
    while (-not $job.Output.Count -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 50 }
    if (-not $job.Output.Count -or (Receive-Job $job | ConvertFrom-Json).kind -ne 'error') { throw 'No startup error' }
    $queue.Enqueue('stop')
    if (-not (Wait-Job $job -Timeout 2) -or $job.State -ne 'Completed') { throw 'Startup failure blocked shutdown' }
    Write-Output 'PASS: shutdown during failed startup'
} finally { Remove-Job $job -Force }
