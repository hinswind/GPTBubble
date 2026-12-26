$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = Split-Path -Parent $PSScriptRoot
$sourceText = Get-Content -LiteralPath (Join-Path $root 'CodexUsageOverlay.ps1') -Raw -Encoding utf8
# 运行真实的 XAML、事件和定位代码。测试不占用生产单实例锁，也不启动用量服务。
$sourceText = $sourceText.Replace('Local\CodexUsageOverlay', "Local\GPTBubbleTest-$PID")
$sourceText = $sourceText.Replace('$PSScriptRoot', '$root')
$sourceText = $sourceText.Replace('$script:detailsWindow.Show()', '$null = [Windows.Interop.WindowInteropHelper]::new($script:detailsWindow).EnsureHandle()')
$sourceText = $sourceText.Substring(0, $sourceText.LastIndexOf("`nStart-UsageWatcher"))
. ([scriptblock]::Create($sourceText))

function New-TestFrame([int]$width) {
    $params = [Windows.Interop.HwndSourceParameters]::new('GPTBubble.TestFrame', $width, 720)
    $params.WindowStyle = [int]::MinValue # WS_POPUP，不显示测试宿主
    $params.PositionX = 35
    $params.PositionY = 45
    return [Windows.Interop.HwndSource]::new($params)
}

function Assert-BarPosition([IntPtr]$parentHandle) {
    $handle = $script:childSource.Handle
    if ([CodexWindowFinder]::GetParent($handle) -ne $parentHandle) { throw '不是宿主子窗口' }
    if ($window.IsVisible -or $window.Content -or $script:childSource.RootVisual -ne $bar) {
        throw '控件仍由浮窗承载'
    }
    $parentRect = [CodexWindowFinder+RECT]::new()
    $barRect = [CodexWindowFinder+RECT]::new()
    if (-not [CodexWindowFinder]::GetVisibleWindowRect($parentHandle, [ref]$parentRect) -or
        -not [CodexWindowFinder]::GetWindowRect($handle, [ref]$barRect)) { throw '窗口不可用' }
    if ([Math]::Abs($parentRect.Left + $parentRect.Right - $barRect.Left - $barRect.Right) -gt 1) {
        throw '内嵌额度条未居中'
    }
    $scale = ($barRect.Right - $barRect.Left) / 224
    if ([Math]::Abs(($barRect.Top + $barRect.Bottom) / 2 - $parentRect.Top - 22 * $scale) -gt 1) {
        throw '未在标题栏垂直居中'
    }
}

function Write-ResetBadgeState { param($count, $expiry, $color) }
$frame = New-TestFrame 1031
$second = $null
try {
    $null = Update-EmbeddedBar $frame.Handle
    Assert-BarPosition $frame.Handle
    $first = $script:childSource
    $null = Update-EmbeddedBar $frame.Handle
    if ($first -ne $script:childSource) { throw '重复挂载' }
    $data = [pscustomobject]@{
        rateLimits = [pscustomobject]@{
            credits = [pscustomobject]@{balance='62100.988968'}
            primary = [pscustomobject]@{ usedPercent = 4; windowDurationMins = 300; resetsAt = 1800000000 }
            secondary = [pscustomobject]@{ usedPercent = 40; windowDurationMins = 10080; resetsAt = 1800000100 }
        }
        rateLimitResetCredits = [pscustomobject]@{ availableCount = 2; credits = @() }
    }
    Show-Usage $data
    $bar.UpdateLayout()
    if ($periodText.Text -ne '每周' -or $percentText.Text -ne '60%' -or
        $resetCreditCountText.Text -ne '2' -or $bar.ContextMenu -ne $contextMenu -or
        $bar.ToolTip -ne $resetToolTip -or $bar.ActualWidth -le 0) { throw '控件内容或交互缺失' }
    Write-Output 'PASS: WPF child, title-bar geometry, single mount, quota and badge'
    Show-UsageDetails
    $owner = [Windows.Interop.WindowInteropHelper]::new($script:detailsWindow).Owner
    $body = $script:detailsWindow.FindName('DetailsBody')
    if ($owner -ne $frame.Handle -or $body.Children.Count -ne 5 -or
        $body.Children[0].Children[0].Text -ne '可用额度' -or $body.Children[0].Children[1].Text -ne '62,101') {
        throw '详情窗未关联到实际宿主或数据缺失'
    }
    $data.rateLimits.credits.balance='0'
    Update-UsageDetails $data
    if ($body.Children[0].Children[1].Text -ne '0') {throw '详情余额没有刷新'}
    $script:detailsWindow.Close()
    Write-Output 'PASS: details owner, two quota cards and reset summary'
    $second = New-TestFrame 830
    $null = Update-EmbeddedBar $second.Handle
    Assert-BarPosition $second.Handle
    if (-not $first.IsDisposed) { throw '切换宿主后子窗口未释放' }
    $second.Dispose()
    $null = Update-EmbeddedBar $frame.Handle
    Assert-BarPosition $frame.Handle
    Disconnect-UsageBar
    $window.Content = $bar
    if ($script:childSource -or $window.Content -ne $bar) { throw '无法恢复浮窗内容' }
    $null = Update-EmbeddedBar $frame.Handle
    Assert-BarPosition $frame.Handle
    Write-Output 'PASS: host switch, parent close, reattach and floating content reuse'
}
finally {
    Disconnect-UsageBar
    if ($second) { $second.Dispose() }
    $frame.Dispose()
    $window.Close()
}
