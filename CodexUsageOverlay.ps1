[CmdletBinding()]
param(
    [int]$RefreshSeconds = 60,
    [ValidateRange(28, 100)][double]$TitleBarHeight = 44,
    [string]$StopMarkerPath,
    [switch]$Floating,
    [hashtable]$Fallback
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ($PSVersionTable.PSEdition -ne 'Core') {
    throw '请使用 PowerShell 7（pwsh.exe）运行。'
}

$createdNew = $false
$script:singleInstanceMutex = [Threading.Mutex]::new(
    $true,
    'Local\CodexUsageOverlay',
    [ref]$createdNew
)
if (-not $createdNew) {
    $script:singleInstanceMutex.Dispose()
    return
}

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
Add-Type -TypeDefinition @'
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;

public static class CodexWindowFinder
{
    public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    [StructLayout(LayoutKind.Sequential)]
    public struct RECT { public int Left, Top, Right, Bottom; }

    [StructLayout(LayoutKind.Sequential)]
    private struct POINT { public int X, Y; }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Auto)]
    private struct MONITORINFO
    {
        public int Size;
        public RECT Monitor;
        public RECT Work;
        public uint Flags;
    }

    [DllImport("user32.dll")]
    private static extern bool EnumWindows(EnumWindowsProc callback, IntPtr lParam);
    [DllImport("user32.dll")]
    public static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll")]
    public static extern IntPtr GetParent(IntPtr hWnd);
    [DllImport("user32.dll")]
    private static extern bool ScreenToClient(IntPtr hWnd, ref POINT point);
    [DllImport("user32.dll")]
    private static extern uint GetDpiForWindow(IntPtr hWnd);
    [DllImport("user32.dll")]
    public static extern IntPtr GetWindowDpiAwarenessContext(IntPtr hWnd);
    [DllImport("user32.dll")]
    public static extern IntPtr SetThreadDpiAwarenessContext(IntPtr context);
    [DllImport("user32.dll")]
    public static extern bool IsIconic(IntPtr hWnd);
    [DllImport("user32.dll")]
    private static extern bool IsZoomed(IntPtr hWnd);
    [DllImport("user32.dll")]
    public static extern bool GetWindowRect(IntPtr hWnd, out RECT rect);
    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool SetWindowPos(
        IntPtr hWnd,
        IntPtr hWndInsertAfter,
        int x,
        int y,
        int width,
        int height,
        uint flags);
    [DllImport("user32.dll")]
    private static extern IntPtr GetWindow(IntPtr hWnd, uint command);
    [DllImport("user32.dll")]
    private static extern IntPtr MonitorFromWindow(IntPtr hWnd, uint flags);
    [DllImport("user32.dll", CharSet = CharSet.Auto)]
    private static extern bool GetMonitorInfo(IntPtr monitor, ref MONITORINFO info);
    [DllImport("dwmapi.dll")]
    private static extern int DwmGetWindowAttribute(
        IntPtr hWnd,
        int attribute,
        out RECT value,
        int valueSize);
    [DllImport("dwmapi.dll")]
    private static extern int DwmGetWindowAttribute(IntPtr hWnd, int attribute, out int value, int valueSize);
    [DllImport("user32.dll")]
    private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint processId);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetClassName(IntPtr hWnd, StringBuilder text, int maxCount);

    public static bool IsDesktopFrame(IntPtr handle)
    {
        var name = new StringBuilder(64);
        return GetClassName(handle, name, name.Capacity) > 0 &&
            name.ToString() == "Chrome_WidgetWin_1";
    }

    // 子控件使用客户区坐标。最大化时，客户区原点可能在可见工作区之外。
    public static RECT GetBarBounds(IntPtr parent, double width, double height, double titleHeight)
    {
        var dpi = GetDpiForWindow(parent);
        if (dpi == 0 || !GetVisibleWindowRect(parent, out var frame))
            throw new InvalidOperationException("Codex 窗口已关闭。");
        double scale = dpi / 96.0;
        int w = (int)Math.Round(width * scale);
        int h = (int)Math.Round(height * scale);
        var point = new POINT {
            X = (frame.Left + frame.Right - w) / 2,
            Y = frame.Top + (int)Math.Round((titleHeight * scale - h) / 2)
        };
        if (!ScreenToClient(parent, ref point))
            throw new InvalidOperationException("无法定位 Codex 标题栏。");
        return new RECT { Left = point.X, Top = point.Y, Right = point.X + w, Bottom = point.Y + h };
    }

    public static bool PositionChild(IntPtr handle, RECT bounds)
    {
        const uint SWP_NOACTIVATE = 0x0010, SWP_SHOWWINDOW = 0x0040;
        return SetWindowPos(handle, IntPtr.Zero, bounds.Left, bounds.Top,
            bounds.Right - bounds.Left, bounds.Bottom - bounds.Top, SWP_NOACTIVATE | SWP_SHOWWINDOW);
    }

    public static bool GetVisibleWindowRect(IntPtr hWnd, out RECT rect)
    {
        const int DWMWA_EXTENDED_FRAME_BOUNDS = 9;
        bool found = DwmGetWindowAttribute(
            hWnd,
            DWMWA_EXTENDED_FRAME_BOUNDS,
            out rect,
            Marshal.SizeOf<RECT>()) == 0;
        if (!found)
        {
            found = GetWindowRect(hWnd, out rect);
        }
        if (!found) return false;

        // Electron 最大化窗口仍会把不可见缩放边框报告为可见边界（通常向外 8px）。
        // 最大化时以所属显示器工作区为准，避免顶部状态条被负坐标裁切。
        if (IsZoomed(hWnd))
        {
            const uint MONITOR_DEFAULTTONEAREST = 2;
            var monitor = MonitorFromWindow(hWnd, MONITOR_DEFAULTTONEAREST);
            var info = new MONITORINFO { Size = Marshal.SizeOf<MONITORINFO>() };
            if (monitor != IntPtr.Zero && GetMonitorInfo(monitor, ref info))
            {
                rect = info.Work;
            }
        }
        return true;
    }

    public static bool GetMonitorWorkArea(IntPtr hWnd, out RECT rect)
    {
        rect = new RECT();
        const uint MONITOR_DEFAULTTONEAREST = 2;
        var monitor = MonitorFromWindow(hWnd, MONITOR_DEFAULTTONEAREST);
        var info = new MONITORINFO { Size = Marshal.SizeOf<MONITORINFO>() };
        if (monitor == IntPtr.Zero || !GetMonitorInfo(monitor, ref info)) return false;
        rect = info.Work;
        return true;
    }

    private static bool IsCodexProcess(uint processId)
    {
        try
        {
            using var process = Process.GetProcessById((int)processId);
            var name = process.ProcessName;
            return name.Equals("ChatGPT", StringComparison.OrdinalIgnoreCase)
                || name.Equals("Codex", StringComparison.OrdinalIgnoreCase);
        }
        catch { return false; }
    }

    public static IntPtr FindLargestVisibleWindow(uint target = 0)
    {
        IntPtr best = IntPtr.Zero;
        long bestArea = 0;
        EnumWindows((window, _) =>
        {
            if (!IsWindowVisible(window) || IsIconic(window)) return true;
            GetWindowThreadProcessId(window, out var processId);
            if (target == 0 ? !IsCodexProcess(processId) : (target != processId || !IsDesktopFrame(window))) return true;
            // A window on a different virtual desktop may still be WS_VISIBLE.
            const int DWMWA_CLOAKED = 14;
            if (DwmGetWindowAttribute(window, DWMWA_CLOAKED, out int cloaked, sizeof(int)) == 0 && cloaked != 0) return true;
            if (!GetVisibleWindowRect(window, out var rect)) return true;
            long width = Math.Max(0, rect.Right - rect.Left);
            long height = Math.Max(0, rect.Bottom - rect.Top);
            long area = width * height;
            if (area > bestArea && width > 500 && height > 300)
            {
                bestArea = area;
                best = window;
            }
            return true;
        }, IntPtr.Zero);
        return best;
    }

    public static bool PlaceWindowAbove(IntPtr window, IntPtr codexWindow)
    {
        const uint GW_HWNDPREV = 3;
        const uint SWP_NOSIZE = 0x0001;
        const uint SWP_NOMOVE = 0x0002;
        const uint SWP_NOACTIVATE = 0x0010;

        // hWndInsertAfter 表示“排在该窗口之后（更低）”。要让浮层位于
        // Codex 上方，需找到 Codex 当前的上一层，再插入两者之间。
        var windowAboveCodex = GetWindow(codexWindow, GW_HWNDPREV);
        if (windowAboveCodex == window) return true;
        return SetWindowPos(
            window,
            windowAboveCodex,
            0,
            0,
            0,
            0,
            SWP_NOSIZE | SWP_NOMOVE | SWP_NOACTIVATE);
    }
}
'@

[xml]$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="GPTBubble.UsageBar" Width="224" Height="28" WindowStyle="None" Cursor="Arrow"
        AllowsTransparency="True" Background="Transparent" Topmost="False"
        ShowInTaskbar="False" ShowActivated="False" Focusable="True"
        ResizeMode="NoResize" Opacity="1">
  <Grid Width="224" Height="26" VerticalAlignment="Center" ClipToBounds="True">
    <Border Background="#FFE3E5E7" BorderBrush="#FFCACED2" BorderThickness="1" CornerRadius="13" />
    <Border x:Name="ProgressFill" Width="0" HorizontalAlignment="Left"
            CornerRadius="11" Margin="2">
      <Border.Background>
        <LinearGradientBrush StartPoint="1,0.5" EndPoint="0,0.5">
          <GradientStop Color="#FFB7E6C4" Offset="0" />
          <GradientStop Color="#FF6FC68A" Offset="1" />
        </LinearGradientBrush>
      </Border.Background>
    </Border>
    <TextBlock x:Name="PeriodText" Text="--" Foreground="#FF65696D" FontSize="10.5"
               FontWeight="SemiBold" HorizontalAlignment="Left" VerticalAlignment="Center"
               Margin="12,0,0,0" />
    <TextBlock x:Name="PercentText" Text="--" Foreground="#FF4F5357" FontSize="11.5"
               FontWeight="SemiBold" HorizontalAlignment="Right" VerticalAlignment="Center"
               Margin="0,0,25,0" />
    <Border x:Name="ResetCreditBadge" MinWidth="15" Height="15" Padding="4,0"
            Background="#FF62C887" BorderBrush="#FFF8F8F8" BorderThickness="1"
            CornerRadius="8" HorizontalAlignment="Right" VerticalAlignment="Top"
            Margin="0,1,2,0" Visibility="Collapsed" Panel.ZIndex="3">
      <TextBlock x:Name="ResetCreditCountText" Text="0" Foreground="#FFFFFFFF"
                 FontSize="9" FontWeight="SemiBold" TextAlignment="Center"
                 HorizontalAlignment="Center" VerticalAlignment="Center" />
    </Border>
  </Grid>
</Window>
'@

$reader = [System.Xml.XmlNodeReader]::new($xaml)
$window = [Windows.Markup.XamlReader]::Load($reader)
$bar = $window.Content
$script:contentRendered = $false
$window.Add_ContentRendered({ $script:contentRendered = $true })
$script:overlayHandle = [IntPtr]::Zero
$script:childSource = $null
$script:childParent = [IntPtr]::Zero
$script:childBounds = $null
$script:failedParent = [IntPtr]::Zero
$progressFill = $window.FindName('ProgressFill')
$periodText = $window.FindName('PeriodText')
$percentText = $window.FindName('PercentText')
$resetCreditBadge = $window.FindName('ResetCreditBadge')
$resetCreditCountText = $window.FindName('ResetCreditCountText')

$resetToolTip = [Windows.Controls.ToolTip]::new()
$resetToolTip.Placement = 'Bottom'
$resetToolTip.PlacementTarget = $bar
$resetToolTip.VerticalOffset = 5
$resetToolTip.Background = [Windows.Media.Brushes]::Transparent
$resetToolTip.BorderThickness = [Windows.Thickness]::new(0)
$resetToolTip.Padding = [Windows.Thickness]::new(0)
$resetToolTip.HasDropShadow = $false
$tipBorder = [Windows.Controls.Border]::new()
$tipBorder.Background = [Windows.Media.BrushConverter]::new().ConvertFromString('#FAF7F7F7')
$tipBorder.BorderBrush = [Windows.Media.BrushConverter]::new().ConvertFromString('#FFE1E1E1')
$tipBorder.BorderThickness = [Windows.Thickness]::new(1)
$tipBorder.CornerRadius = [Windows.CornerRadius]::new(8)
$tipBorder.Padding = [Windows.Thickness]::new(10, 6, 10, 6)
$resetToolTipText = [Windows.Controls.TextBlock]::new()
$resetToolTipText.Text = '正在读取…'
$resetToolTipText.FontSize = 11
$resetToolTipText.Foreground = [Windows.Media.BrushConverter]::new().ConvertFromString('#FF202124')
$tipBorder.Child = $resetToolTipText
$resetToolTip.Content = $tipBorder
$bar.ToolTip = $resetToolTip
$resetToolTip.Add_Opened({
    $tipBorder.Measure([Windows.Size]::new([double]::PositiveInfinity, [double]::PositiveInfinity))
    $resetToolTip.HorizontalOffset = ($bar.ActualWidth - $tipBorder.DesiredSize.Width) / 2
})
[Windows.Controls.ToolTipService]::SetInitialShowDelay($bar, 180)
[Windows.Controls.ToolTipService]::SetShowDuration($bar, 12000)

$resetCreditToolTip = [Windows.Controls.ToolTip]::new()
$resetCreditToolTip.Placement = 'Bottom'
$resetCreditToolTip.PlacementTarget = $resetCreditBadge
$resetCreditToolTip.VerticalOffset = 5
$resetCreditToolTip.Background = [Windows.Media.Brushes]::Transparent
$resetCreditToolTip.BorderThickness = [Windows.Thickness]::new(0)
$resetCreditToolTip.Padding = [Windows.Thickness]::new(0)
$resetCreditToolTip.HasDropShadow = $false
$resetCreditTipBorder = [Windows.Controls.Border]::new()
$resetCreditTipBorder.Background = [Windows.Media.BrushConverter]::new().ConvertFromString('#FAF7F7F7')
$resetCreditTipBorder.BorderBrush = [Windows.Media.BrushConverter]::new().ConvertFromString('#FFE1E1E1')
$resetCreditTipBorder.BorderThickness = [Windows.Thickness]::new(1)
$resetCreditTipBorder.CornerRadius = [Windows.CornerRadius]::new(8)
$resetCreditTipBorder.Padding = [Windows.Thickness]::new(10, 6, 10, 6)
$resetCreditToolTipText = [Windows.Controls.TextBlock]::new()
$resetCreditToolTipText.FontSize = 11
$resetCreditToolTipText.Foreground = [Windows.Media.BrushConverter]::new().ConvertFromString('#FF202124')
$resetCreditTipBorder.Child = $resetCreditToolTipText
$resetCreditToolTip.Content = $resetCreditTipBorder
$resetCreditBadge.ToolTip = $resetCreditToolTip
$resetCreditToolTip.Add_Opened({
    $resetCreditTipBorder.Measure([Windows.Size]::new([double]::PositiveInfinity, [double]::PositiveInfinity))
    $resetCreditToolTip.HorizontalOffset = `
        ($resetCreditBadge.ActualWidth - $resetCreditTipBorder.DesiredSize.Width) / 2
})
[Windows.Controls.ToolTipService]::SetInitialShowDelay($resetCreditBadge, 180)
[Windows.Controls.ToolTipService]::SetShowDuration($resetCreditBadge, 12000)
$watcherScript = Join-Path $PSScriptRoot 'Watch-CodexUsage.ps1'
$script:usageCommands = [System.Collections.Concurrent.ConcurrentQueue[string]]::new()
$script:sharedFeed = $null -ne $Fallback -and $null -ne $Fallback.Commands
if ($script:sharedFeed) { $script:usageCommands = $Fallback.Commands }
$script:lastSharedLine = $null
$script:usageJob = $null
$script:nextWatcherRestart = [DateTime]::MinValue
$script:hasData = $false
$script:lastUsageData = $null
$script:detailsWindow = $null

function Format-WindowLabel([int]$minutes, [int]$index) {
    if ($minutes -ge 10000) { return '每周' }
    if ($minutes -ge 1440) { return ('每{0}天' -f [Math]::Round($minutes / 1440)) }
    if ($minutes -ge 60) { return ('每{0}小时' -f [Math]::Round($minutes / 60)) }
    if ($minutes -gt 0) { return ('每{0}分钟' -f $minutes) }
    return ('限额 {0}' -f ($index + 1))
}

function Format-ResetTime([long]$unixSeconds) {
    if ($unixSeconds -le 0) { return '' }
    $reset = [DateTimeOffset]::FromUnixTimeSeconds($unixSeconds).ToLocalTime()
    $remaining = $reset - [DateTimeOffset]::Now
    if ($remaining.TotalSeconds -le 0) { return '即将重置' }
    if ($remaining.TotalDays -ge 1) { return ('{0}天{1}小时后' -f [Math]::Floor($remaining.TotalDays), $remaining.Hours) }
    if ($remaining.TotalHours -ge 1) { return ('{0}小时{1}分后' -f [Math]::Floor($remaining.TotalHours), $remaining.Minutes) }
    return ('{0}分钟后' -f [Math]::Max(1, [Math]::Ceiling($remaining.TotalMinutes)))
}

$script:lastBadgeState = ''
function Write-ResetBadgeState([int]$count, [long]$expiry, [string]$color) {
    $state = "$count|$expiry|$color"
    if ($state -eq $script:lastBadgeState) { return }
    try {
        $directory = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'GPTBubble'
        $path = Join-Path $directory 'reset-badge.log'
        [IO.Directory]::CreateDirectory($directory) | Out-Null
        if ((Test-Path -LiteralPath $path) -and (Get-Item -LiteralPath $path).Length -ge 1MB) {
            Move-Item -LiteralPath $path -Destination "$path.previous" -Force
        }
        $expiryText = if ($expiry -gt 0) {
            [DateTimeOffset]::FromUnixTimeSeconds($expiry).ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss zzz')
        } else { 'unknown' }
        Add-Content -LiteralPath $path -Encoding UTF8 -Value (
            '{0} count={1} earliest={2} color={3}' -f [DateTimeOffset]::Now.ToString('o'), $count, $expiryText, $color)
        $script:lastBadgeState = $state
    }
    catch { } # 日志失败不能影响提醒。
}

function Update-ResetCreditBadge([object]$data, [long]$nowUnix = [DateTimeOffset]::Now.ToUnixTimeSeconds()) {
    $resetProperty = if ($data) { $data.PSObject.Properties['rateLimitResetCredits'] } else { $null }
    $resetData = if ($resetProperty) { $resetProperty.Value } else { $null }
    $countProperty = if ($resetData) { $resetData.PSObject.Properties['availableCount'] } else { $null }
    $availableCount = if ($countProperty) { [Math]::Max(0, [int]$countProperty.Value) } else { 0 }

    if ($availableCount -le 0) {
        $resetCreditBadge.Visibility = [Windows.Visibility]::Collapsed
        Write-ResetBadgeState 0 0 'hidden'
        return
    }

    $resetCreditCountText.Text = [string]$availableCount
    $creditsProperty = $resetData.PSObject.Properties['credits']
    $earliestCredit = if ($creditsProperty -and $creditsProperty.Value) {
        @($creditsProperty.Value) |
            Where-Object {
                $statusProperty = $_.PSObject.Properties['status']
                $expiryProperty = $_.PSObject.Properties['expiresAt']
                (-not $statusProperty -or [string]$statusProperty.Value -eq 'available') -and
                    $expiryProperty -and [long]$expiryProperty.Value -gt $nowUnix
            } |
            Sort-Object -Property expiresAt |
            Select-Object -First 1
    }

    if ($earliestCredit) {
        $expiryUnix = [long]$earliestCredit.expiresAt
        $expiry = [DateTimeOffset]::FromUnixTimeSeconds($expiryUnix).ToLocalTime()
        $secondsRemaining = $expiryUnix - $nowUnix
        $resetCreditBadge.Background = if ($secondsRemaining -le 24 * 60 * 60) {
            Get-UiBrush '#FFE47D76'
        }
        elseif ($secondsRemaining -le 3 * 24 * 60 * 60) {
            Get-UiBrush '#FFF0A84F'
        }
        else {
            Get-UiBrush '#FF6FC68A'
        }
        $resetCreditToolTipText.Text = '可用重置次数 {0} · 最早于 {1} 到期' -f `
            $availableCount, $expiry.ToString('M月d日 HH:mm')
    }
    else {
        $resetCreditBadge.Background = Get-UiBrush '#FFA7ADB3'
        $resetCreditToolTipText.Text = '可用重置次数 {0} · 到期时间未知' -f $availableCount
    }
    $resetCreditBadge.Visibility = [Windows.Visibility]::Visible
    $loggedExpiry = if ($earliestCredit) { [long]$earliestCredit.expiresAt } else { 0 }
    Write-ResetBadgeState $availableCount $loggedExpiry $resetCreditBadge.Background.ToString()
}

function Get-UiBrush([string]$color) {
    [Windows.Media.BrushConverter]::new().ConvertFromString($color)
}

function New-UiGradient([string]$startColor, [string]$endColor) {
    $gradient = [Windows.Media.LinearGradientBrush]::new()
    $gradient.StartPoint = [Windows.Point]::new(1, 0.5)
    $gradient.EndPoint = [Windows.Point]::new(0, 0.5)
    $gradient.GradientStops.Add([Windows.Media.GradientStop]::new(
        [Windows.Media.ColorConverter]::ConvertFromString($startColor), 0
    ))
    $gradient.GradientStops.Add([Windows.Media.GradientStop]::new(
        [Windows.Media.ColorConverter]::ConvertFromString($endColor), 1
    ))
    $gradient
}

function New-DetailText([string]$text, [double]$fontSize, [string]$color, [string]$weight = 'Normal') {
    $label = [Windows.Controls.TextBlock]::new()
    $label.Text = $text
    $label.FontSize = $fontSize
    $label.Foreground = Get-UiBrush $color
    $label.FontWeight = $weight
    $label
}

function Add-LimitDetailCard([Windows.Controls.Panel]$parent, [object]$limitWindow) {
    $remainingPercent = 100.0 - $limitWindow.usedPercent
    $periodLabel = Format-WindowLabel ([int]$limitWindow.windowDurationMins) 0

    $card = [Windows.Controls.Border]::new()
    $card.Background = Get-UiBrush '#FFFFFFFF'
    $card.BorderBrush = Get-UiBrush '#FFE3E3E3'
    $card.BorderThickness = [Windows.Thickness]::new(1)
    $card.CornerRadius = [Windows.CornerRadius]::new(14)
    $card.Padding = [Windows.Thickness]::new(16, 14, 16, 14)
    $card.Margin = [Windows.Thickness]::new(0, 0, 0, 14)

    $content = [Windows.Controls.StackPanel]::new()
    $header = [Windows.Controls.Grid]::new()
    $header.ColumnDefinitions.Add([Windows.Controls.ColumnDefinition]@{ Width = [Windows.GridLength]::new(1, [Windows.GridUnitType]::Star) })
    $header.ColumnDefinitions.Add([Windows.Controls.ColumnDefinition]@{ Width = [Windows.GridLength]::Auto })
    $title = New-DetailText "$periodLabel 使用限额" 14 '#FF202124' 'SemiBold'
    $remaining = New-DetailText ('剩余 {0:0}%' -f $remainingPercent) 13 '#FF6F7378'
    [Windows.Controls.Grid]::SetColumn($remaining, 1)
    $header.Children.Add($title) | Out-Null
    $header.Children.Add($remaining) | Out-Null
    $content.Children.Add($header) | Out-Null

    $resetText = if ($limitWindow.resetsAt -gt 0) {
        $resetAt = [DateTimeOffset]::FromUnixTimeSeconds($limitWindow.resetsAt).ToLocalTime()
        '将于 {0} 重置' -f $resetAt.ToString('M月d日 HH:mm')
    } else { '重置时间未知' }
    $reset = New-DetailText $resetText 12 '#FF777B80'
    $reset.Margin = [Windows.Thickness]::new(0, 4, 0, 12)
    $content.Children.Add($reset) | Out-Null

    $track = [Windows.Controls.Grid]::new()
    $track.Width = 360
    $track.Height = 7
    $track.HorizontalAlignment = 'Left'
    $trackBackground = [Windows.Controls.Border]::new()
    $trackBackground.Background = Get-UiBrush '#FFE5E7EB'
    $trackBackground.CornerRadius = [Windows.CornerRadius]::new(4)
    $fill = [Windows.Controls.Border]::new()
    $fill.Width = 3.6 * $remainingPercent
    $fill.HorizontalAlignment = 'Left'
    $fill.Background = Get-UiBrush '#FF202124'
    $fill.CornerRadius = [Windows.CornerRadius]::new(4)
    $track.Children.Add($trackBackground) | Out-Null
    $track.Children.Add($fill) | Out-Null
    $content.Children.Add($track) | Out-Null

    $card.Child = $content
    $parent.Children.Add($card) | Out-Null
}

function Add-ResetCreditsCard([Windows.Controls.Panel]$parent, [object]$resetData) {
    if (-not $resetData -or [int]$resetData.availableCount -le 0) { return }

    $card = [Windows.Controls.Border]::new()
    $card.Background = Get-UiBrush '#FFFFFFFF'
    $card.BorderBrush = Get-UiBrush '#FFE3E3E3'
    $card.BorderThickness = [Windows.Thickness]::new(1)
    $card.CornerRadius = [Windows.CornerRadius]::new(14)
    $card.Padding = [Windows.Thickness]::new(16, 14, 16, 8)
    $card.Margin = [Windows.Thickness]::new(0, 0, 0, 14)

    $content = [Windows.Controls.StackPanel]::new()
    $header = [Windows.Controls.Grid]::new()
    $header.Margin = [Windows.Thickness]::new(0, 0, 0, 8)
    $header.ColumnDefinitions.Add([Windows.Controls.ColumnDefinition]@{ Width = [Windows.GridLength]::new(1, [Windows.GridUnitType]::Star) })
    $header.ColumnDefinitions.Add([Windows.Controls.ColumnDefinition]@{ Width = [Windows.GridLength]::Auto })
    $title = New-DetailText '使用限额重置' 14 '#FF202124' 'SemiBold'
    $countBadge = [Windows.Controls.Border]::new()
    $countBadge.Background = Get-UiBrush '#FFD9F4E4'
    $countBadge.CornerRadius = [Windows.CornerRadius]::new(12)
    $countBadge.Padding = [Windows.Thickness]::new(10, 3, 10, 3)
    $countBadge.Child = New-DetailText ('可用 {0} 次' -f [int]$resetData.availableCount) 11 '#FF147A42' 'SemiBold'
    [Windows.Controls.Grid]::SetColumn($countBadge, 1)
    $header.Children.Add($title) | Out-Null
    $header.Children.Add($countBadge) | Out-Null
    $content.Children.Add($header) | Out-Null

    $credits = @($resetData.credits)
    if ($credits.Count -eq 0) {
        $summary = New-DetailText ('当前共有 {0} 次可用重置' -f [int]$resetData.availableCount) 12 '#FF6F7378'
        $summary.Margin = [Windows.Thickness]::new(0, 8, 0, 10)
        $content.Children.Add($summary) | Out-Null
    }
    else {
        $creditIndex = 0
        foreach ($credit in $credits) {
            if ($creditIndex -gt 0) {
                $separator = [Windows.Controls.Border]::new()
                $separator.Height = 1
                $separator.Background = Get-UiBrush '#FFE9E9E9'
                $separator.Margin = [Windows.Thickness]::new(0, 2, 0, 2)
                $content.Children.Add($separator) | Out-Null
            }

            $row = [Windows.Controls.Grid]::new()
            $row.Margin = [Windows.Thickness]::new(0, 9, 0, 9)
            $row.ColumnDefinitions.Add([Windows.Controls.ColumnDefinition]@{ Width = [Windows.GridLength]::new(1, [Windows.GridUnitType]::Star) })
            $row.ColumnDefinitions.Add([Windows.Controls.ColumnDefinition]@{ Width = [Windows.GridLength]::Auto })
            $textStack = [Windows.Controls.StackPanel]::new()
            $creditTitle = if ($credit.title) { [string]$credit.title } else { '完全重置' }
            if ($creditTitle.Trim() -ieq 'Full reset') { $creditTitle = '完全重置' }
            $textStack.Children.Add((New-DetailText $creditTitle 12 '#FF202124' 'SemiBold')) | Out-Null
            $expiryText = if ($credit.expiresAt) {
                $expiry = [DateTimeOffset]::FromUnixTimeSeconds([long]$credit.expiresAt).ToLocalTime()
                '将于 {0} 到期' -f $expiry.ToString('M月d日 HH:mm')
            }
            else { '暂无到期时间' }
            $expiryLabel = New-DetailText $expiryText 11 '#FF777B80'
            $expiryLabel.Margin = [Windows.Thickness]::new(0, 4, 0, 0)
            $textStack.Children.Add($expiryLabel) | Out-Null

            $availableBadge = [Windows.Controls.Border]::new()
            $availableBadge.Background = Get-UiBrush '#FF202124'
            $availableBadge.CornerRadius = [Windows.CornerRadius]::new(10)
            $availableBadge.Padding = [Windows.Thickness]::new(11, 5, 11, 5)
            $availableBadge.VerticalAlignment = 'Center'
            $availableBadge.Child = New-DetailText '可用' 11 '#FFFFFFFF' 'SemiBold'
            [Windows.Controls.Grid]::SetColumn($availableBadge, 1)
            $row.Children.Add($textStack) | Out-Null
            $row.Children.Add($availableBadge) | Out-Null
            $content.Children.Add($row) | Out-Null
            $creditIndex++
        }
    }

    $card.Child = $content
    $parent.Children.Add($card) | Out-Null
}

function Get-CreditDisplay($bucket) {
    $display = @{ Available='暂未提供'; Compact=$null }
    $property = $bucket.PSObject.Properties['credits']
    if (-not $property -or -not $property.Value) { return $display }
    $fields = $property.Value.PSObject.Properties
    if ($fields['unlimited'] -and $fields['unlimited'].Value -eq $true) {
        $display.Available = '不限量'
        return $display
    }
    if (-not $fields['balance']) { return $display }
    $raw = ([string]$fields['balance'].Value).Trim()
    $number = 0D
    $culture = [Globalization.CultureInfo]::InvariantCulture
    if ($raw -match '^\d+(?:\.\d+)?$' -and
        [decimal]::TryParse($raw,[Globalization.NumberStyles]::AllowDecimalPoint,$culture,[ref]$number)) {
        $display.Compact = [Math]::Round($number,0,[MidpointRounding]::AwayFromZero).ToString('N0',$culture)
        $display.Available = $display.Compact
    }
    return $display
}

function Get-CodexBucket([object]$data) {
    if (-not $data) { return }
    if ($data.PSObject.Properties['rateLimitsByLimitId'] -and $data.rateLimitsByLimitId) {
        $codexProperty = $data.rateLimitsByLimitId.PSObject.Properties['codex']
        if ($codexProperty -and $codexProperty.Value) { return $codexProperty.Value }
    }
    if ($data.PSObject.Properties['rateLimits']) { return $data.rateLimits }
}

function Get-UsageWindows($bucket) {
    foreach ($name in 'primary', 'secondary') {
        $prop = $bucket.PSObject.Properties[$name]
        if (-not $prop -or -not $prop.Value) { continue }
        $fields = $prop.Value.PSObject.Properties
        if (-not $fields['usedPercent']) { continue }
        $used = $fields['usedPercent'].Value
        # Null must not become 0% used. Match the page's JSON number check.
        if (($used -isnot [int] -and $used -isnot [long] -and $used -isnot [double] -and $used -isnot [decimal]) -or
            -not [double]::IsFinite([double]$used)) { continue }
        $minutes = 0
        $reset = 0L
        if ($fields['windowDurationMins']) { $null = [int]::TryParse([string]$fields['windowDurationMins'].Value, [ref]$minutes) }
        if ($fields['resetsAt']) { $null = [long]::TryParse([string]$fields['resetsAt'].Value, [ref]$reset) }
        if ($reset -lt 0 -or $reset -gt 253402300799L) { $reset = 0L }
        [pscustomobject]@{ usedPercent=[Math]::Clamp([double]$used, 0.0, 100.0); windowDurationMins=$minutes; resetsAt=$reset }
    }
}

function Update-UsageDetails([object]$data) {
    if (-not $script:detailsWindow) { return }
    $codexBucket = Get-CodexBucket $data
    if (-not $codexBucket) { return }
    $body = $script:detailsWindow.FindName('DetailsBody')
    $body.Children.Clear()

    $creditRow = [Windows.Controls.DockPanel]::new()
    $creditRow.Margin = [Windows.Thickness]::new(16, 0, 16, 14)
    $creditRow.Children.Add((New-DetailText '可用额度' 14 '#FF202124' 'SemiBold')) | Out-Null
    $available = New-DetailText (Get-CreditDisplay $codexBucket).Available 14 '#FF202124' 'SemiBold'
    $available.TextAlignment = 'Right'
    $creditRow.Children.Add($available) | Out-Null
    $body.Children.Add($creditRow) | Out-Null

    foreach ($limit in (Get-UsageWindows $codexBucket)) {
        Add-LimitDetailCard $body $limit
    }
    if ($data.PSObject.Properties['rateLimitResetCredits']) {
        Add-ResetCreditsCard $body $data.rateLimitResetCredits
    }

    $note = New-DetailText '只读展示 · 数据每 60 秒自动更新' 10 '#FF9AA0A6'
    $note.HorizontalAlignment = 'Center'
    $note.Margin = [Windows.Thickness]::new(0, 2, 0, 2)
    $body.Children.Add($note) | Out-Null
}

function Show-UsageDetails {
    if (-not $script:lastUsageData) {
        [Windows.MessageBox]::Show('正在读取用量，请稍后再试。', 'Codex 用量') | Out-Null
        Request-UsageRefresh
        return
    }
    if ($script:detailsWindow -and $script:detailsWindow.IsVisible) {
        Update-DetailsWindowPosition
        $script:detailsWindow.Activate() | Out-Null
        return
    }

    [xml]$detailsXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Width="440" Height="540" WindowStyle="None" AllowsTransparency="True"
        Background="Transparent" ResizeMode="NoResize" Topmost="False"
        WindowStartupLocation="Manual" ShowInTaskbar="False">
  <Border Background="#FFF8F8F8" BorderBrush="#FFE1E1E1" BorderThickness="1" CornerRadius="18">
    <Grid>
      <Grid.RowDefinitions>
        <RowDefinition Height="58" />
        <RowDefinition Height="*" />
      </Grid.RowDefinitions>
      <Grid x:Name="DetailsHeader" Margin="18,0,12,0" Background="Transparent">
        <TextBlock Text="使用量" FontSize="20" FontWeight="SemiBold" Foreground="#FF202124"
                   VerticalAlignment="Center" />
        <Button x:Name="DetailsClose" Content="×" Width="32" Height="32"
                HorizontalAlignment="Right" VerticalAlignment="Center" FontSize="20"
                Foreground="#FF4B4F52" Background="Transparent" BorderThickness="0" Cursor="Hand">
        <Button.Template>
          <ControlTemplate TargetType="{x:Type Button}">
            <Border x:Name="CloseButtonBackground" Background="{TemplateBinding Background}"
                    CornerRadius="8" SnapsToDevicePixels="True">
              <ContentPresenter x:Name="CloseButtonContent" HorizontalAlignment="Center"
                                VerticalAlignment="Center" TextElement.Foreground="{TemplateBinding Foreground}" />
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="CloseButtonBackground" Property="Background" Value="#FFE56F6A" />
                <Setter TargetName="CloseButtonContent" Property="TextElement.Foreground" Value="#FFFFFFFF" />
              </Trigger>
              <Trigger Property="IsPressed" Value="True">
                <Setter TargetName="CloseButtonBackground" Property="Background" Value="#FFD85C57" />
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Button.Template>
      </Button>
      </Grid>
      <ScrollViewer Grid.Row="1" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
        <StackPanel x:Name="DetailsBody" Margin="16,4,16,16" />
      </ScrollViewer>
    </Grid>
  </Border>
</Window>
'@
    $detailsReader = [System.Xml.XmlNodeReader]::new($detailsXaml)
    $script:detailsWindow = [Windows.Markup.XamlReader]::Load($detailsReader)
    if ($script:childSource) {
        $owner = [Windows.Interop.WindowInteropHelper]::new($script:detailsWindow)
        $owner.Owner = $script:childParent
    } else {
        $script:detailsWindow.Owner = $window
    }
    $detailsClose = $script:detailsWindow.FindName('DetailsClose')
    $detailsHeader = $script:detailsWindow.FindName('DetailsHeader')
    $detailsClose.Add_Click({ $script:detailsWindow.Close() })
    $detailsHeader.Add_MouseLeftButtonDown({
        param($sender, $mouseEvent)
        if ($mouseEvent.LeftButton -eq [Windows.Input.MouseButtonState]::Pressed) {
            try { $script:detailsWindow.DragMove() } catch { }
        }
    })
    $script:detailsWindow.Add_Deactivated({
        if ($script:detailsWindow -and $script:detailsWindow.IsVisible) {
            $script:detailsWindow.Close()
        }
    })
    $script:detailsWindow.Add_Closed({ $script:detailsWindow = $null })
    Update-UsageDetails $script:lastUsageData
    Update-DetailsWindowPosition
    $script:detailsWindow.Show()
}

function Update-DetailsWindowPosition {
    if (-not $script:detailsWindow) { return }

    $anchor = if ($script:childSource) { $script:childSource.Handle } else { $script:overlayHandle }
    $rect = [CodexWindowFinder+RECT]::new()
    if (-not [CodexWindowFinder]::GetWindowRect($anchor, [ref]$rect)) { return }
    $dpi = [Windows.Media.VisualTreeHelper]::GetDpi($bar)
    $detailWidth = $script:detailsWindow.Width
    $detailHeight = $script:detailsWindow.Height
    $targetLeft = ($rect.Left + $rect.Right) / (2 * $dpi.DpiScaleX) - $detailWidth / 2
    $targetTop = $rect.Bottom / $dpi.DpiScaleY + 8

    $workArea = [CodexWindowFinder+RECT]::new()
    if ([CodexWindowFinder]::GetMonitorWorkArea($anchor, [ref]$workArea)) {
        $workLeft = $workArea.Left / $dpi.DpiScaleX
        $workTop = $workArea.Top / $dpi.DpiScaleY
        $workRight = $workArea.Right / $dpi.DpiScaleX
        $workBottom = $workArea.Bottom / $dpi.DpiScaleY
        $targetLeft = [Math]::Max($workLeft, [Math]::Min($targetLeft, $workRight - $detailWidth))
        $targetTop = [Math]::Max($workTop, [Math]::Min($targetTop, $workBottom - $detailHeight))
    }

    $script:detailsWindow.Left = $targetLeft
    $script:detailsWindow.Top = $targetTop
}

function Show-Usage([object]$data) {
    $codexBucket = Get-CodexBucket $data
    if (-not $codexBucket) {
        throw '当前账户没有返回 Codex 主额度。'
    }

    $candidateWindows = @(Get-UsageWindows $codexBucket)
    if ($candidateWindows.Count -eq 0) {
        throw '当前账户没有返回可显示的限额窗口。'
    }

    # 多个窗口时显示剩余最少的一项，避免悬浮球给出过于乐观的数字。
    $limitWindow = $candidateWindows[0]
    if ($candidateWindows.Count -gt 1 -and $candidateWindows[1].usedPercent -gt $limitWindow.usedPercent) {
        $limitWindow = $candidateWindows[1]
    }
    $remainingPercent = 100.0 - $limitWindow.usedPercent
    $progressFill.Width = if ($remainingPercent -le 0) { 0 } else { [Math]::Max(4, 2.2 * $remainingPercent) }
    $progressFill.Background = if ($remainingPercent -lt 20) {
        New-UiGradient '#FFF8B6B1' '#FFE47D76'
    }
    elseif ($remainingPercent -lt 50) {
        New-UiGradient '#FFFFD9A1' '#FFF0A84F'
    }
    else {
        New-UiGradient '#FFB7E6C4' '#FF6FC68A'
    }

    $periodLabel = Format-WindowLabel ([int]$limitWindow.windowDurationMins) 0
    $resetLabel = Format-ResetTime ([long]$limitWindow.resetsAt)
    $balance = (Get-CreditDisplay $codexBucket).Compact
    if ($remainingPercent -le 0 -and $null -ne $balance) {
        $periodText.Text = '剩余额度'
        $percentText.Text = $balance
    }
    else {
        $periodText.Text = $periodLabel
        $percentText.Text = ('{0:0}%' -f $remainingPercent)
    }
    $percentText.Foreground = Get-UiBrush '#FF4F5357'
    $resetToolTipText.Text = if ($resetLabel) {
        $resetAt = [DateTimeOffset]::FromUnixTimeSeconds($limitWindow.resetsAt).ToLocalTime()
        "$resetLabel 重置 · $($resetAt.ToString('M月d日 HH:mm'))"
    }
    else { '重置时间未知' }
    Update-ResetCreditBadge $data
    $script:lastUsageData = $data
    $script:hasData = $true
    if ($script:detailsWindow -and $script:detailsWindow.IsVisible) {
        Update-UsageDetails $data
    }
}

function Show-UsageError([string]$message) {
    $periodText.Text = 'Codex'
    $percentText.Text = '!'
    $percentText.Foreground = Get-UiBrush '#FFFFFFFF'
    $progressFill.Width = 220
    $progressFill.Background = New-UiGradient '#FFF8B6B1' '#FFE47D76'
    $resetToolTipText.Text = "$message · 右键可立即刷新"
}

function Start-UsageWatcher {
    if ($script:sharedFeed) { return }
    if ($script:usageJob -and $script:usageJob.State -in @('NotStarted', 'Running')) { return }
    if ([DateTime]::Now -lt $script:nextWatcherRestart) { return }
    if ($script:usageJob) {
        Remove-Job -Job $script:usageJob -Force -ErrorAction SilentlyContinue
    }
    if (-not $script:hasData) { $percentText.Text = '…' }
    $script:usageJob = Start-ThreadJob -ScriptBlock {
        param($scriptPath, $commandQueue, $fallbackSeconds)
        & $scriptPath -CommandQueue $commandQueue -FallbackSeconds $fallbackSeconds
    } -ArgumentList $watcherScript, $script:usageCommands, $RefreshSeconds
}

function Request-UsageRefresh {
    Start-UsageWatcher
    $script:usageCommands.Enqueue('refresh')
}

function Receive-UsageEvents {
    if (-not $script:sharedFeed -and -not $script:usageJob) {
        Start-UsageWatcher
        return
    }

    try {
        if ($script:sharedFeed) {
            $line = $Fallback.Latest
            if (-not $line -or $line -eq $script:lastSharedLine) { return }
            $script:lastSharedLine = $line
            $eventLines = @($line)
        } else {
            if ($script:usageJob.State -eq 'Running' -and $script:usageJob.Output.Count -eq 0) { return }
            $eventLines = @(Receive-Job -Job $script:usageJob -ErrorAction Stop)
        }
        foreach ($eventLine in $eventLines) {
            if (-not $eventLine) { continue }
            $usageEvent = ([string]$eventLine).Trim() | ConvertFrom-Json -Depth 24
            if ($usageEvent.kind -eq 'usage') {
                Show-Usage $usageEvent.data
            }
            elseif ($usageEvent.kind -eq 'error') {
                $message = [string]$usageEvent.message
                if ($message.Length -gt 180) { $message = $message.Substring(0, 177) + '…' }
                if (-not $script:hasData) {
                    Show-UsageError $message
                }
            }
        }
    }
    catch {
        $message = $_.Exception.Message
        if ($message.Length -gt 180) { $message = $message.Substring(0, 177) + '…' }
        if (-not $script:hasData) { Show-UsageError $message }
    }

    if (-not $script:sharedFeed -and $script:usageJob.State -notin @('NotStarted', 'Running')) {
        Remove-Job -Job $script:usageJob -Force -ErrorAction SilentlyContinue
        $script:usageJob = $null
        $script:nextWatcherRestart = [DateTime]::Now.AddSeconds(3)
    }
}

$script:lastOverlayLeft = [double]::NaN
$script:lastOverlayTop = [double]::NaN

function Disconnect-UsageBar {
    if (-not $script:childSource) { return }
    if ($script:detailsWindow) { $script:detailsWindow.Close() }
    $source = $script:childSource
    $script:childSource = $null
    $script:childParent = [IntPtr]::Zero
    $script:childBounds = $null
    # 父窗口退出时 Windows 也可能已经销毁了子窗口。
    if (-not $source.IsDisposed) {
        $source.RootVisual = $null
        $source.Dispose()
    }
}

function Update-EmbeddedBar([IntPtr]$parentHandle) {
    if ($script:childSource -and ($script:childSource.IsDisposed -or
        $script:childParent -ne $parentHandle -or
        [CodexWindowFinder]::GetParent($script:childSource.Handle) -ne $parentHandle)) {
        Disconnect-UsageBar
    }
    # 只在创建和定位本进程的子控件期间匹配父窗口的 DPI 上下文。
    $dpiContext = [CodexWindowFinder]::GetWindowDpiAwarenessContext($parentHandle)
    if ($dpiContext -eq [IntPtr]::Zero) { throw '无法读取 Codex 窗口缩放信息。' }
    $previous = [CodexWindowFinder]::SetThreadDpiAwarenessContext($dpiContext)
    if ($previous -eq [IntPtr]::Zero) { throw '无法匹配 Codex 窗口缩放。' }
    try {
        $bounds = [CodexWindowFinder]::GetBarBounds($parentHandle, $bar.Width, $bar.Height, $TitleBarHeight)
        if (-not $script:childSource) {
            if ($window.IsVisible) { $window.Hide() }
            if ($script:detailsWindow) { $script:detailsWindow.Close() }
            $window.Content = $null
            $options = [Windows.Interop.HwndSourceParameters]::new(
                'GPTBubble.UsageBar', ($bounds.Right - $bounds.Left), ($bounds.Bottom - $bounds.Top))
            $options.ParentWindow = $parentHandle
            $options.WindowStyle = 0x44000000 # WS_CHILD | WS_CLIPSIBLINGS
            $options.ExtendedWindowStyle = 0x08000004 # WS_EX_NOACTIVATE | WS_EX_NOPARENTNOTIFY
            $options.UsesPerPixelTransparency = $true
            $options.PositionX = $bounds.Left
            $options.PositionY = $bounds.Top
            $script:childSource = [Windows.Interop.HwndSource]::new($options)
            $script:childParent = $parentHandle
            if ([CodexWindowFinder]::GetParent($script:childSource.Handle) -ne $parentHandle) {
                throw 'Windows 未建立父子窗口关系。'
            }
            $script:childSource.CompositionTarget.BackgroundColor = [Windows.Media.Colors]::Transparent
            $script:childSource.RootVisual = $bar
        }
        $changed = -not $bounds.Equals($script:childBounds)
        if ($changed -or -not [CodexWindowFinder]::IsWindowVisible($script:childSource.Handle)) {
            if (-not [CodexWindowFinder]::PositionChild($script:childSource.Handle, $bounds)) {
                throw '无法显示内嵌额度条。'
            }
            if ($null -eq $script:childBounds -and
                (Get-Command Write-GPTBubbleLog -CommandType Function -ErrorAction SilentlyContinue)) {
                Write-GPTBubbleLog 'INFO' "额度条已内嵌（父窗口=$parentHandle，子窗口=$($script:childSource.Handle)）"
            }
            $script:childBounds = $bounds
        }
        if ($script:detailsWindow -and $script:detailsWindow.IsVisible) { Update-DetailsWindowPosition }
        return $changed
    }
    finally {
        [CodexWindowFinder]::SetThreadDpiAwarenessContext($previous) | Out-Null
    }
}

function Update-OverlayVisibility {
    $positionChanged = $false
    if ($Fallback) {
        if ($Fallback.Stop -or $Fallback.App.HasExited) { return $false }
        # A prepared bar can consume shared data but cannot create a visible
        # window until the page has confirmed its slot is hidden.
        if ($Fallback['Preparing']) { return $false }
        $codexWindow = [CodexWindowFinder]::FindLargestVisibleWindow($Fallback.App.Id)
    } else {
        $codexWindow = [CodexWindowFinder]::FindLargestVisibleWindow()
    }
    $shouldShow = $codexWindow -ne [IntPtr]::Zero
    if ($script:failedParent -ne $codexWindow) { $script:failedParent = [IntPtr]::Zero }
    if ($shouldShow -and -not $Floating -and $script:failedParent -ne $codexWindow -and
        [CodexWindowFinder]::IsDesktopFrame($codexWindow)) {
        try {
            return Update-EmbeddedBar $codexWindow
        }
        catch {
            $script:failedParent = $codexWindow
            if (Get-Command Write-GPTBubbleLog -CommandType Function -ErrorAction SilentlyContinue) {
                Write-GPTBubbleLog 'WARN' "内嵌失败，回退到浮层。$($_.Exception.Message)"
            }
        }
    }
    Disconnect-UsageBar
    if ($shouldShow) {
        if (-not $window.Content) { $window.Content = $bar }
        if ($script:overlayHandle -eq [IntPtr]::Zero) {
            $script:overlayHandle = [Windows.Interop.WindowInteropHelper]::new($window).EnsureHandle()
            # Keep this small transparent surface independent of GPU resets.
            $source = [Windows.Interop.HwndSource]::FromHwnd($script:overlayHandle)
            $source.CompositionTarget.RenderMode = [Windows.Interop.RenderMode]::SoftwareOnly
        }
        $rect = [CodexWindowFinder+RECT]::new()
        if ([CodexWindowFinder]::GetVisibleWindowRect($codexWindow, [ref]$rect)) {
            $dpi = [Windows.Media.VisualTreeHelper]::GetDpi($window)
            # 新版 Windows 顶部区域包含 36 DIP 菜单和 8 DIP 下方留白。
            # 按整个区域居中；TitleBarHeight 可适配不同版本的布局。
            $targetLeft = (($rect.Left + $rect.Right) / 2 / $dpi.DpiScaleX) - ($window.Width / 2)
            $targetTop = ($rect.Top / $dpi.DpiScaleY) + (($titleBarHeight - $window.Height) / 2)
            if ([double]::IsNaN($script:lastOverlayLeft) -or
                [Math]::Abs($targetLeft - $script:lastOverlayLeft) -gt 0.1 -or
                [Math]::Abs($targetTop - $script:lastOverlayTop) -gt 0.1) {
                $window.Left = $targetLeft
                $window.Top = $targetTop
                $script:lastOverlayLeft = $targetLeft
                $script:lastOverlayTop = $targetTop
                $positionChanged = $true
            }
        }
        if (-not $window.IsVisible) {
            $window.Show()
            $positionChanged = $true
        }
        if ($positionChanged -and $script:detailsWindow -and $script:detailsWindow.IsVisible) {
            Update-DetailsWindowPosition
        }
        # 非置顶窗口始终紧邻 Codex 上方；其他应用进入前台后会自然覆盖两者。
        [CodexWindowFinder]::PlaceWindowAbove($script:overlayHandle, $codexWindow) | Out-Null
    }
    elseif ($window.IsVisible) {
        if ($script:detailsWindow) { $script:detailsWindow.Close() }
        $window.Hide()
        $positionChanged = $true
    }
    return $positionChanged
}

[xml]$contextMenuXaml = @'
<ContextMenu xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
             xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
             Width="184" Background="Transparent" HasDropShadow="False"
             FontFamily="Microsoft YaHei UI" FontSize="12">
  <ContextMenu.Resources>
    <Style TargetType="{x:Type ContextMenu}">
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="{x:Type ContextMenu}">
            <Border Background="#FAF7F7F7" BorderBrush="#FFE1E1E1" BorderThickness="1"
                    CornerRadius="12" Padding="6" SnapsToDevicePixels="True">
              <Border.Effect>
                <DropShadowEffect Color="#000000" BlurRadius="14" ShadowDepth="3" Opacity="0.34" />
              </Border.Effect>
              <ItemsPresenter KeyboardNavigation.DirectionalNavigation="Cycle" />
            </Border>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style TargetType="{x:Type MenuItem}">
      <Setter Property="Foreground" Value="#FF202124" />
      <Setter Property="Background" Value="Transparent" />
      <Setter Property="Padding" Value="11,8" />
      <Setter Property="Cursor" Value="Hand" />
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="{x:Type MenuItem}">
            <Border x:Name="ItemBorder" Background="{TemplateBinding Background}"
                    CornerRadius="8" Padding="{TemplateBinding Padding}">
              <ContentPresenter ContentSource="Header" VerticalAlignment="Center" />
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsHighlighted" Value="True">
                <Setter TargetName="ItemBorder" Property="Background" Value="#FFE9E9E9" />
              </Trigger>
              <Trigger Property="IsPressed" Value="True">
                <Setter TargetName="ItemBorder" Property="Background" Value="#FFDCDCDC" />
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style TargetType="{x:Type Separator}">
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="{x:Type Separator}">
            <Border Height="1" Background="#FFE0E0E0" Margin="10,5" />
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
  </ContextMenu.Resources>
  <MenuItem x:Name="RefreshItem">
    <MenuItem.Header>
      <StackPanel Orientation="Horizontal">
        <TextBlock Text="↻" Width="28" FontSize="17" TextAlignment="Center" VerticalAlignment="Center" />
        <TextBlock Text="刷新用量" VerticalAlignment="Center" />
      </StackPanel>
    </MenuItem.Header>
  </MenuItem>
  <MenuItem x:Name="UsageDetailsItem">
    <MenuItem.Header>
      <StackPanel Orientation="Horizontal">
        <TextBlock Text="▤" Width="28" FontSize="14" TextAlignment="Center" VerticalAlignment="Center" />
        <TextBlock Text="查看用量详情" VerticalAlignment="Center" />
      </StackPanel>
    </MenuItem.Header>
  </MenuItem>
  <Separator />
  <MenuItem x:Name="ExitItem" Foreground="#FFF28B82">
    <MenuItem.Header>
      <StackPanel Orientation="Horizontal">
        <TextBlock Text="×" Width="28" FontSize="17" TextAlignment="Center" VerticalAlignment="Center" />
        <TextBlock Text="退出" VerticalAlignment="Center" />
      </StackPanel>
    </MenuItem.Header>
  </MenuItem>
</ContextMenu>
'@
$contextMenuReader = [System.Xml.XmlNodeReader]::new($contextMenuXaml)
$contextMenu = [Windows.Markup.XamlReader]::Load($contextMenuReader)
$refreshItem = $contextMenu.FindName('RefreshItem')
$usagePageItem = $contextMenu.FindName('UsageDetailsItem')
$exitItem = $contextMenu.FindName('ExitItem')
$refreshItem.Add_Click({ Request-UsageRefresh })
$usagePageItem.Add_Click({ Show-UsageDetails })
$script:userRequestedExit = $false
$exitItem.Add_Click({
    $script:userRequestedExit = $true
    if ($Fallback) { $Fallback.Dismissed = $true }
    $window.Close()
})
$bar.ContextMenu = $contextMenu
$bar.Add_MouseLeftButtonDown({
    param($sender, $eventArgs)
    if ($eventArgs.ClickCount -eq 2) {
        Show-UsageDetails
        $eventArgs.Handled = $true
    }
})

$usageTimer = [Windows.Threading.DispatcherTimer]::new()
$usageTimer.Interval = [TimeSpan]::FromMilliseconds(400)
$script:lastClockTick = [DateTime]::UtcNow
$script:nextBadgeRefresh = [DateTime]::UtcNow
$usageTimer.Add_Tick({
    # The managed fallback runs under its parent's page lease. A standalone
    # legacy bar still yields immediately to either managed display mode.
    $pageLease = $null
    if ($Fallback -and ($Fallback.Stop -or $Fallback.App.HasExited)) {
        $window.Close()
        return
    }
    if (-not $Fallback -and [Threading.Mutex]::TryOpenExisting('Local\GPTBubblePage', [ref]$pageLease)) {
        $pageLease.Dispose()
        $window.Close()
        return
    }
    Receive-UsageEvents
    if ($Fallback) {
        $Fallback.Ready = $script:hasData -and $script:contentRendered -and $window.IsVisible
    }
    $clockNow = [DateTime]::UtcNow
    # 休眠恢复或系统时钟跳变后，下一次 UI tick 立即重算并补读。
    $clockGap = ($clockNow - $script:lastClockTick).TotalSeconds
    $clockResumed = $clockGap -gt 5 -or $clockGap -lt 0
    if ($clockResumed -or $clockNow -ge $script:nextBadgeRefresh) {
        if ($script:lastUsageData) { Update-ResetCreditBadge $script:lastUsageData }
        $script:nextBadgeRefresh = $clockNow.AddSeconds(30)
        if ($clockResumed) { Request-UsageRefresh }
    }
    $script:lastClockTick = $clockNow
})

$positionIdleInterval = [TimeSpan]::FromMilliseconds(120)
$positionFastInterval = [TimeSpan]::FromMilliseconds(16)
$positionSettleTime = [TimeSpan]::FromMilliseconds(300)
$script:isFastPositionTracking = $false
$script:lastPositionChangeAt = [DateTime]::UtcNow
$positionTimer = [Windows.Threading.DispatcherTimer]::new()
$positionTimer.Interval = $positionIdleInterval
$positionTimer.Add_Tick({
    $positionChanged = [bool](Update-OverlayVisibility)
    $now = [DateTime]::UtcNow
    if ($positionChanged) {
        $script:lastPositionChangeAt = $now
        if (-not $script:isFastPositionTracking) {
            $script:isFastPositionTracking = $true
            $positionTimer.Interval = $positionFastInterval
        }
    }
    elseif ($script:isFastPositionTracking -and
        ($now - $script:lastPositionChangeAt) -ge $positionSettleTime) {
        $script:isFastPositionTracking = $false
        $positionTimer.Interval = $positionIdleInterval
    }
})

$window.Add_Closed({
    $usageTimer.Stop()
    $positionTimer.Stop()
    Disconnect-UsageBar
    if ($script:usageJob) {
        $script:usageCommands.Enqueue('stop')
        Stop-Job -Job $script:usageJob -ErrorAction SilentlyContinue
        Remove-Job -Job $script:usageJob -Force -ErrorAction SilentlyContinue
    }
    try { $script:singleInstanceMutex.ReleaseMutex() } catch {}
    $script:singleInstanceMutex.Dispose()
    if ($script:userRequestedExit -and $StopMarkerPath) {
        try {
            $markerDirectory = Split-Path -Parent $StopMarkerPath
            if (-not (Test-Path -LiteralPath $markerDirectory)) {
                New-Item -ItemType Directory -Path $markerDirectory -Force | Out-Null
            }
            $bootTime = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToUniversalTime().Ticks
            $sessionKey = '{0}|{1}' -f ([Diagnostics.Process]::GetCurrentProcess().SessionId), $bootTime
            Set-Content -LiteralPath $StopMarkerPath -Value $sessionKey -Encoding UTF8
        }
        catch { }
    }
    [Windows.Threading.Dispatcher]::CurrentDispatcher.InvokeShutdown()
})

Start-UsageWatcher
$usageTimer.Start()
$positionTimer.Start()
$null = Update-OverlayVisibility
[Windows.Threading.Dispatcher]::Run()
