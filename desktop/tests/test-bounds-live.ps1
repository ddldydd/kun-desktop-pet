# 实机验证「宠物绝不跑出桌面」的运行时硬约束（Windows，隔离临时进程，不碰用户正在用的实例）：
#   1) 连续重叠触发 16 次 drop 入场动画（复现旧版 Window.Top 被越推越高的真实事故）；
#   2) 风暴全程高频采样真实 HWND 矩形，任何一帧都不许越过工作区；
#   3) 换到 300% 大小（SizeToContent 改尺寸），窗口仍完整在桌面内；
#   4) 从外部把窗口分别搬到上/右/下/左四个方向之外，150ms 护栏必须自动拉回。
#
# 用法：
#   powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\test-bounds-live.ps1
[CmdletBinding()]
param([int]$BootMs = 3500)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class BoundsWin {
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
function CheckTrue([string]$name, $cond) { Check $name $(if ($cond) { 'True' } else { 'False' }) 'True' }
function Get-Inside([BoundsWin+RECT]$r, $wa) {
    return ($r.L -ge $wa.Left -and $r.T -ge $wa.Top -and $r.R -le $wa.Right -and $r.B -le $wa.Bottom)
}
function Format-Rect([BoundsWin+RECT]$r) { return ("({0},{1})-({2},{3}) {4}x{5}" -f $r.L, $r.T, $r.R, $r.B, ($r.R - $r.L), ($r.B - $r.T)) }

$here = $PSScriptRoot
if (-not $here) { $here = Split-Path -Parent $MyInvocation.MyCommand.Path }
$repo = Split-Path -Parent $here
$petPs1 = Join-Path $repo 'kun-pet-desktop.ps1'

# ---- 1. 隔离工作目录 ----
$cwd = Join-Path ([IO.Path]::GetTempPath()) ('kun-bounds-test-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
New-Item -ItemType Directory -Force -Path $cwd | Out-Null
foreach ($mod in @('kun-pet-wander.ps1', 'kun-pet-ui.ps1', 'kun-pet-update.ps1', 'kun-pet-pi-source.ps1',
                   'version.json', 'ensure-pet-shortcut.ps1', 'make-shortcut.ps1')) {
    $srcMod = Join-Path $repo $mod
    if (Test-Path -LiteralPath $srcMod) { Copy-Item -LiteralPath $srcMod -Destination (Join-Path $cwd $mod) -Force }
}

# ---- 2. 临时副本：唯一互斥体 + 仅用于驱动真实函数的定时钩子 ----
$body = [IO.File]::ReadAllText($petPs1, [Text.Encoding]::UTF8)
$mutexOld = "'Local\KunPetDesktopPet'"
$mutexNew = "'Local\KunPetDesktopPetBoundsTest'"
if ($body.IndexOf($mutexOld) -lt 0) { throw '找不到单实例互斥体名字，脚本结构可能变了' }
$body = $body.Replace($mutexOld, $mutexNew)
$anchor = '$null = $window.ShowDialog()'
if ($body.IndexOf($anchor) -lt 0) { throw '找不到 $window.ShowDialog() 锚点' }
$hook = @"
# ---- TEST HOOK（仅临时副本；调用产品里真实的 Play-DesktopEnterAnimation / Set-Scale）----
`$script:__boundsN = 0
`$__boundsHook = New-Object System.Windows.Threading.DispatcherTimer
`$__boundsHook.Interval = [TimeSpan]::FromMilliseconds(90)
`$__boundsHook.Add_Tick({
    try {
        `$script:__boundsN++
        if (`$script:__boundsN -le 16) {
            if (`$script:__boundsN -eq 1) { Write-Log 'TEST-BOUNDS: storm start' }
            `$state.vdEnterAnim = 'drop'
            Play-DesktopEnterAnimation
        } else {
            `$__boundsHook.Stop()
            Set-Scale 3.0 `$false
            Write-Log 'TEST-BOUNDS: storm done'
        }
    } catch { Write-Log ('TEST-BOUNDS HOOK failed: ' + `$_.Exception.Message) }
})
`$__boundsTimer = New-Object System.Windows.Threading.DispatcherTimer
`$__boundsTimer.Interval = [TimeSpan]::FromMilliseconds($BootMs)
`$__boundsTimer.Add_Tick({
    `$__boundsTimer.Stop()
    Write-Log 'TEST-BOUNDS: hook armed'
    `$__boundsHook.Start()
})
`$__boundsTimer.Start()

"@
$body = $body.Replace($anchor, $hook + $anchor)
[IO.File]::WriteAllText((Join-Path $cwd 'kun-pet-desktop.ps1'), $body, (New-Object Text.UTF8Encoding($true)))

# 启动会顺手补桌面快捷方式；测试结束后恢复。
$desktop = [Environment]::GetFolderPath('Desktop')
$lnkBackup = @{}
foreach ($n in @('启动桌宠.lnk', '坤桌宠.lnk')) {
    $p = Join-Path $desktop $n
    if (Test-Path -LiteralPath $p) { $lnkBackup[$p] = [IO.File]::ReadAllBytes($p) }
}

function Find-PetWindow([int]$wantPid) {
    $script:foundWnd = [IntPtr]::Zero
    [BoundsWin]::EnumWindows({ param($h, $p)
        if (-not [BoundsWin]::IsWindowVisible($h)) { return $true }
        $wpid = [uint32]0
        [BoundsWin]::GetWindowThreadProcessId($h, [ref]$wpid) | Out-Null
        if ([int]$wpid -ne $wantPid) { return $true }
        $sb = New-Object System.Text.StringBuilder 256
        [BoundsWin]::GetWindowText($h, $sb, 256) | Out-Null
        if ($sb.ToString() -eq 'Kun Pet') { $script:foundWnd = $h; return $false }
        return $true
    }, [IntPtr]::Zero) | Out-Null
    return $script:foundWnd
}
function Get-Rect($h) {
    $r = New-Object BoundsWin+RECT
    [void][BoundsWin]::GetWindowRect($h, [ref]$r)
    return $r
}
function Read-TestLog {
    $lp = Join-Path $cwd 'kun-pet-desktop.log'
    if (-not (Test-Path -LiteralPath $lp)) { return '' }
    try { return [IO.File]::ReadAllText($lp, [Text.Encoding]::UTF8) } catch { return '' }
}

$wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
$proc = $null
$hwnd = [IntPtr]::Zero
try {
    Write-Host ('启动隔离桌宠：' + $cwd)
    $petEsc = Join-Path $cwd 'kun-pet-desktop.ps1'
    $innerCmd = "Set-Location -LiteralPath '" + $cwd + "'; `$cwd='" + $cwd +
                "'; `$c=[IO.File]::ReadAllText('" + $petEsc + "',[Text.Encoding]::UTF8); & ([ScriptBlock]::Create(`$c))"
    $proc = Start-Process -FilePath 'powershell.exe' `
        -ArgumentList @('-NoProfile', '-STA', '-ExecutionPolicy', 'Bypass', '-Command', $innerCmd) `
        -WindowStyle Hidden -PassThru
    $deadline = (Get-Date).AddSeconds(30)
    while ((Get-Date) -lt $deadline -and $hwnd -eq [IntPtr]::Zero) {
        Start-Sleep -Milliseconds 250
        $hwnd = Find-PetWindow ([int]$proc.Id)
    }
    if ($hwnd -eq [IntPtr]::Zero) { throw '30 秒内没找到桌宠窗口（Kun Pet）' }
    Write-Host ('找到窗口：hwnd=' + $hwnd + '；工作区=' + $wa.Left + ',' + $wa.Top + ' ' + $wa.Width + 'x' + $wa.Height)

    # ---- 3. 等钩子启动，再高频观察连续重叠动画 ----
    $deadline = (Get-Date).AddSeconds(15)
    while ((Read-TestLog) -notlike '*TEST-BOUNDS: storm start*' -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 80 }
    CheckTrue '测试钩子的连续动画已开始' ((Read-TestLog) -like '*TEST-BOUNDS: storm start*')

    $outside = 0; $samples = 0; $minTop = 999999; $maxBottom = -999999
    $deadline = (Get-Date).AddSeconds(12)
    while ((Read-TestLog) -notlike '*TEST-BOUNDS: storm done*' -and (Get-Date) -lt $deadline) {
        $r = Get-Rect $hwnd
        $samples++
        if (-not (Get-Inside $r $wa)) { $outside++; Write-Host ('    越界帧：' + (Format-Rect $r)) -ForegroundColor Yellow }
        if ($r.T -lt $minTop) { $minTop = $r.T }
        if ($r.B -gt $maxBottom) { $maxBottom = $r.B }
        Start-Sleep -Milliseconds 45
    }
    CheckTrue '16 次 drop 动画全部触发完毕' ((Read-TestLog) -like '*TEST-BOUNDS: storm done*')
    if ((Read-TestLog) -notlike '*TEST-BOUNDS: storm done*') {
        Write-Host '--- 测试临时实例日志（诊断） ---' -ForegroundColor Yellow
        (Read-TestLog) -split "`r?`n" | Select-Object -Last 24 | ForEach-Object { Write-Host ('    ' + $_) }
    }
    CheckTrue ('连续重叠动画全程都在工作区内（采样 ' + $samples + ' 次）') ($samples -gt 5 -and $outside -eq 0)
    Write-Host ('    采样范围：最高 top=' + $minTop + '，最低 bottom=' + $maxBottom + '；工作区 y=[' + $wa.Top + ',' + $wa.Bottom + ']')

    # 等最后一次动画/缩放完成，核对最终真实矩形。
    Start-Sleep -Milliseconds 1500
    $rFinal = Get-Rect $hwnd
    Write-Host ('    动画 + 300% 大小后：' + (Format-Rect $rFinal))
    CheckTrue '连续动画后整窗仍在工作区内' (Get-Inside $rFinal $wa)
    CheckTrue '事故回归：top 没有被空降动画推到屏幕上方（>= 工作区 top）' ($rFinal.T -ge $wa.Top)
    CheckTrue '300% 缩放后也不越过工作区右边' ($rFinal.R -le $wa.Right)
    CheckTrue '300% 缩放后也不越过工作区底边' ($rFinal.B -le $wa.Bottom)
    CheckTrue '临时副本没有出现 bounds-guard 异常日志' ((Read-TestLog) -notlike '*bounds-guard*Exception*')

    # ---- 4. 外部强挪：四个方向各来一次，护栏必须自动拉回 ----
    $cases = @(
        @{ name = '右边之外'; x = $wa.Right + 350; y = $wa.Top + 80 },
        @{ name = '底边之外'; x = $wa.Left + 80; y = $wa.Bottom + 350 },
        @{ name = '左边之外'; x = $wa.Left - 600; y = $wa.Top + 120 },
        @{ name = '上边之外'; x = $wa.Left + 120; y = $wa.Top - 600 }
    )
    foreach ($c in $cases) {
        $rNow = Get-Rect $hwnd
        [void][BoundsWin]::MoveTo($hwnd, [int]$c.x, [int]$c.y)
        $ok = $false; $last = $null
        $deadline = (Get-Date).AddMilliseconds(1800)
        while ((Get-Date) -lt $deadline) {
            Start-Sleep -Milliseconds 80
            $last = Get-Rect $hwnd
            if (Get-Inside $last $wa) { $ok = $true; break }
        }
        CheckTrue ('外部挪到' + $c.name + ' → 自动拉回且四边完整在工作区内') $ok
        if (-not $ok) { Write-Host ('    最后矩形：' + (Format-Rect $last)) -ForegroundColor Yellow }
    }
    $logTxt = Read-TestLog
    CheckTrue '日志里有 bounds guard 的自动拉回记录' ($logTxt -like '*bounds guard:*')
    CheckTrue '日志里 showDialog 没报错退出' ($logTxt -like '*UI ready, entering message loop*')
} finally {
    try { if ($proc -and -not $proc.HasExited) { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue } } catch { }
    Start-Sleep -Milliseconds 500
    foreach ($k in $lnkBackup.Keys) { try { [IO.File]::WriteAllBytes($k, $lnkBackup[$k]) } catch { } }
    try { Remove-Item -LiteralPath $cwd -Recurse -Force -ErrorAction SilentlyContinue } catch { }
}

Write-Host ''
if ($script:fail -eq 0) { Write-Host ('全部通过：{0} 项' -f $script:pass) -ForegroundColor Green; exit 0 }
else { Write-Host ('失败 {0} 项 / 通过 {1} 项' -f $script:fail, $script:pass) -ForegroundColor Red; exit 1 }
