[CmdletBinding()]
param(
    [int]$FallbackSeconds = 60,
    [ValidateRange(1, 2147483647)][int]$RequestTimeoutSeconds = 20,
    [switch]$Once,
    [System.Collections.Concurrent.ConcurrentQueue[string]]$CommandQueue
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if (-not $CommandQueue) {
    $CommandQueue = [System.Collections.Concurrent.ConcurrentQueue[string]]::new()
}
$FallbackSeconds = [Math]::Max(10, $FallbackSeconds)

function Resolve-CodexRuntime {
    $codexCommand = Get-Command codex.cmd -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $codexCommand) {
        $codexCommand = Get-Command codex -ErrorAction SilentlyContinue | Select-Object -First 1
    }
    if (-not $codexCommand) {
        throw '未找到 Codex CLI。请先安装并登录 Codex CLI。'
    }

    $npmDirectory = Split-Path -Parent $codexCommand.Source
    $package = Join-Path $npmDirectory 'node_modules\@openai\codex'
    $codexScript = Join-Path $package 'bin\codex.js'
    if (-not (Test-Path -LiteralPath $codexScript -PathType Leaf)) {
        throw "未找到 Codex CLI 入口：$codexScript"
    }

    # The Windows npm wrapper only launches this sibling executable and waits.
    # Keep its environment, and use the wrapper for other layouts or managers.
    $arch = [Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString().ToLowerInvariant()
    $triple = @{x64='x86_64';arm64='aarch64'}[$arch]
    if ($triple -and $npmDirectory -notmatch '[\\/](?:\.bun|pnpm)[\\/]' -and
        -not (Get-Item -LiteralPath $package).LinkType) {
        $native = Join-Path $package "node_modules\@openai\codex-win32-$arch\vendor\$triple-pc-windows-msvc\bin\codex.exe"
        if ([IO.File]::Exists($native)) {
            return [pscustomobject]@{ Executable=$native; Script=$null; PackageRoot=$package }
        }
    }
    $nodeCommand = Get-Command node.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $nodeCommand) { throw '未找到 node.exe。请先安装 Node.js。' }
    [pscustomobject]@{ Executable=$nodeCommand.Source; Script=$codexScript; PackageRoot=$null }
}

function Write-WatcherEvent([string]$kind, [object]$data, [string]$message = '') {
    @{
        kind    = $kind
        data    = $data
        message = $message
    } | ConvertTo-Json -Depth 24 -Compress
}

$lastErrorMessage = ''
$lastErrorAt = [DateTime]::MinValue
$stopRequested = $false

while (-not $stopRequested) {
    $serverProcess = $null
    $started = $false
    try {
        $runtime = Resolve-CodexRuntime
        $processInfo = [System.Diagnostics.ProcessStartInfo]::new()
        $processInfo.FileName = $runtime.Executable
        if ($runtime.Script) { $processInfo.ArgumentList.Add($runtime.Script) }
        if ($runtime.PackageRoot) {
            $processInfo.Environment['CODEX_MANAGED_PACKAGE_ROOT'] = $runtime.PackageRoot
            $processInfo.Environment['CODEX_MANAGED_BY_NPM'] = '1'
            $null = $processInfo.Environment.Remove('CODEX_MANAGED_BY_PNPM')
            $null = $processInfo.Environment.Remove('CODEX_MANAGED_BY_BUN')
        }
        $processInfo.ArgumentList.Add('app-server')
        $processInfo.ArgumentList.Add('--listen')
        $processInfo.ArgumentList.Add('stdio://')
        $processInfo.UseShellExecute = $false
        $processInfo.CreateNoWindow = $true
        $processInfo.RedirectStandardInput = $true
        $processInfo.RedirectStandardOutput = $true
        $processInfo.RedirectStandardError = $true
        $processInfo.StandardInputEncoding = [System.Text.UTF8Encoding]::new($false)
        $processInfo.StandardOutputEncoding = [System.Text.UTF8Encoding]::new($false)

        $serverProcess = [System.Diagnostics.Process]::new()
        $serverProcess.StartInfo = $processInfo
        $started = $serverProcess.Start()
        if (-not $started) { throw '无法启动 codex app-server。' }
        # A long-lived server may write diagnostics indefinitely. Drain its
        # pipe without accumulating the entire history in the runner.
        $drain = $serverProcess.StandardError.BaseStream.CopyToAsync([IO.Stream]::Null, 8192)

        $sendMessage = {
            param([hashtable]$message)
            $serverProcess.StandardInput.WriteLine(($message | ConvertTo-Json -Depth 8 -Compress))
            $serverProcess.StandardInput.Flush()
        }

        & $sendMessage @{
            method = 'initialize'
            id = 1
            params = @{
                clientInfo = @{
                    name = 'codex_usage_overlay'
                    title = 'Codex Usage Overlay'
                    version = '0.2.0'
                }
            }
        }
        & $sendMessage @{ method = 'initialized'; params = @{} }

        $state = @{
            NextId       = 2
            PendingId    = $null
            Deadline     = 0L
            NextFallback = 0L
            NextAllowed  = 0L
            RefreshPending = $false
        }
        $readTask = $null

        while (-not $stopRequested) {
            $command = $null
            while ($CommandQueue.TryDequeue([ref]$command)) {
                if ($command -eq 'stop') {
                    $stopRequested = $true
                    break
                }
                if ($command -eq 'refresh') {
                    $state.RefreshPending = $true
                }
                $command = $null
            }
            if ($stopRequested) { break }

            $now = [Environment]::TickCount64
            if ($null -ne $state.PendingId -and $now -ge $state.Deadline) {
                if ($Once) { throw "读取剩余用量超时（$RequestTimeoutSeconds 秒）。" }
                throw "用量请求超过 $RequestTimeoutSeconds 秒未响应，正在重新连接。"
            }

            if ($null -eq $state.PendingId -and $now -ge $state.NextAllowed -and
                ($state.RefreshPending -or $now -ge $state.NextFallback)) {
                $requestId = [int]$state.NextId
                $state.NextId = $requestId + 1
                $state.PendingId = $requestId
                $state.RefreshPending = $false
                # Coalesce bursts, including notifications received during a read.
                $state.NextAllowed = $now + 1000
                $state.Deadline = $now + 1000L * $RequestTimeoutSeconds
                & $sendMessage @{ method = 'account/rateLimits/read'; id = $requestId }
            }

            if (-not $readTask) {
                $readTask = $serverProcess.StandardOutput.ReadLineAsync()
            }
            if (-not $readTask.Wait(250)) { continue }

            $responseLine = $readTask.Result
            $readTask = $null
            if ($null -eq $responseLine) {
                throw 'codex app-server 连接已关闭。'
            }

            try {
                $response = $responseLine | ConvertFrom-Json -Depth 24
            }
            catch {
                continue
            }

            if ($null -eq $response) { continue }
            if ($response.PSObject.Properties['method'] -and
                $response.method -eq 'account/rateLimits/updated') {
                # 通知只携带发生变化的额度，合并后补读完整数据。
                $state.RefreshPending = $true
                continue
            }

            if ($response.PSObject.Properties['id'] -and
                $null -ne $state.PendingId -and
                [string]$response.id -eq [string]$state.PendingId) {
                $state.PendingId = $null
                $state.NextFallback = [Environment]::TickCount64 + 1000L * $FallbackSeconds

                if ($response.PSObject.Properties.Name -contains 'error') {
                    $errorMessage = if ($response.error.message -match 'authentication required') {
                        'Codex CLI 尚未登录。请先在终端运行 codex login。'
                    }
                    else {
                        "读取剩余用量失败：$($response.error | ConvertTo-Json -Depth 8 -Compress)"
                    }
                    if ($Once) { throw $errorMessage }
                    Write-WatcherEvent 'error' $null $errorMessage
                    # A request-level error does not close the app-server connection.
                    # Retry quickly instead of leaving the UI stale until the 60s fallback.
                    $state.NextAllowed = [Environment]::TickCount64 + 3000
                    $state.NextFallback = $state.NextAllowed
                    continue
                }

                if ($Once) {
                    $response.result | ConvertTo-Json -Depth 24 -Compress
                    return
                }
                Write-WatcherEvent 'usage' $response.result
                $lastErrorMessage = ''
            }
        }
    }
    catch {
        if ($Once) { throw }
        $message = $_.Exception.Message
        if ($message -ne $lastErrorMessage -or
            ([DateTime]::Now - $lastErrorAt).TotalSeconds -ge 60) {
            Write-WatcherEvent 'error' $null $message
            $lastErrorMessage = $message
            $lastErrorAt = [DateTime]::Now
        }
    }
    finally {
        if ($serverProcess) {
            try {
                if ($started -and -not $serverProcess.HasExited) {
                    try { $serverProcess.StandardInput.Close() } catch [IO.IOException] { }
                    if (-not $serverProcess.WaitForExit(500)) {
                        $serverProcess.Kill($true)
                        $null = $serverProcess.WaitForExit(2000)
                    }
                }
            } catch [InvalidOperationException] {
                if ($started -and -not $serverProcess.HasExited) { throw }
            } finally { $serverProcess.Dispose() }
        }
    }
    # Startup itself may fail repeatedly. Consume stop even when we never
    # reached the request loop, and release the old process before backing off.
    for ($i=0; -not $stopRequested -and $i -lt 12; $i++) {
        $command = $null
        while ($CommandQueue.TryDequeue([ref]$command)) {
            if ($command -eq 'stop') { return }
        }
        Start-Sleep -Milliseconds 250
    }
}
