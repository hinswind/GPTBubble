[CmdletBinding()]
param([string]$Version = '2026.10.08')
$ErrorActionPreference = 'Stop'
if ($Version -notmatch '^[0-9A-Za-z.-]+$') { throw '版本号只能包含字母、数字、点和连字符。' }
$files = @(
    'Install.cmd','Setup-GPTBubble.ps1','发行说明.txt','GPTBubble.exe',
    'Open-Codex.vbs','Start-CodexPage.ps1','codex-page.mjs','quota-bar.mjs','session-usage.mjs',
    'Watch-CodexLaunch.ps1','CodexLaunchGuard.cs',
    'CodexUsageOverlay.ps1','Watch-CodexUsage.ps1','Get-CodexUsage.ps1',
    'Run-GPTBubble.ps1','Launch-GPTBubble.vbs','Install-Startup.ps1','Restart-GPTBubble.ps1',
    'start-overlay.cmd','README.md','使用手册.md'
)
foreach ($file in $files) {
    if (-not (Test-Path -LiteralPath (Join-Path $PSScriptRoot $file) -PathType Leaf)) { throw "缺少 $file" }
}
$outputDirectory = Join-Path $PSScriptRoot 'dist'
[IO.Directory]::CreateDirectory($outputDirectory) | Out-Null
$packageName = "GPTBubble-$Version-Windows"
$zipPath = Join-Path $outputDirectory "$packageName.zip"
# 不覆盖已有发行包，避免误替换已分发的版本。
$stream = [IO.File]::Open($zipPath, [IO.FileMode]::CreateNew)
try {
    $zip = [IO.Compression.ZipArchive]::new($stream, [IO.Compression.ZipArchiveMode]::Create)
    try {
        foreach ($file in $files) {
            [IO.Compression.ZipFileExtensions]::CreateEntryFromFile(
                $zip, (Join-Path $PSScriptRoot $file), "$packageName/$file", [IO.Compression.CompressionLevel]::Optimal) | Out-Null
        }
    }
    finally { $zip.Dispose() }
}
finally { $stream.Dispose() }
Get-FileHash -LiteralPath $zipPath -Algorithm SHA256 | Format-List
Get-Item -LiteralPath $zipPath | Select-Object FullName,Length
