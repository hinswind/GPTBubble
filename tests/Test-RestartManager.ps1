# Only run on a hidden, short-lived GUI worker compiled from the adjacent fixture.
param([switch]$SlowLogin, [switch]$UpdateRestart)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$compiler = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
$workerName = "QuotaTest$([Guid]::NewGuid().ToString('N').Substring(0,8))"
$exe = Join-Path ([IO.Path]::GetTempPath()) "$workerName.exe"
$source = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\CodexLaunchGuard.cs') -Raw -Encoding utf8
if ($UpdateRestart -and $SlowLogin) {throw 'Updates never use the extended login window'}
if ($UpdateRestart) {
    # Synthetic input stamps only. No input is sent to any desktop.
    $source = $source.Replace('GetLastInputInfo(ref stamp)', 'TestStamp(ref stamp)').
        Replace('GetLastInputInfo(ref state)', 'TestStamp(ref state)').
        Replace('private static extern bool GetLastInputInfo(ref InputStamp stamp);', @'
    private static extern bool GetLastInputInfo(ref InputStamp stamp);
    public static uint TestTick = unchecked((uint)Environment.TickCount - 30000u);
    private static bool TestStamp(ref InputStamp stamp) { stamp.Tick = TestTick; return true; }
'@)
}
if (Test-Path -LiteralPath $exe) { throw 'Test path already exists' }
try {
    & $compiler /nologo /target:winexe "/out:$exe" (Join-Path $PSScriptRoot 'RestartWorker.cs')
    if ($LASTEXITCODE) { throw 'Worker compilation failed' }
    foreach ($refuse in @($false,$true)) {
        $proc = [Diagnostics.Process]::new()
        $proc.StartInfo.FileName = $exe
        $proc.StartInfo.UseShellExecute = $false
        $proc.StartInfo.CreateNoWindow = $true
        if ($refuse) { $proc.StartInfo.ArgumentList.Add('veto') }
        if ($SlowLogin) { $proc.StartInfo.ArgumentList.Add('slow') }
        try {
            if (-not $proc.Start() -or -not $proc.WaitForInputIdle(3000)) { throw 'Cannot start worker' }
            Start-Sleep -Milliseconds 400
            $stamp = $proc.StartTime.ToUniversalTime().ToFileTimeUtc()
            $typeName = "WorkerGuard$($proc.Id)"
            # A private test variant pinned to our exact child. No real Store app can match.
            $testCode = $source.Replace('class CodexLaunchGuard', "class $typeName").
                Replace('return "scope-" + code;', 'return $"scope-{code},count={count},type={item.Type},reboot={reboot}";').
                Replace('!app.ProcessName.Equals("ChatGPT",', "app.Id != $($proc.Id) || created != $($stamp)L || !app.ProcessName.Equals(""$workerName"",").
                Replace('MainWindows(app.Id) != 1', 'MainWindows(app.Id) != 0')
            if ($SlowLogin) {
                # The hidden worker is never foreground. Supply synthetic idle
                # time so using the actual desktop cannot change this test.
                $testCode = $testCode.Replace('IdleMilliseconds() < age','120000L < age')
            }
            $type = Add-Type -TypeDefinition $testCode -PassThru | Where-Object Name -eq $typeName
            $check = $type::RequestNewCodexExit($proc,$exe,$stamp,0,$true)
            if ($check -ne 'verified-only') { throw "Unexpected scope: $check" }
            $strict = $type::RequestNewCodexExit($proc,$exe,$stamp,([Environment]::TickCount64 - 5000000000L),$false)
            if ($strict -ne 'recent-input' -or $proc.HasExited) { throw "Strict guard failed: $strict" }
            $activityType = $type.GetNestedType('LaunchActivity')
            if ($SlowLogin) {
                $activity = $activityType::new($proc,$proc.StartTime.ToUniversalTime().AddSeconds(-2),$proc.StartTime.ToUniversalTime().AddSeconds(-10))
                if (-not $activity.IsLogon) {throw 'Expected login activity'}
                Start-Sleep -Milliseconds 6200
                $normal = $type::RequestNewCodexExit($proc,$exe,$stamp,0,$false)
                if ($normal -ne 'launch-expired' -or $proc.HasExited) {throw "Normal takeover was not blocked: $normal"}
            } elseif ($UpdateRestart) {
                $watch = $proc.StartTime.ToUniversalTime().AddSeconds(-20)
                $activity = $activityType::new($proc,$watch,[datetime]::MinValue,$true)
                try {
                    $type::TestTick++
                    $inputVeto = $type::RequestNewCodexExit($proc,$exe,$stamp,0,$false,$activity)
                    if ($inputVeto -ne 'input-in-window' -or $proc.HasExited) {throw "Late input: $inputVeto"}
                } finally { $activity.Dispose() }
                $activity = $activityType::new($proc,$watch,[datetime]::MinValue,$true)
            } else { $activity = $activityType::new($proc) }
            try { $result = $type::RequestNewCodexExit($proc,$exe,$stamp,0,$false,$activity) }
            finally { $activity.Dispose() }
            if ($refuse) {
                if ($result -notlike 'declined-*' -or $proc.HasExited) { throw "Expected veto: $result" }
                if (-not $proc.WaitForExit(8500) -or $proc.ExitCode -ne 43) { throw 'Missing veto' }
            } elseif ($result -ne 'accepted' -or -not $proc.WaitForExit(1500) -or $proc.ExitCode -ne 42) {
                $null = $proc.WaitForExit(6000)
                throw "Expected normal exit: $result ($($proc.ExitCode))"
            }
            Write-Output "PASS: hidden worker slow=$SlowLogin update=$UpdateRestart veto=$refuse, Windows returned $result"
        } finally {
            $null = $proc.WaitForExit(8500)
            $proc.Dispose()
        }
    }
} finally {
    if (Test-Path -LiteralPath $exe) { Remove-Item -LiteralPath $exe }
}
