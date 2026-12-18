# DPI 换算 + 拖拽落点 + 位置夹紧 自测（纯逻辑，不启动桌宠）。
# 测 kun-pet-wander.ps1 里的 Convert-PxToDip / Get-ClampedPos / Get-DragWindowPos。
#
# 旧拖拽把 PointToScreen 的物理像素直接加到 $window.Left（DIP）上：
#   125% 缩放下鼠标走 150px，窗口会走 150 DIP = 187.5px，比值 1.25，
#   桌宠比鼠标快一截，再叠上 SizeChanged 回拉，观感就是「卡、跟不住」。
# 新公式必须先除以 DPI 再累加，并允许在拖拽时夹紧到虚拟屏内。
#
# 用法：
#   powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\test-position.ps1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$script:fail = 0
$script:pass = 0
function Check([string]$name, $actual, $expected) {
    $a = if ($null -eq $actual) { '<null>' } else { [string]$actual }
    $e = if ($null -eq $expected) { '<null>' } else { [string]$expected }
    if ($a -eq $e) { $script:pass++; Write-Host ("  [ok]   " + $name) -ForegroundColor Green }
    else { $script:fail++; Write-Host ("  [FAIL] {0}  期望={1} 实际={2}" -f $name, $e, $a) -ForegroundColor Red }
}
function CheckTrue([string]$name, $c) { Check $name $(if ($c) { 'True' } else { 'False' }) 'True' }
function CheckNear([string]$name, [double]$actual, [double]$expected) {
    $d = [math]::Abs($actual - $expected)
    if ($d -lt 0.0001) { $script:pass++; Write-Host ("  [ok]   " + $name + " = " + $actual) -ForegroundColor Green }
    else { $script:fail++; Write-Host ("  [FAIL] {0}  期望≈{1} 实际={2}" -f $name, $expected, $actual) -ForegroundColor Red }
}

$here = $PSScriptRoot
if (-not $here) { $here = Split-Path -Parent $MyInvocation.MyCommand.Path }
. (Join-Path (Split-Path -Parent $here) 'kun-pet-wander.ps1')

Write-Host ""
Write-Host "=== 1. 物理像素位移 → DIP 位移（Convert-PxToDip）===" -ForegroundColor Cyan
CheckNear '100% 缩放：120px → 120 DIP' (Convert-PxToDip 120.0 1.0) 120.0
CheckNear '125% 缩放：150px → 120 DIP' (Convert-PxToDip 150.0 1.25) 120.0
CheckNear '150% 缩放：180px → 120 DIP' (Convert-PxToDip 180.0 1.5) 120.0
CheckNear '200% 缩放：240px → 120 DIP' (Convert-PxToDip 240.0 2.0) 120.0
CheckNear '负方向同样换算：-150px@1.25 → -120 DIP' (Convert-PxToDip -150.0 1.25) -120.0
CheckNear 'scale<=0 异常输入 → 按 1:1 原样返回（不除零）' (Convert-PxToDip 50.0 0.0) 50.0
CheckNear 'scale<0 同样退回 1:1' (Convert-PxToDip 50.0 -1.0) 50.0

Write-Host ""
Write-Host "=== 2. 完整夹紧（keepPx<=0）：窗口整个落在虚拟屏内 ===" -ForegroundColor Cyan
$vs = @{ Left = -1920.0; Top = 0.0; Right = 1920.0; Bottom = 1080.0 }
$winW = 272.0; $winH = 145.0

$c = Get-ClampedPos $vs $winW $winH -1500.0 400.0 0.0
CheckTrue '副屏（负坐标）位置不被误判非法 → 保持不变 x' ($c.x -eq -1500.0)
CheckTrue '副屏 y 保持不变' ($c.y -eq 400.0)

$c = Get-ClampedPos $vs $winW $winH 500.0 300.0 0.0
CheckTrue '主屏位置保持不变 x' ($c.x -eq 500.0)
CheckTrue '主屏位置保持不变 y' ($c.y -eq 300.0)

$c = Get-ClampedPos $vs $winW $winH 99999.0 99999.0 0.0
CheckNear '右下越界 → 夹到 Right - winW' $c.x (1920.0 - 272.0)
CheckNear '下越界 → 夹到 Bottom - winH' $c.y (1080.0 - 145.0)

$c = Get-ClampedPos $vs $winW $winH -99999.0 -99999.0 0.0
CheckNear '左上越界 → 夹到 Left=-1920' $c.x -1920.0
CheckNear '上越界 → 夹到 Top=0' $c.y 0.0

Write-Host ""
Write-Host "=== 3. 换分辨率：屏幕变小后旧位置被夹回 ===" -ForegroundColor Cyan
$vsSmall = @{ Left = 0.0; Top = 0.0; Right = 1280.0; Bottom = 800.0 }
$c = Get-ClampedPos $vsSmall $winW $winH 1500.0 900.0 0.0
CheckNear 'x=1500 超出新屏 → 夹到 1280-272' $c.x (1280.0 - 272.0)
CheckNear 'y=900 超出新屏 → 夹到 800-145' $c.y (800.0 - 145.0)

Write-Host ""
Write-Host "=== 4. 窗口比屏还大 → 退化为贴左上角（不产生 NaN/越界）===" -ForegroundColor Cyan
$tiny = @{ Left = 0.0; Top = 0.0; Right = 100.0; Bottom = 80.0 }
$c = Get-ClampedPos $tiny 400.0 300.0 50.0 50.0 0.0
CheckNear '窗口过大 → x 贴 Left' $c.x 0.0
CheckNear '窗口过大 → y 贴 Top' $c.y 0.0

Write-Host ""
Write-Host "=== 5. 部分可见夹紧（keepPx>0，拖拽实时夹紧用）===" -ForegroundColor Cyan
$vs2 = @{ Left = 0.0; Top = 0.0; Right = 1920.0; Bottom = 1080.0 }
$c = Get-ClampedPos $vs2 $winW $winH 500.0 400.0 40.0
CheckTrue '界内点不受影响 x' ($c.x -eq 500.0)
CheckTrue '界内点不受影响 y' ($c.y -eq 400.0)

$c = Get-ClampedPos $vs2 $winW $winH 99999.0 400.0 40.0
CheckNear '右缘外甩飞 → 夹到 Right-40（保留贴边手感 + 40px 可见）' $c.x (1920.0 - 40.0)

$c = Get-ClampedPos $vs2 $winW $winH -99999.0 400.0 40.0
CheckNear '左缘外甩飞 → 夹到 Left-winW+40' $c.x (0.0 - 272.0 + 40.0)

$c = Get-ClampedPos $vs2 $winW $winH 500.0 -99999.0 40.0
CheckNear '上缘外甩飞 → 夹到 Top-winH+40' $c.y (0.0 - 145.0 + 40.0)

$c = Get-ClampedPos $vs2 $winW $winH 500.0 99999.0 40.0
CheckNear '下缘外甩飞 → 夹到 Bottom-40' $c.y (1080.0 - 40.0)

Write-Host ""
Write-Host "=== 6. keepPx 负数 → 视为完整夹紧（容错）===" -ForegroundColor Cyan
$c = Get-ClampedPos $vs2 $winW $winH 99999.0 99999.0 -1.0
CheckNear 'keepPx<0 → 完整夹紧 x' $c.x (1920.0 - 272.0)
CheckNear 'keepPx<0 → 完整夹紧 y' $c.y (1080.0 - 145.0)

Write-Host ""
Write-Host "=== 7. 拖拽落点：像素位移 + DPI → 窗口 DIP（Get-DragWindowPos）===" -ForegroundColor Cyan
$startL = 800.0; $startT = 400.0
$p = Get-DragWindowPos $startL $startT 160.0 0.0 1.0 $vs2 $winW $winH 40.0
CheckNear '100% DPI：鼠标向右 160px → 窗口 +160 DIP' $p.left ($startL + 160.0)
CheckNear '100% DPI：Y 不变' $p.top $startT
CheckTrue '超过 3px 算真正拖动' ([bool]$p.moved)
Check '朝右拖 → running-right' $p.dir 'running-right'

$p = Get-DragWindowPos $startL $startT 150.0 0.0 1.25 $vs2 $winW $winH 40.0
CheckNear '125% DPI：150px → +120 DIP（旧代码会 +150，窗口比鼠标快）' $p.left ($startL + 120.0)
Check '125% 仍朝右' $p.dir 'running-right'

$p = Get-DragWindowPos $startL $startT -180.0 40.0 1.5 $vs2 $winW $winH 40.0
CheckNear '150% DPI：-180px → -120 DIP' $p.left ($startL - 120.0)
CheckNear '150% DPI：40px → +26.666… DIP' $p.top ($startT + (40.0 / 1.5))
Check '朝左拖 → running-left' $p.dir 'running-left'

$p = Get-DragWindowPos $startL $startT 1.0 1.0 1.0 $vs2 $winW $winH 40.0
CheckTrue '小于抖动阈值不算 moved' (-not [bool]$p.moved)

$p = Get-DragWindowPos $startL $startT 99999.0 0.0 1.0 $vs2 $winW $winH 40.0
CheckNear '拖出右缘仍夹紧，避免甩飞' $p.left (1920.0 - 40.0)

$p = Get-DragWindowPos $startL $startT 80.0 0.0 1.0 $null $winW $winH 40.0
CheckNear 'bounds 为空时不夹紧，只换算' $p.left ($startL + 80.0)

Write-Host ""
Write-Host "=== 8. 拖拽期间冻结气泡/提示（避免 SizeToContent 跟鼠标抢位置）===" -ForegroundColor Cyan
$plan = Get-PetTickPlan @{ dragging = $true; paused = $false }
CheckTrue '拖拽中仍更新跑步帧' ([bool]$plan.updateSprite)
CheckTrue '拖拽中不改气泡/提示（防止窗口尺寸抖动）' (-not [bool]$plan.updateChrome)
CheckTrue '拖拽中不做随机走动' (-not [bool]$plan.wander)
CheckTrue '拖拽中跳过轮询 IO' (-not [bool]$plan.poll)

$plan = Get-PetTickPlan @{ dragging = $false; paused = $false }
CheckTrue '平时更新形象' ([bool]$plan.updateSprite)
CheckTrue '平时更新气泡' ([bool]$plan.updateChrome)
CheckTrue '平时允许 wander 判断' ([bool]$plan.wander)
CheckTrue '平时轮询' ([bool]$plan.poll)

$plan = Get-PetTickPlan @{ dragging = $false; paused = $true }
CheckTrue '暂停时不推进形象帧' (-not [bool]$plan.updateSprite)
CheckTrue '暂停时气泡仍更新' ([bool]$plan.updateChrome)
CheckTrue '暂停时不 wander' (-not [bool]$plan.wander)

$plan = Get-PetTickPlan @{ dragging = $false; paused = $false; menuOpen = $true }
CheckTrue '菜单打开时不推进形象（少抢 UI 线程，菜单才不卡）' (-not [bool]$plan.updateSprite)
CheckTrue '菜单打开时不改气泡' (-not [bool]$plan.updateChrome)
CheckTrue '菜单打开时不 wander' (-not [bool]$plan.wander)
CheckTrue '菜单打开时跳过轮询' (-not [bool]$plan.poll)

$plan = Get-PetTickPlan @{ dragging = $false; paused = $false; walking = $true }
CheckTrue '自己走路时仍更新跑步帧' ([bool]$plan.updateSprite)
CheckTrue '自己走路时仍允许 wander' ([bool]$plan.wander)
CheckTrue '自己走路时不改气泡/提示（避免 SizeToContent 每秒卡一下）' (-not [bool]$plan.updateChrome)
CheckTrue '自己走路时跳过轮询 IO（避免 500ms 顿一下）' (-not [bool]$plan.poll)

Write-Host ""
Write-Host "=== 9. 重置位置：画面中心 / 右下角（Get-ResetPos）===" -ForegroundColor Cyan
# 场景：小宠被拖出屏幕外、换了分辨率、拔了副屏 —— 右键菜单「重置位置」要把它放回来。
# 旧实现是 `Left = WorkArea.Right - 260`：写死窗口尺寸、只认主屏。
$wa = @{ Left = 0.0; Top = 0.0; Right = 1920.0; Bottom = 1080.0 }
$rw = 240.0; $rh = 320.0

$r = Get-ResetPos $wa $rw $rh 'center' 24.0
CheckNear '画面中心：x 居中（(1920-240)/2）' $r.x 840.0
CheckNear '画面中心：y 居中（(1080-320)/2）' $r.y 380.0

$r = Get-ResetPos $wa $rw $rh 'bottom-right' 24.0
CheckNear '右下角：贴右边留 24 白' $r.x (1920.0 - 240.0 - 24.0)
CheckNear '右下角：贴底边留 24 白' $r.y (1080.0 - 320.0 - 24.0)

$r = Get-ResetPos $wa $rw $rh
CheckNear '默认就是画面中心 x' $r.x 840.0
CheckNear '默认就是画面中心 y' $r.y 380.0

$r = Get-ResetPos $wa $rw $rh '不认识的模式' 24.0
CheckNear '非法模式按 center 处理 x' $r.x 840.0
CheckNear '非法模式按 center 处理 y' $r.y 380.0

# 副屏在主屏左侧时 Left/Top 是负数：落点必须跟着负坐标走，不能回 0
$waNeg = @{ Left = -1920.0; Top = -200.0; Right = 0.0; Bottom = 880.0 }
$r = Get-ResetPos $waNeg $rw $rh 'center' 24.0
CheckNear '副屏（负坐标）中心 x' $r.x (-1920.0 + ((0.0 - 240.0 + 1920.0) / 2.0))
CheckNear '副屏（负坐标）中心 y' $r.y (-200.0 + ((880.0 - 320.0 + 200.0) / 2.0))
$r = Get-ResetPos $waNeg $rw $rh 'bottom-right' 24.0
CheckNear '副屏右下角 x' $r.x (0.0 - 240.0 - 24.0)
CheckNear '副屏右下角 y' $r.y (880.0 - 320.0 - 24.0)

# 留白比可用空间还大：不能推成负数坐标（否则又是「跑出屏幕」）
$tiny = @{ Left = 0.0; Top = 0.0; Right = 200.0; Bottom = 150.0 }
$r = Get-ResetPos $tiny $rw $rh 'bottom-right' 999.0
CheckNear '留白过大 → x 贴 Left（不越界）' $r.x 0.0
CheckNear '留白过大 → y 贴 Top（不越界）' $r.y 0.0

# 窗口比屏还大：贴左上角，不产生负坐标 / NaN
$r = Get-ResetPos $tiny 400.0 300.0 'center' 24.0
CheckNear '窗口比屏大 → 中心退化到 Left' $r.x 0.0
CheckNear '窗口比屏大 → 中心退化到 Top' $r.y 0.0
$r = Get-ResetPos $tiny 400.0 300.0 'bottom-right' 24.0
CheckNear '窗口比屏大 → 右下角退化到 Left' $r.x 0.0
CheckNear '窗口比屏大 → 右下角退化到 Top' $r.y 0.0

# NaN 留白属于坏输入：按 0 处理，而不是让整个重置变成 NaN（窗口会消失）
$r = Get-ResetPos $wa $rw $rh 'bottom-right' ([double]::NaN)
CheckNear 'NaN 留白 → 按 0 处理 x' $r.x (1920.0 - 240.0)
CheckNear 'NaN 留白 → 按 0 处理 y' $r.y (1080.0 - 320.0)

Write-Host ""
Write-Host "=== 10. 硬边界：整窗完整落在某块真实桌面的工作区内（Get-PetContainedPos）===" -ForegroundColor Cyan
# 主屏右侧有 63px 竖向任务栏，可用工作区只到1857；第二块屏从1920开始（中间是物理边框/空洞）。
# 不能按0..3840的虚拟屏大矩形夹，否则会停在任务栏下面、或卡在两屏之间没有桌面的坐标上。
$desk = @(
    @{ Left = 0.0; Top = 0.0; Right = 1857.0; Bottom = 1080.0; Primary = $true; Device = 'PRIMARY' },
    @{ Left = 1920.0; Top = 0.0; Right = 3840.0; Bottom = 1040.0; Primary = $false; Device = 'SECOND' }
)
$curW = 223.0; $curH = 171.0
$g = Get-PetContainedPos $desk $curW $curH 800.0 400.0
CheckNear '主屏界内：x 不动' $g.x 800.0
CheckNear '主屏界内：y 不动' $g.y 400.0
Check '主屏界内：选中主屏' $g.area.Device 'PRIMARY'
CheckTrue '主屏界内：fits=True' ([bool]$g.fits)

$g = Get-PetContainedPos $desk $curW $curH 1700.0 500.0
CheckNear '压到主屏右侧任务栏 → 左边拉回 Right-winW，整窗不越界' $g.x (1857.0 - $curW)
CheckNear '主屏右缘调整不影响 y' $g.y 500.0
Check '仍归主屏' $g.area.Device 'PRIMARY'

$g = Get-PetContainedPos $desk $curW $curH 500.0 1000.0
CheckNear '底边越界 → y=Bottom-winH' $g.y (1080.0 - $curH)
CheckNear '底边调整不影响 x' $g.x 500.0

$g = Get-PetContainedPos $desk $curW $curH -500.0 -300.0
CheckNear '左上越界 → x=Left' $g.x 0.0
CheckNear '左上越界 → y=Top' $g.y 0.0

$g = Get-PetContainedPos $desk $curW $curH 3000.0 700.0
CheckNear '在副屏界内：x 保持' $g.x 3000.0
CheckNear '在副屏界内：y 保持' $g.y 700.0
Check '选中副屏' $g.area.Device 'SECOND'

$g = Get-PetContainedPos $desk $curW $curH 3000.0 950.0
CheckNear '副屏自己的底边是1040（不是主屏1080）→ y=1040-winH' $g.y (1040.0 - $curH)

$g = Get-PetContainedPos $desk $curW $curH 1900.0 100.0
CheckNear '跨在主副屏之间的空洞 → 收进最近可用的副屏' $g.x 1920.0
CheckTrue '收进副屏后整窗在副屏工作区内' (($g.x -ge 1920.0) -and ($g.x + $curW -le 3840.0) -and ($g.y -ge 0.0) -and ($g.y + $curH -le 1040.0))

$g = Get-PetContainedPos $desk $curW $curH 60000.0 60000.0
CheckTrue '远处甩飞 → 夹到某块真实工作区内' (($null -ne $g.area) -and ($g.x -ge $g.area.Left) -and ($g.x + $curW -le $g.area.Right) -and ($g.y -ge $g.area.Top) -and ($g.y + $curH -le $g.area.Bottom))

$g = Get-PetContainedPos $desk $curW $curH 1658.0 -2175.0
CheckNear '实际事故：被连续空降动画带到 y=-2175 → x 避开任务栏' $g.x (1857.0 - $curW)
CheckNear '实际事故：y 拉回桌面上沿' $g.y 0.0

$g = Get-PetContainedPos $desk 5000.0 5000.0 99999.0 99999.0
CheckTrue '窗口比工作区还大 → fits=False（运行时限制布局）' (-not [bool]$g.fits)
CheckNear '超大窗口退化贴住工作区左上角 x' $g.x $g.area.Left
CheckNear '超大窗口退化贴住工作区左上角 y' $g.y $g.area.Top

$g = Get-PetContainedPos $desk $curW $curH ([double]::NaN) 100.0
Check 'NaN 坐标 → 不返回可落位区域（调用方保持原位）' $null $g.area
$g = Get-PetContainedPos @() $curW $curH 100.0 100.0
Check '无可用屏幕 → area 为空' $null $g.area

Write-Host ""
Write-Host "=== 11. 拖拽默认必须整窗留在桌面内（不再允许只露40px） ===" -ForegroundColor Cyan
$one = @(@{ Left = 0.0; Top = 0.0; Right = 1857.0; Bottom = 1080.0; Primary = $true })
$p = Get-DragWindowPos 800.0 400.0 99999.0 0.0 1.0 $one $curW $curH
CheckNear '向右猛拖 → 右边贴工作区右缘，不是停在 Right-40' $p.left (1857.0 - $curW)
$p = Get-DragWindowPos 800.0 400.0 -99999.0 99999.0 1.0 $one $curW $curH
CheckNear '向左下猛拖 → x 回到 Left' $p.left 0.0
CheckNear '向左下猛拖 → y 回到 Bottom-winH' $p.top (1080.0 - $curH)
CheckTrue '默认 keepPx=0 套用完整夹紧（结果矩形不越任何边）' (($p.left -ge 0.0) -and ($p.top -ge 0.0) -and ($p.left + $curW -le 1857.0) -and ($p.top + $curH -le 1080.0))

Write-Host ""
if ($script:fail -eq 0) { Write-Host ("全部通过：{0} 项" -f $script:pass) -ForegroundColor Green; exit 0 }
else { Write-Host ("失败 {0} 项 / 通过 {1} 项" -f $script:fail, $script:pass) -ForegroundColor Red; exit 1 }
