Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
. (Join-Path (Split-Path $PSScriptRoot) 'Watch-CodexLaunch.ps1')

# Synthetic process, no OS interaction or real sleeps.
$owner=[pscustomobject]@{HasExited=$false}
$owner | Add-Member ScriptMethod WaitForExit {
    param($ms)
    if (++$script:waits -gt 300) { throw 'Unbounded retry' }
    if ($script:mode -eq 'stop') { $null=$script:signal.Set() }
    return $false
}
function Write-PageStatus($message) {
    if ($message -match '，(\d+) 秒后重试') { $script:delays += $Matches[1] }
}
function Start-BubbleFallback($app,$runtime,[switch]$PageOwner) {
    $script:starts++
    @{Control=@{Dismissed=($script:mode -eq 'dismiss')}}
}
function Stop-BubbleFallback($bubble) { $script:stops++ }
function Get-LivePageSession($runtime,$app) {
    $script:checks++
    if ($script:mode -eq 'backoff' -and $script:checks -le 7) {
        return @{AppProcess=$app;Port=55556}
    }
    return @{AppProcess=$app;Port=55555}
}
function Start-QuotaSession($runtime,$session,$tray,$StopSignal) {
    $script:tries++
    if ($session.Port -ne 55555) { $script:wrong=$true; return }
    if ($script:mode -eq 'exit') { return }
    if ($script:mode -eq 'reload' -and $script:tries -eq 1) {return 'reload'}
    if ($script:tries -eq 1 -or $script:mode -eq 'dismiss') {throw 'Disconnected'}
}
foreach ($mode in 'backoff','exit','stop','dismiss','reload') {
    $waits=$tries=$checks=$starts=$stops=0
    $delays=@()
    $wrong=$false
    $signal=[Threading.ManualResetEvent]::new($false)
    try { Invoke-VerifiedPageLoop @{} @{AppProcess=$owner;Port=55555} @{} $signal }
    finally { $signal.Dispose() }
    if ($wrong -or $starts -ne $stops) {throw 'Incorrect owner or leaked fallback'}
    $actual="$tries/$checks/$starts/$($delays -join ',')"
    $expected=@{backoff='2/8/1/2,4,8,16,32,60,60,60';exit='1/0/0/';stop='1/0/0/2';dismiss='3/2/1/2,4,8';reload='2/1/0/'}
    if ($actual -ne $expected[$mode]) { throw "$mode unexpected $actual" }
    "PASS: $mode"
}
