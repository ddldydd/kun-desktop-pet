# 回归测试：等待提醒的 alert key 必须带上问题指纹（questionKey）。
# 背景（v2.4.14 修复）：Update-Alerts 的 key 以前只有 'waiting:Harness:question'，
# 同一会话连着问两道题时 key 不变 → 第二道题没有提示音/托盘通知/日志行。
# 这里验证修复后的形态：key = waiting:<who>:<kind>:<questionKey>，
# 不同问题 → 不同 key；同一问题持续 → key 稳定。
# 用法：powershell -NoProfile -ExecutionPolicy Bypass -File tests/test-alert-key.ps1

$ErrorActionPreference = 'Stop'

function New-WaitSnap([string]$qkey, [string]$text) {
    return @{
        waiting     = $true
        waitingKind = 'question'
        questionKey = $qkey
        questionText = $text
        source      = 'harness'
    }
}

# 模拟 Update-Alerts 的 key 构造（与主脚本 2904-2907 行一致）
function Get-WaitAlertKey($snap, [string]$who) {
    $qKeyPart = ''
    try { if ($snap.ContainsKey('questionKey') -and $snap.questionKey) { $qKeyPart = [string]$snap.questionKey } } catch { }
    if (-not $qKeyPart -and $who -eq 'pi') { $qKeyPart = 'pi' }
    return 'waiting:' + $who + ':' + [string]$snap.waitingKind + ':' + $qKeyPart
}

$fail = 0
function Assert([bool]$cond, [string]$name) {
    if ($cond) { Write-Host ("[ok]   " + $name) -ForegroundColor Green }
    else { Write-Host ("[FAIL] " + $name) -ForegroundColor Red; $script:fail++ }
}

# 1) 不同问题 → 不同 key（第二次提问会重新提醒）
$k1 = Get-WaitAlertKey (New-WaitSnap 'call-q-1' '第一道题') 'Harness'
$k2 = Get-WaitAlertKey (New-WaitSnap 'call-q-2' '第二道题') 'Harness'
Assert ($k1 -ne $k2) "different questions produce different keys ($k1 vs $k2)"

# 2) 同一问题持续 → key 稳定（不重复喊）
$k1b = Get-WaitAlertKey (New-WaitSnap 'call-q-1' '第一道题') 'Harness'
Assert ($k1 -eq $k1b) "same question keeps a stable key"

# 3) 无 questionKey 的旧快照 → key 退化为空尾巴，但不报错
$kOld = Get-WaitAlertKey @{ waiting = $true; waitingKind = 'question' } 'Harness'
Assert ($kOld -eq 'waiting:Harness:question:') "legacy snapshot degrades to empty key suffix"

# 4) pi 源无 questionKey 时附加 'pi' 段（与 pi 源区分）
$kPi = Get-WaitAlertKey @{ waiting = $true; waitingKind = 'question' } 'pi'
Assert ($kPi -eq 'waiting:pi:question:pi') "pi source without qkey appends 'pi'"

if ($fail -gt 0) { Write-Host ("FAILED: " + $fail) -ForegroundColor Red; exit 1 }
Write-Host 'alert-key OK: all cases pass' -ForegroundColor Green
exit 0
