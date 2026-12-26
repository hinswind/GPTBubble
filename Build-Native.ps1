[CmdletBinding()]
param([switch]$NoRestart)
$ErrorActionPreference = 'Stop'
$manifest = Join-Path $PSScriptRoot 'native\Cargo.toml'
$target = Join-Path $PSScriptRoot 'native\target'
& cargo.exe build --manifest-path $manifest --release --locked --offline --target-dir $target
if ($LASTEXITCODE) { throw '原生程序编译失败，保留原文件。' }
$compiled = Join-Path $target 'release\GPTBubble.exe'
$output = Join-Path $PSScriptRoot 'GPTBubble.exe'
$changed = -not (Test-Path -LiteralPath $output) -or
    (Get-FileHash -LiteralPath $compiled).Hash -ne (Get-FileHash -LiteralPath $output).Hash
$running = @(Get-Process -Name GPTBubble -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $output })
if ($running.Count) {
    $pageChanged = (Get-Item -LiteralPath (Join-Path $PSScriptRoot 'quota-bar.mjs')).LastWriteTimeUtc -gt $running[0].StartTime.ToUniversalTime()
    if ($NoRestart -and $changed) {
        Get-Item -LiteralPath $compiled | Select-Object FullName,Length
        return
    }
    if (!$NoRestart -and ($changed -or $pageChanged)) {
        & (Join-Path $PSScriptRoot 'Restart-GPTBubble.ps1') -ApplyBuild:$changed
    }
} elseif ($changed) {
    # A build on a machine without a running watcher never starts a task.
    $temp = Join-Path $PSScriptRoot ("GPTBubble-{0}.tmp" -f [Guid]::NewGuid().ToString('N'))
    try {
        [IO.File]::Copy($compiled, $temp)
        [IO.File]::Move($temp, $output, $true)
    } finally {
        if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) }
    }
}
Get-Item -LiteralPath $output | Select-Object FullName,Length
