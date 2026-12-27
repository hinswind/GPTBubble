[CmdletBinding()]
param([switch]$CheckOnly, [switch]$Watch, [switch]$Reload)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Write-PageStatus([string]$message) {
    try {
        $dir = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'GPTBubble'
        [IO.Directory]::CreateDirectory($dir) | Out-Null
        # 只记录本次状态，不保存调试地址、对话内容或用量。
        Set-Content -LiteralPath (Join-Path $dir 'page-status.txt') -Encoding utf8 -Value (
            '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $message)
        if (Get-Command Write-GPTBubbleLog -CommandType Function -ErrorAction SilentlyContinue) {
            Write-GPTBubbleLog 'INFO' "页面状态 $message"
        }
    } catch { }
}

function Find-DesktopRuntime([switch]$StoreOnly) {
    $pkg = Get-AppxPackage -Name OpenAI.Codex | Where-Object PackageFamilyName -eq 'OpenAI.Codex_2p2nqsd0c76g0' | Select-Object -First 1
    if (-not $pkg) { throw '找不到当前用户的 Codex 商店版。' }
    $app = Join-Path $pkg.InstallLocation 'app\ChatGPT.exe'
    if (-not ('CodexLaunchGuard' -as [type])) { Add-Type -Path (Join-Path $PSScriptRoot 'CodexLaunchGuard.cs') }
    $entry = @((Get-AppxPackageManifest $pkg).Package.Applications.Application |
        Where-Object { $_.Id -eq 'App' -and ($_.Executable -replace '/', '\') -eq 'app\ChatGPT.exe' })
    if (-not [IO.File]::Exists($app) -or $entry.Count -ne 1 -or
        "$($pkg.PackageFamilyName)!$($entry[0].Id)" -ne [CodexLaunchGuard]::AppId) {
        throw '未能核对 Codex 的商店应用启动入口，已保留普通启动。'
    }
    $runtime = [pscustomobject]@{ App = $app; Launcher = [CodexLaunchGuard]::AppId; Node = $null; Version = $pkg.Version }
    if ($StoreOnly) { return $runtime }
    [CodexLaunchGuard]::CheckActivation()
    # Keep the system Node installation unchanged. Use the bundled runtime when needed.
    $node = $null
    $candidates = @(
        (Get-Command node.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Source)
        (Join-Path ([Environment]::GetFolderPath('UserProfile')) '.cache\codex-runtimes\codex-primary-runtime\dependencies\node\bin\node.exe')
    )
    foreach ($candidate in $candidates) {
        if ($candidate -and [IO.File]::Exists($candidate) -and (& $candidate -p 'typeof WebSocket') -eq 'function') {
            $node = $candidate
            break
        }
    }
    if (-not $node) { throw '页面模式需要支持 WebSocket 的 Node.js 22.4 或更新版本。' }
    $cli = (Get-Command codex.cmd -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    if (-not [IO.File]::Exists((Join-Path (Split-Path $cli) 'node_modules\@openai\codex\bin\codex.js'))) {
        throw '找不到 Codex CLI 入口。'
    }
    foreach ($name in @('quota-bar.mjs','codex-page.mjs','session-usage.mjs','Watch-CodexUsage.ps1')) {
        if (-not [IO.File]::Exists((Join-Path $PSScriptRoot $name))) { throw "缺少 $name" }
    }
    $null = Get-Command Get-NetTCPConnection -ErrorAction Stop
    $runtime.Node = $node
    return $runtime
}

function New-PagePort {
    # 用操作系统分配的临时回环端口。不扫描其他服务，不读写浏览器配置。
    $reservation = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    try {
        $reservation.Start()
        return $reservation.LocalEndpoint.Port
    } finally { $reservation.Stop() }
}

function Start-StoreClient([int]$port) {
    [CodexLaunchGuard]::LaunchStoreApp($port)
}

function Start-DesktopSession($runtime, [int]$port, [switch]$RestoreOnLaunchError) {
    $sessionId = [Diagnostics.Process]::GetCurrentProcess().SessionId
    if (-not (Wait-DesktopVacancy $sessionId -AfterExit:$RestoreOnLaunchError)) { throw 'Codex 进程或托盘尚未退出，跳过重复启动。' }
    $start = [DateTime]::Now
    try {
        $activatedId = Start-StoreClient $port
    } catch {
        # Only a definite rejection can fall back. A delayed COM reply might
        # already have launched the app, so never start a second copy on timeout.
        $cause = $_.Exception.GetBaseException()
        # E_INVALIDARG, E_NOTIMPL, E_NOINTERFACE, REGDB_E_CLASSNOTREG.
        if ($RestoreOnLaunchError -and $cause.HResult -in @(0x80070057,0x80004001,0x80004002,0x80040154)) {
            if (Wait-DesktopVacancy $sessionId) {
                Start-Process -FilePath (Join-Path $env:WINDIR 'explorer.exe') -ArgumentList "shell:AppsFolder\$($runtime.Launcher)" -ErrorAction Stop
                Write-PageStatus '增强启动失败，已请求普通启动'
            }
        }
        throw
    }
    if (-not $activatedId) { throw 'Windows 没有返回可核验的进程，已停止本次增强。' }
    Write-PageStatus "Windows 已响应启动请求（PID=$activatedId），等待本机页面接口"
    $until = [DateTime]::UtcNow.AddSeconds(50)
    do {
        Start-Sleep -Milliseconds 450
        $listeners = @(Get-NetTCPConnection -State Listen -LocalPort $port -ErrorAction SilentlyContinue)
        if (-not $listeners.Count) { continue }
        $listener = $listeners | Where-Object LocalAddress -eq '127.0.0.1' | Select-Object -First 1
        if (-not $listener -or ($listeners | Where-Object LocalAddress -notin @('127.0.0.1','::1'))) {
            throw '调试端口未限定在本机，已取消连接。请退出客户端。'
        }
        $owner = Get-Process -Id $listener.OwningProcess
        if ($owner.Id -ne $activatedId -or $owner.Path -ne $runtime.App -or
            $owner.StartTime -lt $start.AddSeconds(-1) -or $owner.SessionId -ne $sessionId) {
            throw '临时端口不属于本次启动的 Codex，已取消连接。'
        }
        $roots = @(Get-SettledRoots $sessionId)
        if ($roots.Count -ne 1 -or -not (Test-RootIdentity $roots[0] $owner $runtime)) {
            # Only our own new, untouched process may yield to a competing native
            # instance. Never close a pre-existing process or a different PID.
            Resolve-ActivationRace $roots $owner $runtime $port $start
            throw '启动期间出现其他 Codex 实例，已停止接管。'
        }
        return [pscustomobject]@{ AppProcess = $owner; Port = $port }
    } while ([DateTime]::UtcNow -lt $until)
    throw '未等到本次 Codex 启动的本机调试接口。请检查客户端是否已完全退出，包括托盘进程。'
}

function Get-LivePageSession($runtime, $app) {
    $roots = @(Get-DesktopRoots $app.SessionId)
    if ($roots.Count -ne 1 -or -not (Test-RootIdentity $roots[0] $app $runtime)) {
        throw '当前 Codex 实例已变化，已取消重载。'
    }
    $exe = [regex]::Escape($runtime.App)
    if ($roots[0].CommandLine.Trim() -notmatch ('^(?:"{0}"|{0})\s+--remote-debugging-address=127\.0\.0\.1\s+--remote-debugging-port=(\d+)$' -f $exe)) {
        throw '当前实例没有页面增强接口，已保留原窗口。'
    }
    $port = [int]$Matches[1]
    if ($port -lt 1024 -or $port -gt 65535) { throw '页面接口无效。' }
    $listeners = @(Get-NetTCPConnection -State Listen -LocalPort $port -ErrorAction Stop)
    if ($listeners.Count -ne 1 -or $listeners[0].LocalAddress -ne '127.0.0.1' -or
        $listeners[0].OwningProcess -ne $app.Id -or $app.HasExited) {
        throw '页面接口不属于当前 Codex，已取消重载。'
    }
    [pscustomobject]@{ AppProcess = $app; Port = $port }
}

function Request-PageReload($runtime) {
    $sessionId = [Diagnostics.Process]::GetCurrentProcess().SessionId
    $roots = @(Get-DesktopRoots $sessionId)
    if ($roots.Count -ne 1) { throw '重载需要唯一且正在运行的 Codex 实例。' }
    $app = [Diagnostics.Process]::GetProcessById($roots[0].ProcessId)
    $signal = $null
    try {
        $session = Get-LivePageSession $runtime $app
        $nativeEvent = "Local\GPTBubbleNativeReload-$($app.Id)-$($app.StartTime.ToFileTimeUtc())"
        if ([Threading.EventWaitHandle]::TryOpenExisting($nativeEvent, [ref]$signal)) {
            if ($CheckOnly) { '当前 GPTBubble 原生组件支持原地重载。' }
            elseif (-not $app.HasExited -and $signal.Set()) { '已请求重载原生额度组件，原 Codex 窗口保持打开。' }
            else { throw '原生额度组件已退出。' }
            return
        }
        if (-not $runtime.Node) { $runtime = Find-DesktopRuntime }
        $path = [regex]::Escape((Join-Path $PSScriptRoot 'codex-page.mjs'))
        $argsPattern = '(?:^|\s)(?:"{0}"|{0})\s+{1}\s+--bubble$' -f $path,$session.Port
        $bridges = @(Get-CimInstance Win32_Process -Filter "Name='node.exe' AND SessionId=$sessionId" |
            Where-Object { $_.ExecutablePath -eq $runtime.Node -and $_.CommandLine -match $argsPattern })
        if ($bridges.Count -ne 1 -or $app.HasExited -or
            -not [Threading.EventWaitHandle]::TryOpenExisting("Local\GPTBubbleReload-$($bridges[0].ProcessId)", [ref]$signal)) {
            throw '未找到支持重载的 GPTBubble 页面组件，已保留现状。'
        }
        if (-not $CheckOnly) {
            $null = $signal.Set()
            '已请求重新加载额度条和用量服务，原 Codex 窗口保持打开。'
        } else { '当前 GPTBubble 支持原地重载。' }
    } finally {
        if ($signal) { $signal.Dispose() }
        $app.Dispose()
    }
}

function Start-QuotaSession($runtime, $session, [scriptblock]$checkTray, $StopSignal = $null) {
    $commands = [Collections.Concurrent.ConcurrentQueue[string]]::new()
    $watcher = Join-Path $PSScriptRoot 'Watch-CodexUsage.ps1'
    $bridge = [Diagnostics.Process]::new()
    $info = $bridge.StartInfo
    $info.FileName = $runtime.Node
    $info.WorkingDirectory = $PSScriptRoot
    $info.ArgumentList.Add((Join-Path $PSScriptRoot 'codex-page.mjs'))
    $info.ArgumentList.Add([string]$session.Port)
    $info.ArgumentList.Add('--bubble')
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.Environment['NODE_USE_ENV_PROXY'] = '0'
    $info.RedirectStandardInput = $true
    $info.RedirectStandardOutput = $true
    $info.StandardInputEncoding = [Text.UTF8Encoding]::new($false)
    $job = $null
    $started = $false
    $bubble = $null
    $latest = $null
    $reloadSignal = $null
    try {
        if ($session.AppProcess.HasExited) { return }
        $started = $bridge.Start()
        if (-not $started) { throw '无法启动页面组件。' }
        $reloadSignal = [Threading.EventWaitHandle]::new($false, 'AutoReset', "Local\GPTBubbleReload-$($bridge.Id)")
        $job = Start-ThreadJob -ArgumentList $watcher,$commands -ScriptBlock {
            param($file, $queue)
            & $file -CommandQueue $queue
        }
        $pending = $bridge.StandardOutput.ReadLineAsync()
        $mounted = $false
        $awaitingPage = $false
        $until = [Environment]::TickCount64 + 65000
        $lastSignal = [Environment]::TickCount64
        while (-not $session.AppProcess.HasExited) {
            if ($StopSignal -and $StopSignal.WaitOne(0)) { return }
            if (![bool]$pending.IsCompleted -and [Environment]::TickCount64 - $lastSignal -gt 45000) {
                throw '页面组件未响应。'
            }
            if ($checkTray) { & $checkTray }
            if ($bubble -and $bubble.Control.Dismissed) { return }
            if ($reloadSignal.WaitOne(0)) { return 'reload' }
            if ($job.State -notin @('NotStarted', 'Running')) { throw '本地用量服务已停止。' }
            if (!$bridge.HasExited -and !$pending.IsCompleted -and $job.Output.Count -gt 0) {
                foreach ($line in @(Receive-Job -Job $job)) {
                    if ($line) {
                        $latest = [string]$line
                        if ($bubble) { $bubble.Control.Latest = $latest }
                        $bridge.StandardInput.WriteLine($latest)
                    }
                }
            }
            if ($pending.Wait(300)) {
                if ($null -eq $pending.Result) { break }
                $lastSignal = [Environment]::TickCount64
                $status = $pending.Result
                $pending = $bridge.StandardOutput.ReadLineAsync()
                # A previous bridge may have queued fallback while we were
                # closing WPF. Require a fresh page observation after resume.
                if ($awaitingPage -and $status -in @('fallback','resume')) { continue }
                if ($status -in @('waiting','prepare','mounted','ready')) { $awaitingPage = $false }
                if ($bubble -and $status -in @('resume','mounted','ready')) {
                    # Also retire a visible fallback if the renderer recovered
                    # without a normal handshake. Respect explicit dismissal.
                    Stop-BubbleFallback $bubble
                    $dismissed = $bubble.Control.Dismissed
                    $bubble = $null
                    if ($dismissed) { return }
                }
                switch ($status) {
                    'exit' { return }
                    'heartbeat' { continue }
                    { $_ -in 'stats-ready','stats-hidden','stats-unbound','stats-pending','stats-no-context' } {
                        $label = @{
                            'stats-ready'='会话 Token 圆环可见'
                            'stats-hidden'='有上下文数据，圆环暂不可见'
                            'stats-unbound'='未识别唯一的本地会话'
                            'stats-pending'='等待本地会话用量记录'
                            'stats-no-context'='等待上下文快照'
                        }[$status]
                        if ($mounted -and !$bubble) { Write-PageStatus "内嵌额度已显示，$label" }
                    }
                    'refresh' { $commands.Enqueue('refresh') }
                    'prepare' {
                        if (-not $bubble) {
                            $bubble = Start-BubbleFallback $session.AppProcess $runtime -PageOwner -Prepare -commands $commands -latest $latest
                        }
                    }
                    'fallback' {
                        if ($bubble -and $bubble.Pending.IsCompleted) {
                            Stop-BubbleFallback $bubble
                            $bubble = $null
                        }
                        if ($bubble -and $bubble.Control.Preparing) {
                            $bubble.Control.Preparing = $false
                            Write-PageStatus "已请求顶部居中 Bubble（PID=$($session.AppProcess.Id)）"
                        } elseif (-not $bubble) {
                            $bubble = Start-BubbleFallback $session.AppProcess $runtime -PageOwner -commands $commands -latest $latest
                        }
                    }
                    'resume' {
                        $awaitingPage = $true
                        $bridge.StandardInput.WriteLine('{"kind":"resume"}')
                        $until = [Environment]::TickCount64 + 65000
                    }
                    'mounted' {
                        $mounted = $true
                        Write-PageStatus '已挂载到 Codex 页面标题栏'
                    }
                    'ready' {
                        $mounted = $true
                        Write-PageStatus '已挂载到 Codex 页面标题栏，额度数据已显示'
                    }
                    'waiting' {
                        if ($mounted) {
                            $mounted = $false
                            $until = [Environment]::TickCount64 + 65000
                            Write-PageStatus '等待 Codex 页面重新建立标题栏'
                        }
                    }
                }
            }
            if (-not $mounted -and -not $bubble -and [Environment]::TickCount64 -gt $until) {
                throw '当前版本未发现可用的 Codex 页面标题栏。'
            }
        }
        if (-not $session.AppProcess.HasExited) {
            if ($bubble -and $bubble.Control.Dismissed) { return }
            $null = $bridge.WaitForExit(1000)
            if ($bridge.HasExited -and (Get-Command Write-GPTBubbleLog -ErrorAction SilentlyContinue)) {
                Write-GPTBubbleLog 'WARN' "页面组件意外退出，退出码 $($bridge.ExitCode)"
            }
            throw '页面连接已断开。'
        }
    } finally {
        if ($reloadSignal) { $reloadSignal.Dispose() }
        # Stop the feed concurrently with renderer teardown. A broken stdin
        # pipe must not strand the job or keep its app-server alive.
        if ($job) { $commands.Enqueue('stop') }
        try {
            if ($bubble) { Stop-BubbleFallback $bubble }
        } finally {
            try {
                if ($started -and -not $bridge.HasExited) {
                    try { $bridge.StandardInput.Close() } catch [IO.IOException] { }
                    if (-not $bridge.WaitForExit(6000)) { $bridge.Kill() }
                }
            } finally {
                $bridge.Dispose()
                if ($job) {
                    Wait-Job $job -Timeout 5 | Out-Null
                    Remove-Job $job -Force -ErrorAction SilentlyContinue
                }
            }
        }
    }
}

function Invoke-PageSession($runtime, [int]$port, [switch]$RestoreOnLaunchError) {
    Write-PageStatus "正在启动 Codex $($runtime.Version)"
    $session = Start-DesktopSession $runtime $port -RestoreOnLaunchError:$RestoreOnLaunchError
    try {
        Write-PageStatus '已核对本机 Codex 进程，等待页面标题栏'
        $guard = @{armed=[DateTime]::UtcNow; next=0L; seen=0}
        Invoke-VerifiedPageLoop $runtime $session $guard
        Write-PageStatus '页面增强已退出'
        # 即使用户在页面内退出额度条，本次打开也不再接管。
        Wait-DesktopExit $session.AppProcess $runtime -guard $guard
    } finally {
        $session.AppProcess.Dispose()
    }
}

. (Join-Path $PSScriptRoot 'Watch-CodexLaunch.ps1')
$native = Join-Path $PSScriptRoot 'GPTBubble.exe'
if ($Reload) {
    Request-PageReload (Find-DesktopRuntime -StoreOnly)
    return
}
if ([IO.File]::Exists($native)) {
    if ($CheckOnly) {
        $details = & $native --check | Out-String
        if ($LASTEXITCODE) { throw "原生程序检查未通过。$details" }
        $runtime = Find-DesktopRuntime -StoreOnly
        $running = @(Get-DesktopRoots ([Diagnostics.Process]::GetCurrentProcess().SessionId))
        if (-not $Watch) {
            [pscustomobject]@{ Version=$runtime.Version; Launcher=$runtime.Launcher; AlreadyOpen=$running.Count -gt 0 }
            return
        }
        $start = [Diagnostics.Process]::GetCurrentProcess().StartTime.ToUniversalTime()
        $decision = if ($running.Count) {
            Get-LaunchDecision $running $runtime $start ([DateTime]::MinValue) ([DateTime]::UtcNow) ([CodexLaunchGuard]::IdleMilliseconds())
        } else { 'waiting' }
        [pscustomobject]@{ Version=$runtime.Version; MainCount=$running.Count; Decision=$decision; Tray=(Get-DesktopTrayState); AppId=$runtime.Launcher; Runtime='GPTBubble.exe' }
    } else {
        $mode = if ($Watch) { '--watch' } else { '--open' }
        & $native $mode | Out-Null
        if ($LASTEXITCODE) { throw "GPTBubble 启动失败，退出码 $LASTEXITCODE。" }
    }
    return
}
if ($Watch) {
    Watch-CodexLaunch -CheckOnly:$CheckOnly
    return
}

$lease = $null
$created = $false
try {
    $runtime = Find-DesktopRuntime
    $sessionId = [Diagnostics.Process]::GetCurrentProcess().SessionId
    $running = @(Get-DesktopRoots $sessionId)
    if ($CheckOnly) {
        [pscustomobject]@{ Version = $runtime.Version; Launcher = $runtime.Launcher; AlreadyOpen = $running.Count -gt 0 }
        return
    }
    # 已打开的原版客户端不能在运行中追加调试参数。不要在这种情况下触发旧条让位。
    if ($running.Count) {
        if ([Threading.Mutex]::TryOpenExisting('Local\GPTBubblePage', [ref]$lease)) {
            return
        }
        throw 'ChatGPT 仍在运行。请从托盘或应用菜单完全退出后再双击 Open-Codex.vbs。当前会话未被关闭。'
    }
    $lease = [Threading.Mutex]::new($false, 'Local\GPTBubblePage', [ref]$created)
    if (-not $created) { return }
    Invoke-PageSession $runtime (New-PagePort)
} catch {
    if ($CheckOnly) { throw }
    if ($lease -and $created) { Write-PageStatus '启动失败或连接已断开' }
    Add-Type -AssemblyName PresentationFramework
    [System.Windows.MessageBox]::Show($_.Exception.Message, 'GPTBubble') | Out-Null
    exit 1
} finally {
    if ($lease) { $lease.Dispose() }
}
