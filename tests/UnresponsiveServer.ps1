param([Parameter(ValueFromRemainingArguments)]$IgnoredArguments)
$marker = $env:GPTBUBBLE_TEST_MARKER
if (-not $marker) { throw 'Run via Test-ResetReminder.ps1' }
$firstConnection = -not (Test-Path -LiteralPath $marker)
[IO.File]::WriteAllText($marker, 'started')
$reads = 0
while ($null -ne ($line = [Console]::ReadLine())) {
    $request = $line | ConvertFrom-Json
    if (-not $firstConnection -and $request.method -eq 'account/rateLimits/read') {
        $reads++
        if ($reads -eq 1) {
            # Fill more than a pipe buffer, then notify before the reply.
            [Console]::Error.Write('x' * 262144)
            for ($i = 0; $i -lt 20; $i++) {
                [Console]::WriteLine('{"method":"account/rateLimits/updated"}')
            }
        } elseif ($reads -eq 2) {
            [IO.File]::WriteAllText($marker, 'second-read')
            Start-Sleep -Milliseconds 500
        }
        [Console]::WriteLine((@{ id = $request.id; result = @{ recovered = $true; reads = $reads } } | ConvertTo-Json -Compress))
    }
}
