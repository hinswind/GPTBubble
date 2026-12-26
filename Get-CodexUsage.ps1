[CmdletBinding()]
param([ValidateRange(1, 2147483647)][int]$TimeoutSeconds = 15)

# Use the same runtime, timeout, and process cleanup as the background feed.
& (Join-Path $PSScriptRoot 'Watch-CodexUsage.ps1') -Once -RequestTimeoutSeconds $TimeoutSeconds
