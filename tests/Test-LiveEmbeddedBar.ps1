# 只读验证既有 Codex 和 GPTBubble 实例，不启动程序、不模拟输入。
[CmdletBinding()]
param([int]$WaitSeconds = 10, [switch]$Floating, [switch]$CheckPaint)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = Split-Path -Parent $PSScriptRoot
$scriptText = Get-Content -LiteralPath (Join-Path $root 'CodexUsageOverlay.ps1') -Raw -Encoding utf8
$native = [regex]::Match($scriptText, "(?s)Add-Type -TypeDefinition @'(.+?)'@")
Add-Type -TypeDefinition $native.Groups[1].Value
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class BarProbe
{
    [DllImport("user32.dll", CharSet=CharSet.Unicode)]
    public static extern IntPtr FindWindowEx(IntPtr parent, IntPtr after, string cls, string title);
    [DllImport("user32.dll")]
    public static extern uint GetWindowThreadProcessId(IntPtr window, out uint pid);
    [DllImport("user32.dll")]
    public static extern int GetWindowLongW(IntPtr window, int index);

    [StructLayout(LayoutKind.Sequential)]
    struct Point { public int X, Y; }
    [DllImport("user32.dll")] static extern IntPtr WindowFromPoint(Point point);
    [DllImport("user32.dll")] static extern IntPtr GetDC(IntPtr window);
    [DllImport("user32.dll")] static extern int ReleaseDC(IntPtr window, IntPtr dc);
    [DllImport("gdi32.dll")] static extern uint GetPixel(IntPtr dc, int x, int y);

    // Opt-in. Sample only the middle of the verified bar, away from text.
    // Skip covered points and return counts only. No background polling.
    public static int PaintMatches(IntPtr bar, int x, int y, int w, int h, out int samples)
    {
        samples = 0;
        int matches = 0;
        var dc = GetDC(IntPtr.Zero);
        if (dc == IntPtr.Zero) return 0;
        try {
            for (int i = 20; i <= 68; i += 6) {
                foreach (int j in new[] {25, 75}) {
                    var p = new Point { X = x + i*w/100, Y = y + j*h/100 };
                    if (WindowFromPoint(p) != bar) continue;
                    uint c = GetPixel(dc, p.X, p.Y);
                    if (c == 0xffffffff) continue;
                    samples++;
                    int r = (int)(c & 255), g = (int)((c >> 8) & 255), b = (int)((c >> 16) & 255);
                    bool track = Math.Abs(r-227) <= 5 && Math.Abs(g-229) <= 5 && Math.Abs(b-231) <= 5;
                    bool fill = (g > r+18 && g > b+12) || (r > g+18 && r > b+18);
                    if (track || fill) matches++;
                }
            }
            return matches;
        } finally { ReleaseDC(IntPtr.Zero, dc); }
    }
}
'@

$deadline = [DateTime]::UtcNow.AddSeconds($WaitSeconds)
do {
    $frame = [CodexWindowFinder]::FindLargestVisibleWindow()
    if ($frame -ne [IntPtr]::Zero) {
        $parent = if ($Floating) { [IntPtr]::Zero } else { $frame }
        $bar = [BarProbe]::FindWindowEx($parent, [IntPtr]::Zero, [NullString]::Value, 'GPTBubble.UsageBar')
        if ($bar -ne [IntPtr]::Zero -and [CodexWindowFinder]::IsWindowVisible($bar)) { break }
    }
    Start-Sleep -Milliseconds 300
} while ([DateTime]::UtcNow -lt $deadline)
if ($frame -eq [IntPtr]::Zero) { throw '没有可见的 Codex 窗口' }
if ($bar -eq [IntPtr]::Zero -or -not [CodexWindowFinder]::IsWindowVisible($bar)) {
    throw "Codex 窗口 $frame 未找到指定模式的 GPTBubble"
}
$other = if ($Floating) { $frame } else { [IntPtr]::Zero }
if ([BarProbe]::FindWindowEx($parent, $bar, [NullString]::Value, 'GPTBubble.UsageBar') -ne [IntPtr]::Zero -or
    [BarProbe]::FindWindowEx($other, [IntPtr]::Zero, [NullString]::Value, 'GPTBubble.UsageBar') -ne [IntPtr]::Zero) { throw '存在重复额度条' }
$isChild = [bool]([BarProbe]::GetWindowLongW($bar, -16) -band 0x40000000)
if ($Floating) {
    if ($isChild -or ([BarProbe]::GetWindowLongW($bar, -20) -band 8)) { throw '浮层不应是子控件或全局置顶' }
    $mode = 'floating'
    $baseHeight = 28
} else {
    if (-not $isChild -or [CodexWindowFinder]::GetParent($bar) -ne $frame) { throw '未使用 WS_CHILD' }
    $mode = 'WS_CHILD'
    $baseHeight = 26
}
$appId = $barId = 0u
$null = [BarProbe]::GetWindowThreadProcessId($frame, [ref]$appId)
$null = [BarProbe]::GetWindowThreadProcessId($bar, [ref]$barId)
$runner = Get-CimInstance Win32_Process -Filter "ProcessId=$barId"
if (-not $runner.CommandLine.Contains($root, [StringComparison]::OrdinalIgnoreCase)) {
    throw '运行中的状态条来自另一个目录'
}
$previous = [CodexWindowFinder]::SetThreadDpiAwarenessContext(
    [CodexWindowFinder]::GetWindowDpiAwarenessContext($frame))
try {
    $a = [CodexWindowFinder+RECT]::new()
    $b = [CodexWindowFinder+RECT]::new()
    if (-not [CodexWindowFinder]::GetVisibleWindowRect($frame, [ref]$a) -or
        -not [CodexWindowFinder]::GetWindowRect($bar, [ref]$b)) { throw '窗口不可用' }
    $width = $b.Right - $b.Left
    $height = $b.Bottom - $b.Top
    $centerError = [Math]::Abs($a.Left + $a.Right - $b.Left - $b.Right) / 2
    $verticalError = [Math]::Abs(($b.Top + $b.Bottom) / 2 - $a.Top - 22 * $width / 224)
    if ($width -le 0 -or [Math]::Abs($height - $baseHeight * $width / 224) -gt 1 -or
        $centerError -gt 1 -or $verticalError -gt 1) { throw '额度条尺寸或位置异常' }
    $app = Get-Process -Id $appId
    Write-Output "PASS: $($app.Name) PID=$appId HWND=$frame, GPTBubble PID=$barId HWND=$bar, one visible $mode, ${width}x${height}px, center error $centerError px"
    if ($CheckPaint) {
        $samples = 0
        $painted = [BarProbe]::PaintMatches($bar,$b.Left,$b.Top,$width,$height,[ref]$samples)
        if ($samples -lt 12) { throw '额度条被遮挡或无法取色，不能确认绘制结果' }
        if ($painted -lt $samples * 0.75) { throw "窗口存在，但进度色和底槽仅匹配 $painted/$samples 个点" }
        Write-Output "PASS: fill or track rendered at $painted/$samples points"
    }
}
finally {
    [CodexWindowFinder]::SetThreadDpiAwarenessContext($previous) | Out-Null
}

# 仅检查本项目额度条的可访问性树，不读取会话，也不打印实际额度。
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
$element = [Windows.Automation.AutomationElement]::FromHandle($bar)
if ($element.Current.ProcessId -ne $barId) { throw '额度条已切换窗口，请重试' }
do {
    $values = @{}
    $nodes = $element.FindAll([Windows.Automation.TreeScope]::Descendants,
        [Windows.Automation.Condition]::TrueCondition)
    foreach ($node in $nodes) {
        $info = $node.Current
        if ($info.ProcessId -eq $barId -and -not $info.IsOffscreen -and $info.BoundingRectangle.Width -gt 0) {
            $values[$info.AutomationId] = $info.Name
        }
    }
    if ($values['PeriodText'] -match '^(每周|每\d+(天|小时|分钟)|剩余额度|限额 \d+)$' -and
        $values['PercentText'] -match '^[\d,]+%?$') {
        Write-Output "PASS: quota labels visible, reset badge visible=$($values.ContainsKey('ResetCreditCountText'))"
        return
    }
    Start-Sleep -Milliseconds 300
} while ([DateTime]::UtcNow -lt $deadline)
throw '额度条已挂载，但未读到有效的周期和数值'
