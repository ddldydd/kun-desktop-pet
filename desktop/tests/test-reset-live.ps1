# 实机验证「重置位置」（Windows 实机，不接 CI）：
#   1) 用**仓库副本**在临时目录里起一只桌宠（设置互不干扰）；
#   2) 把小宠窗口搬到屏幕外（模拟用户说的「完全跑离开了桌面」）；
#   3) 让测试钩子在这个进程里调用**真实的 Reset-PetPosition**（不是复制一份逻辑）；
#   4) 读回窗口矩形，确认它回到了画面中心 / 右下角。
#
# 为什么不用「右键托盘菜单点一下」：托盘菜单是 WinForms 弹窗，坐标/键盘导航极不稳，
# 而且这条测试要验证的是 Reset-PetPosition 的行为，不是菜单能不能点。
# 钩子的做法：临时副本里在 $window.ShowDialog() 之前插一个 DispatcherTimer，
# 到点调用真实的函数 —— 走的仍是产品代码，只是入口换成了定时器。
#
# 用法：
#   powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\test-reset-live.ps1 [center|bottom-right]
[CmdletBinding()]
param([string]$Mode = 'center', [int]$BootMs = 4000)

$ErrorActionPreference = 'Stop'
if ($Mode -ne 'center' -and $Mode -ne 'bottom-right') { throw ('未知模式：' + $Mode) }

$here = $PSScriptRoot
if (-not $here) { $here = Split-Path -Parent $MyInvocation.MyCommand.Path }
$repo = Split-Path -Parent $here
$petPs1 = Join-Path $repo 'kun-pet-desktop.ps1'

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class ResetWin {
    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr p);
    public delegate bool EnumProc(IntPtr h, IntPtr p);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("user32.dll")] public static extern int GetWindowText(IntPtr h, System.Text.StringBuilder s, int n);
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L, T, R, B; }
    public static bool MoveTo(IntPtr h, int x, int y) { return SetWindowPos(h, IntPtr.Zero, x, y, 0, 0, 0x0001 | 0x0004 | 0x0010); }
}
'@

$script:fail = 0
$script:pass = 0
function Check([string]$name, $actual, $expected) {
    $a = [string]$actual; $e = [string]$expected
    if ($a -eq $e) { $script:pass++; Write-Host ("  [ok]   " + $name) -ForegroundColor Green }
    else { $script:fail++; Write-Host ("  [FAIL] {0}  期望={1} 实际={2}" -f $name, $e, $a) -ForegroundColor Red }
}
function CheckNear([string]$name, [double]$actual, [double]$expected, [double]$tol = 3.0) {
    $d = [math]::Abs($actual - $expected)
    if ($d -le $tol) { $script:pass++; Write-Host ("  [ok]   {0} = {1}（期望 {2}）" -f $name, $actual, $expected) -ForegroundColor Green }
    else { $script:fail++; Write-Host ("  [FAIL] {0}  期望={1} 实际={2}（差 {3}）" -f $name, $expected, $actual, $d) -ForegroundColor Red }
}

# ---- 1. 准备临时 cwd（桌宠的工作目录：设置/日志都写在这里）----
$cwd = Join-Path ([IO.Path]::GetTempPath()) ('kun-reset-test-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
New-Item -ItemType Directory -Force -Path $cwd | Out-Null
foreach ($mod in @('kun-pet-wander.ps1', 'kun-pet-ui.ps1', 'kun-pet-update.ps1', 'kun-pet-pi-source.ps1',
                   'version.json', 'ensure-pet-shortcut.ps1', 'make-shortcut.ps1')) {
    $srcMod = Join-Path $repo $mod
    if (Test-Path -LiteralPath $srcMod) { Copy-Item -LiteralPath $srcMod -Destination (Join-Path $cwd $mod) -Force }
}

# ---- 2. 生成带测试钩子的副本 ----
$body = [IO.File]::ReadAllText($petPs1, [Text.Encoding]::UTF8)
# 本用例只测「重置位置」本身：先关掉独立运行的 150ms 自动边界护栏（由
# test-bounds-live.ps1 专门测），否则窗口刚被搬到屏外就被护栏拉回，测不到重置把
# 它从屏外叫回来的过程。产品文件不修改，只改本进程使用的临时副本。
$body = $body.Replace('[void](Protect-PetWindowPosition)', '$null')
$body = $body.Replace('$script:boundsGuardTimer.Start()', '# bounds guard disabled by reset test')
$anchor = '$null = $window.ShowDialog()'
if ($body.IndexOf($anchor) -lt 0) { throw '找不到 $window.ShowDialog() 锚点，脚本结构可能变了' }
$hook = @"
# ---- TEST HOOK（仅测试副本里有；由 tests/test-reset-live.ps1 注入）----
`$__resetHookTimer = New-Object System.Windows.Threading.DispatcherTimer
`$__resetHookTimer.Interval = [TimeSpan]::FromMilliseconds($BootMs)
`$__resetHookTimer.Add_Tick({
    try {
        `$__resetHookTimer.Stop()
        Write-Log 'TEST-HOOK: reset start'
        Reset-PetPosition '$Mode'
        Write-Log 'TEST-HOOK: reset done'
    } catch { Write-Log ('TEST-HOOK failed: ' + `$_.Exception.Message) }
})
`$__resetHookTimer.Start()

"@
$body = $body.Replace($anchor, $hook + $anchor)
# 单实例互斥体必须换成测试专用的：否则用户正在用的那只桌宠占着
# `Local\KunPetDesktopPet`，临时副本一起来就 'already running; exit'，
# 窗口根本不会出现（更糟：会找到并挪动**用户那只**真桌宠）。
$mutexOld = "'Local\KunPetDesktopPet'"
$mutexNew = "'Local\KunPetDesktopPetResetTest'"
if ($body.IndexOf($mutexOld) -lt 0) { throw '找不到单实例互斥体名字，脚本结构可能变了' }
$body = $body.Replace($mutexOld, $mutexNew)
[IO.File]::WriteAllText((Join-Path $cwd 'kun-pet-desktop.ps1'), $body, (New-Object Text.UTF8Encoding($true)))

# ---- 3. 备份桌面快捷方式：桌宠启动会「确保快捷方式」，临时 cwd 会把 .lnk 指向临时目录 ----
$desktop = [Environment]::GetFolderPath('Desktop')
$lnkBackup = @{}
foreach ($n in @('启动桌宠.lnk', '坤桌宠.lnk')) {
    $p = Join-Path $desktop $n
    if (Test-Path -LiteralPath $p) { $lnkBackup[$p] = [IO.File]::ReadAllBytes($p) }
}

function Find-PetWindow {
    # 只认「这次启动的那个进程」的窗口：同名标题的窗口可能还有用户正在用的那只真桌宠
    $script:foundWnd = [IntPtr]::Zero
    [ResetWin]::EnumWindows({ param($h, $p)
        if (-not [ResetWin]::IsWindowVisible($h)) { return $true }
        $wpid = [uint32]0
        [ResetWin]::GetWindowThreadProcessId($h, [ref]$wpid) | Out-Null
        if ($script:wantPid -gt 0 -and [int]$wpid -ne [int]$script:wantPid) { return $true }
        $sb = New-Object System.Text.StringBuilder 256
        [ResetWin]::GetWindowText($h, $sb, 256) | Out-Null
        if ($sb.ToString() -eq 'Kun Pet') { $script:foundWnd = $h; return $false }
        return $true
    }, [IntPtr]::Zero) | Out-Null
    return $script:foundWnd
}
function Get-Rect($h) {
    $r = New-Object ResetWin+RECT
    [ResetWin]::GetWindowRect($h, [ref]$r) | Out-Null
    return $r
}

$proc = $null
$hwnd = [IntPtr]::Zero
try {
    Write-Host ('启动桌宠（临时目录）：' + $cwd)
    $petEsc = (Join-Path $cwd 'kun-pet-desktop.ps1')
    $innerCmd = "Set-Location -LiteralPath '" + $cwd + "'; `$cwd='" + $cwd +
                "'; `$c=[IO.File]::ReadAllText('" + $petEsc + "',[Text.Encoding]::UTF8); & ([ScriptBlock]::Create(`$c))"
    $proc = Start-Process -FilePath 'powershell.exe' `
        -ArgumentList @('-NoProfile', '-STA', '-ExecutionPolicy', 'Bypass', '-Command', $innerCmd) `
        -WindowStyle Hidden -PassThru
    $script:wantPid = [int]$proc.Id

    $deadline = (Get-Date).AddSeconds(30)
    while ((Get-Date) -lt $deadline -and $hwnd -eq [IntPtr]::Zero) {
        Start-Sleep -Milliseconds 250
        $hwnd = Find-PetWindow
    }
    if ($hwnd -eq [IntPtr]::Zero) { throw '30 秒内没找到桌宠窗口（Kun Pet）' }
    Write-Host ('找到窗口：hwnd=' + $hwnd)

    # ---- 4. 搬到屏幕外：模拟「完全跑离开了桌面」 ----
    $r0 = Get-Rect $hwnd
    $w = [double]($r0.R - $r0.L)
    $h = [double]($r0.B - $r0.T)
    Write-Host ('窗口尺寸：' + $w + 'x' + $h + '，搬到屏幕外 (60000, 60000)')
    [void][ResetWin]::MoveTo($hwnd, 60000, 60000)
    Start-Sleep -Milliseconds 300
    $rOff = Get-Rect $hwnd
    # Windows 会把窗口坐标夹在 32767 以内，所以「跑丢」的判据是「远超任何屏幕」
    Check ('已跑丢：Left=' + $rOff.L) ($rOff.L -ge 20000) $true

    # ---- 5. 等钩子调用真实的 Reset-PetPosition ----
    Write-Host ('等待测试钩子（' + $BootMs + 'ms 后调用 Reset-PetPosition ' + $Mode + '）…')
    Start-Sleep -Milliseconds ($BootMs + 2500)

    $wa = [System.Windows.Forms.Screen]::FromPoint([System.Windows.Forms.Cursor]::Position).WorkingArea
    $r1 = Get-Rect $hwnd
    Write-Host ''
    Write-Host ('模式=' + $Mode + ' 工作区=' + $wa.Left + ',' + $wa.Top + ' ' + $wa.Width + 'x' + $wa.Height) -ForegroundColor Cyan

    # 窗口是 SizeToContent：气泡文字一变，尺寸就变，而 SizeChanged 会按「底边 + 水平中心」重锚，
    # 所以**不能**拿移动前量到的尺寸去算期望值。正确做法是读函数自己记下的日志
    # （它用的是落位那一刻的真实尺寸），再核对两件事：
    #   a) 它算出来的矩形确实在「画面中心 / 右下角」；
    #   b) 窗口最终真的停在那个矩形上（锚定语义：水平中心 + 底边不变）。
    $logPath = Join-Path $cwd 'kun-pet-desktop.log'
    $logTxt = ''
    if (Test-Path -LiteralPath $logPath) { $logTxt = [IO.File]::ReadAllText($logPath, [Text.Encoding]::UTF8) }
    Check '日志里有 TEST-HOOK reset done（函数没抛异常）' ($logTxt -like '*TEST-HOOK: reset done*') $true
    Check '日志里有 reset position 记录' ($logTxt -like ('*reset position: mode=' + $Mode + '*')) $true

    $m = [regex]::Match($logTxt, 'reset position: mode=(\S+) px=\((-?\d+),(-?\d+)\) size=(\d+)x(\d+)')
    if (-not $m.Success) { throw '日志里找不到 reset position 的落点记录' }
    $tx = [double]$m.Groups[2].Value
    $ty = [double]$m.Groups[3].Value
    $tw = [double]$m.Groups[4].Value
    $th = [double]$m.Groups[5].Value
    Write-Host ('函数落点：(' + $tx + ',' + $ty + ') 尺寸 ' + $tw + 'x' + $th)

    $waCx = [double]$wa.Left + ([double]$wa.Width / 2.0)
    $waCy = [double]$wa.Top + ([double]$wa.Height / 2.0)
    if ($Mode -eq 'bottom-right') {
        CheckNear '落点矩形右边 = 工作区右边 - 24' ($tx + $tw) ([double]$wa.Right - 24.0)
        CheckNear '落点矩形底边 = 工作区底边 - 24' ($ty + $th) ([double]$wa.Bottom - 24.0)
        CheckNear '窗口最终右边（锚定后）' ([double]$r1.R) ($tx + $tw)
        CheckNear '窗口最终底边（锚定后）' ([double]$r1.B) ($ty + $th)
    } else {
        CheckNear '落点矩形中心 X = 工作区中心 X' ($tx + ($tw / 2.0)) $waCx
        CheckNear '落点矩形中心 Y = 工作区中心 Y' ($ty + ($th / 2.0)) $waCy
        CheckNear '窗口最终中心 X（锚定后）' (([double]$r1.L + [double]$r1.R) / 2.0) $waCx
        # 锚定保持底边：底边 = 落点底边 = 中心 Y + 半个落位高度
        CheckNear '窗口最终底边（锚定后）' ([double]$r1.B) ($ty + $th)
    }

    # 落位后必须整只落在工作区内（否则还是「在屏幕外」）
    Check 'Left 落在工作区内' ($r1.L -ge ($wa.Left - 3)) $true
    Check 'Top 落在工作区内' ($r1.T -ge ($wa.Top - 3)) $true
    Check 'Right 不越过工作区右边' ($r1.R -le ($wa.Right + 3)) $true
    Check 'Bottom 不越过工作区底边' ($r1.B -le ($wa.Bottom + 3)) $true
} finally {
    try { if ($proc -and -not $proc.HasExited) { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue } } catch { }
    Start-Sleep -Milliseconds 400
    # 恢复桌面快捷方式（临时 cwd 期间可能被「确保快捷方式」改写）
    foreach ($k in $lnkBackup.Keys) {
        try { [IO.File]::WriteAllBytes($k, $lnkBackup[$k]) } catch { }
    }
    try { Remove-Item -LiteralPath $cwd -Recurse -Force -ErrorAction SilentlyContinue } catch { }
}

Write-Host ''
if ($script:fail -eq 0) { Write-Host ('全部通过：{0} 项' -f $script:pass) -ForegroundColor Green; exit 0 }
else { Write-Host ('失败 {0} 项 / 通过 {1} 项' -f $script:fail, $script:pass) -ForegroundColor Red; exit 1 }
