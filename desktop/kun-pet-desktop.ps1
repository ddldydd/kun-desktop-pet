<#
  Kun Like 桌宠 · 桌面版 v2（对齐 Codex / petdex 桌宠规格）

  对齐的 Codex 桌宠功能：
    - 9 个标准状态：idle / running-right / running-left / waving / jumping /
      failed / waiting / running / review
    - 单击 = 挥手(waving)，双击 = 跳一下(jumping)，拖动 = 移动（带方向跑动）
    - 16 个待机视线方向，从正上方开始顺时针轮转
    - 托盘/右键菜单：角色、动作、大小、暂停、鼠标穿透、位置重置、退出
    - 每次工具调用都有动画反应；任务完成跳跃 + 提示音 + 托盘通知

  素材：
    - 若检测到 petdex/Codex 桌宠（~/.petdex/pets/<slug>/ 或 ~/.codex/pets/<id>/
      下的 pet.json + spritesheet.webp|png），直接按 8×9 / 8×11、192×208 贴图渲染
    - 否则使用内置矢量形象（零素材依赖）

  任务状态来源（自动降级）：
    1) DSH 会话投影缓存  ~/.dsh/storages/session_projcache/sessions/*.json
    2) DSH 插件接口  http://127.0.0.1:19387/kun-pet/state（可补“正在执行哪个工具”与审批）
    3) DSH 会话目录活跃度（兜底）  ~/.dsh/sessions
#>

$ErrorActionPreference = 'Continue'

# ---------------- 配置 ----------------
# PowerShell 5.1 不允许 if 作为表达式出现在参数位置，先算好常量
$script:codexHome = if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $env:USERPROFILE '.codex' }
# 日志与设置必须固定放在脚本所在目录，否则「双击启动」和「开机自启」会各自读写
# 不同的 kun-pet-settings.json，导致换个方式启动就恢复不出上次的宠物。
# 三个启动器都通过 ScriptBlock::Create 执行脚本，此时 $PSScriptRoot 为空，
# 所以由启动器显式传入 $cwd；直接运行 .ps1 时回退到命令自身路径。
$script:logDir = $null
if ($cwd) { $script:logDir = [string]$cwd }
if (-not $script:logDir) {
    try {
        $cmdPath = $MyInvocation.MyCommand.Path
        if (-not $cmdPath) { $cmdPath = $PSCommandPath }
        if ($cmdPath) { $script:logDir = Split-Path -Parent $cmdPath }
    } catch { }
}
if (-not $script:logDir -and $PSScriptRoot) { $script:logDir = $PSScriptRoot }
if (-not $script:logDir) { $script:logDir = (Get-Location).Path }

$Config = @{
    StateUrl    = 'http://127.0.0.1:19387/kun-pet/state'
    SessionsDir = Join-Path $env:USERPROFILE '.dsh\sessions'
    # DSH 会话投影缓存（明文 JSON，桌宠读取任务进展的主数据源）
    ProjCacheDir = Join-Path $env:USERPROFILE '.dsh\storages\session_projcache\sessions'
    # pi coding agent（@earendil-works/pi-coding-agent）的会话目录与扩展状态文件。
    # 只读：桌宠永不写 pi 目录（那里还有明文 API Key，绝不碰 auth.json / models.json）。
    PiSessionsDir = Join-Path $env:USERPROFILE '.pi\agent\sessions'
    PiStateFile   = Join-Path $env:USERPROFILE '.pi\agent\kun-pet-state.json'
    PetDirs     = @(
        (Join-Path $env:USERPROFILE '.petdex\pets'),
        (Join-Path $script:codexHome 'pets')
    )
    PollMs      = 500
    AnimFpsMs   = 40
    DefaultCols = 8
    DefaultRows = 9
    DefaultCellW = 192
    DefaultCellH = 208
    Scale       = 0.62
    # 当前版本（检查更新时与远端的 version.json 比较）。
    # 这里写死一份「兜底值」：读不到 version.json 时也能正常判断。
    Version     = '2.4.16'
    # 更新源与仓库（检查更新用）
    UpdateRawBase = 'https://raw.githubusercontent.com/ddldydd/kun-desktop-pet/main'
    RepoUrl       = 'https://github.com/ddldydd/kun-desktop-pet'
    LogFile     = Join-Path $script:logDir 'kun-pet-desktop.log'
}

function Write-Log([string]$msg) {
    try {
        Add-Content -Path $Config.LogFile -Value ("[{0}] {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg) -Encoding UTF8
    } catch { }
}
Write-Log 'kun-pet-desktop v2 starting'

# ---------------- 单实例 ----------------
$mutex = $null
try {
    $mutex = [System.Threading.Mutex]::new($false, 'Local\KunPetDesktopPet')
    if (-not $mutex.WaitOne(0)) { Write-Log 'already running; exit'; exit 0 }
} catch { }

# ---------------- 程序集 ----------------
try {
    Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Windows.Forms, System.Drawing
    # 自定义大小输入框需要 VB 交互程序集（Windows 自带）
    Add-Type -AssemblyName Microsoft.VisualBasic
} catch {
    Write-Log ("assembly load failed: " + $_.Exception.Message); exit 1
}

# 鼠标穿透需要 Win32 扩展样式
$script:clickThroughAvailable = $false
try {
    Add-Type -Namespace KunPet -Name Win32 -MemberDefinition @'
[DllImport("user32.dll")] public static extern int GetWindowLong(IntPtr hWnd, int nIndex);
[DllImport("user32.dll")] public static extern int SetWindowLong(IntPtr hWnd, int nIndex, int dwNewLong);
[DllImport("kernel32.dll")] public static extern bool SetProcessWorkingSetSize(IntPtr hProcess, IntPtr min, IntPtr max);
'@
    $script:clickThroughAvailable = $true
} catch {
    Write-Log ("win32 interop unavailable: " + $_.Exception.Message)
}

# ---------------- 内存维护 ----------------
# 常驻后台的小程序，任务管理器里的「工作集」是用户最直观的资源观感。
# PowerShell + WPF 装载完基线就有 200MB 上下，其中大量是启动期一次性分配、
# 之后长期不碰的页面。GC 之后调 SetProcessWorkingSetSize(-1,-1) 把这些页面
# 交还给系统（进程再用时会自动软调回，无感知），工作集能从 ~270MB 降到 ~100MB。
# 时机：启动渲染完成后做一次；此后每 10 分钟且仅在空闲态（无任务/无等待/无拖拽）
# 重复 —— 正在干活时不做，避免把热页换出去又立刻软调回来的抖动。
function Invoke-MemoryTrim {
    try {
        [System.GC]::Collect()
        [System.GC]::WaitForPendingFinalizers()
        [System.GC]::Collect()
        # (HANDLE)-1 = 当前进程伪句柄
        [void][KunPet.Win32]::SetProcessWorkingSetSize([IntPtr](-1), [IntPtr](-1), [IntPtr](-1))
    } catch { }
}

# 拖拽热路径：GetCursorPos + SetWindowPos 全程走物理像素，一次移动窗口。
# 不走 $window.Left/$window.Top（那是 DIP，而且分开赋值会触发两次布局）。
# PowerShell 的 MouseMove 脚本块本身就慢，热路径里只做「读光标 → 算点 → 挪窗」。
$script:windowDragAvailable = $false
try {
    if (-not ('KunPet.WindowDrag' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace KunPet {
    [StructLayout(LayoutKind.Sequential)]
    public struct DragPoint { public int X; public int Y; }
    [StructLayout(LayoutKind.Sequential)]
    public struct DragRect { public int Left; public int Top; public int Right; public int Bottom; }
    public static class WindowDrag {
        [DllImport("user32.dll")] public static extern bool GetCursorPos(out DragPoint lpPoint);
        [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out DragRect lpRect);
        [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int X, int Y, int cx, int cy, uint uFlags);
        const uint SWP_NOSIZE = 0x0001;
        const uint SWP_NOZORDER = 0x0004;
        const uint SWP_NOACTIVATE = 0x0010;
        const uint SWP_MOVEFLAGS = SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE;
        public static bool MoveTo(IntPtr hWnd, int x, int y) {
            return SetWindowPos(hWnd, IntPtr.Zero, x, y, 0, 0, SWP_MOVEFLAGS);
        }
    }
}
'@
    }
    $script:windowDragAvailable = $true
} catch {
    Write-Log ("window drag helper unavailable: " + $_.Exception.Message)
}

# 素材逐行扫描：petdex/Codex 的精灵图每行末尾常有「空帧」（整格全透明），
# 固定按 8 列循环会让小宠周期性消失一瞬——这就是频闪的根源。
# 这里一次性扫出每行真正有内容的列号，动画只在这些列之间循环。
$script:spriteScanAvailable = $false
try {
    Add-Type -TypeDefinition @'
using System.Collections.Generic;
namespace KunPet {
    public static class SpriteScan {
        // bgra: BGRA32 像素缓冲（alpha 在第 4 字节）；返回每行有内容的列号列表
        public static int[][] UsableCols(byte[] bgra, int stride, int width, int height, int cols, int rows) {
            int[][] res = new int[rows][];
            for (int r = 0; r < rows; r++) {
                List<int> list = new List<int>();
                for (int c = 0; c < cols; c++) {
                    int x0 = (int)((long)c * width / cols);
                    int x1 = (int)((long)(c + 1) * width / cols);
                    int y0 = (int)((long)r * height / rows);
                    int y1 = (int)((long)(r + 1) * height / rows);
                    bool any = false;
                    for (int y = y0; y < y1 && !any; y += 2) {
                        int rowBase = y * stride;
                        for (int x = x0; x < x1; x += 2) {
                            if (bgra[rowBase + x * 4 + 3] > 8) { any = true; break; }
                        }
                    }
                    if (any) list.Add(c);
                }
                if (list.Count == 0) list.Add(0);
                res[r] = list.ToArray();
            }
            return res;
        }
    }
}
'@
    $script:spriteScanAvailable = $true
} catch {
    Write-Log ("sprite scan helper unavailable: " + $_.Exception.Message)
}

# 托盘图标从快捷方式那张宠物图标里取。PrivateExtractIcons 不锁住 ico 文件，
# 所以菜单里「换一张随机图标」可以覆盖 assets\kun-pet-icon.ico。
$script:shellIconAvailable = $false
try {
    if (-not ('KunPet.ShellIcon' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Drawing;
namespace KunPet {
    public static class ShellIcon {
        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        static extern uint PrivateExtractIcons(string szFileName, int nIconIndex, int cxIcon, int cyIcon,
            IntPtr[] phicon, uint[] piconid, uint nIcons, uint flags);
        public static Icon Load(string path, int size) {
            IntPtr[] handles = new IntPtr[1];
            uint[] ids = new uint[1];
            uint n = PrivateExtractIcons(path, 0, size, size, handles, ids, 1, 0);
            if (n == 0 || handles[0] == IntPtr.Zero) return null;
            using (Icon tmp = Icon.FromHandle(handles[0])) {
                return (Icon)tmp.Clone();
            }
        }
    }
}
'@ -ReferencedAssemblies System.Drawing
    }
    $script:shellIconAvailable = $true
} catch {
    Write-Log ("shell icon helper unavailable: " + $_.Exception.Message)
}

# ---------------- 虚拟桌面（Windows 多桌面）互操作 ----------------
# 背景：一个窗口只属于创建它的那个虚拟桌面 —— 切到别的桌面，窗口就不在那儿了。
# Windows 并没有「钉在所有桌面」的公开 API，能用的只有 IVirtualDesktopManager 的三个方法：
#   IsWindowOnCurrentVirtualDesktop / GetWindowDesktopId / MoveWindowToDesktop。
# 关键约束：MoveWindowToDesktop 只允许移动**本进程自己**的窗口（跨进程调用返回 E_ACCESSDENIED），
# 所以这段逻辑必须跑在桌宠自己的进程里，不能像鼠标穿透那样甩给外部小工具。
# 于是「一直在所有桌面」= 定时检查 + 发现不在当前桌面就把窗口搬过去（体感与置顶所有桌面一致）。
$script:vdeskInteropAvailable = $false
try {
    if (-not ('KunPet.VDesk' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Text;
using System.Runtime.InteropServices;

namespace KunPet {
    public static class VDesk {
        [ComImport, Guid("AA509086-5CA9-4C25-8F95-589D3C07B48A")]
        public class VirtualDesktopManagerClass { }

        [ComImport, Guid("A5CD92FF-29BE-454C-8D04-D82879FB3F1B"),
         InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        public interface IVirtualDesktopManager {
            [PreserveSig] int IsWindowOnCurrentVirtualDesktop(IntPtr h, out bool onCurrent);
            [PreserveSig] int GetWindowDesktopId(IntPtr h, out Guid desktopId);
            [PreserveSig] int MoveWindowToDesktop(IntPtr h, ref Guid desktopId);
        }

        static IVirtualDesktopManager _mgr;
        static IVirtualDesktopManager Mgr {
            get { if (_mgr == null) _mgr = (IVirtualDesktopManager)new VirtualDesktopManagerClass(); return _mgr; }
        }

        public static bool IsOnCurrent(IntPtr hwnd) {
            try { bool on; return Mgr.IsWindowOnCurrentVirtualDesktop(hwnd, out on) == 0 && on; }
            catch { return false; }
        }

        public static string DesktopId(IntPtr hwnd) {
            try {
                Guid g;
                if (Mgr.GetWindowDesktopId(hwnd, out g) != 0 || g == Guid.Empty) return "";
                return g.ToString("D");
            } catch { return ""; }
        }

        public static bool MoveTo(IntPtr hwnd, string guid) {
            try { Guid g = new Guid(guid); return Mgr.MoveWindowToDesktop(hwnd, ref g) == 0; }
            catch { return false; }
        }

        // 找「当前虚拟桌面」的 GUID：先问前台窗口（它必然在当前桌面），
        // 拿不到就枚举可见顶层窗口，取第一个「在别的桌面看不见、只在当前桌面」的窗口。
        // 全屏换成空桌面（一个窗口都没有）时返回空串，调用方再走 GUID 逐个试探的兜底路径。
        public static string CurrentDesktopId() {
            try {
                IntPtr fg = GetForegroundWindow();
                if (fg != IntPtr.Zero) {
                    string s = OnCurrentId(fg);
                    if (!String.IsNullOrEmpty(s)) return s;
                }
                string found = null;
                EnumWindows(delegate(IntPtr h, IntPtr p) {
                    if (found != null) return false;
                    if (!IsWindowVisible(h)) return true;
                    string s = OnCurrentId(h);
                    if (String.IsNullOrEmpty(s)) return true;
                    StringBuilder sb = new StringBuilder(64);
                    GetClassName(h, sb, 64);
                    // Progman 是「桌面」本身，它的桌面 id 不可用，跳过
                    if (sb.ToString() == "Progman") return true;
                    found = s;
                    return false;
                }, IntPtr.Zero);
                return found == null ? "" : found;
            } catch { return ""; }
        }

        static string OnCurrentId(IntPtr h) {
            bool on;
            if (Mgr.IsWindowOnCurrentVirtualDesktop(h, out on) != 0 || !on) return null;
            Guid g;
            if (Mgr.GetWindowDesktopId(h, out g) != 0 || g == Guid.Empty) return null;
            return g.ToString("D");
        }

        [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
        [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc cb, IntPtr p);
        [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr h, StringBuilder sb, int max);
        delegate bool EnumProc(IntPtr h, IntPtr p);
    }
}
'@
    }
    $script:vdeskInteropAvailable = $true
} catch {
    Write-Log ("virtual desktop interop unavailable: " + $_.Exception.Message)
}

# ---------------- 标准状态（与 Codex 桌宠九行一致） ----------------
$StateKeys = @('idle', 'running-right', 'running-left', 'waving', 'jumping', 'failed', 'waiting', 'running', 'review')

# DSH 状态 -> Codex 桌宠状态
$ModeToActionMap = @{
    idle          = 'idle'
    working       = 'running'
    review        = 'review'
    waiting       = 'waiting'
    failed        = 'failed'
    celebrating   = 'jumping'
    disconnected  = 'idle'
    dragging      = 'running-right'
}

$BubbleMap = @{
    'idle'          = '怎么还不来找我~有事找我'
    'running'       = '我先去干活啦！'
    'review'        = '让我看看...嘿！'
    'waiting'       = '能不能快点啊？(ー`ー)'
    'failed'        = '卧槽！出事了！(・_・;)'
    'jumping'       = '搞定收工~（≧∇≦）ﾉ'
    'waving'        = '嗨~ 在的在的！'
    'running-right' = '我去那边看看~'
    'running-left'  = '我回这边啦~'
    'disconnected'  = 'DSH 没连上…先待机啦'
}
$BadgeMap = @{
    'idle'          = ''
    'running'       = [char]::ConvertFromUtf32(0x1F4A7)
    'review'        = [char]::ConvertFromUtf32(0x1F50D)
    'waiting'       = [char]::ConvertFromUtf32(0x23F3)
    'failed'        = [char]::ConvertFromUtf32(0x2757)
    'jumping'       = [char]::ConvertFromUtf32(0x1F389)
    'waving'        = [char]::ConvertFromUtf32(0x1F44B)
    'running-right' = [char]::ConvertFromUtf32(0x27A1)
    'running-left'  = [char]::ConvertFromUtf32(0x2B05)
    'disconnected'  = [char]::ConvertFromUtf32(0x1F50C)
}

# 各状态动画参数：浮动幅度、横向抖动、每帧毫秒
$ActionAnimMap = @{
    'idle'          = @{ amp = 3.0;  wobble = 0.0; fps = 260 }
    'running'       = @{ amp = 7.0;  wobble = 0.0; fps = 110 }
    'review'        = @{ amp = 4.0;  wobble = 0.0; fps = 180 }
    'waiting'       = @{ amp = 2.0;  wobble = 2.0; fps = 300 }
    'failed'        = @{ amp = 1.5;  wobble = 4.0; fps = 120 }
    'jumping'       = @{ amp = 13.0; wobble = 0.0; fps = 140 }
    'waving'        = @{ amp = 3.0;  wobble = 1.2; fps = 160 }
    'running-right' = @{ amp = 4.0;  wobble = 3.0; fps = 120 }
    'running-left'  = @{ amp = 4.0;  wobble = 3.0; fps = 120 }
}

# ---------------- 素材发现（petdex / Codex 桌宠） ----------------
function Find-Pets {
    $found = @()
    foreach ($dir in $Config.PetDirs) {
        try {
            if (-not (Test-Path $dir)) { continue }
            foreach ($sub in Get-ChildItem -Path $dir -Directory -ErrorAction Stop) {
                $jsonPath = Join-Path $sub.FullName 'pet.json'
                if (-not (Test-Path $jsonPath)) { continue }
                $sheet = $null
                foreach ($name in @('spritesheet.png', 'spritesheet.webp', 'spritesheet.PNG', 'spritesheet.WEBP')) {
                    $candidate = Join-Path $sub.FullName $name
                    if (Test-Path $candidate) { $sheet = $candidate; break }
                }
                if (-not $sheet) { continue }
                $meta = $null
                try { $meta = Get-Content -Raw -Path $jsonPath -Encoding UTF8 | ConvertFrom-Json } catch { $meta = $null }
                $petName = $sub.Name
                if ($meta -and $meta.name) { $petName = [string]$meta.name }
                $found += [pscustomobject]@{
                    Id      = $sub.Name
                    Name    = $petName
                    Dir     = $sub.FullName
                    Sheet   = $sheet
                    Meta    = $meta
                }
            }
        } catch {
            Write-Log ("pet scan failed in {0}: {1}" -f $dir, $_.Exception.Message)
        }
    }
    return $found
}

function Get-SheetLayout($pet) {
    $cols = $Config.DefaultCols; $rows = $Config.DefaultRows
    $cellW = $Config.DefaultCellW; $cellH = $Config.DefaultCellH
    $m = $pet.Meta
    if ($m) {
        foreach ($k in @('columns', 'cols', 'columnsCount')) { if ($m.$k) { $cols = [int]$m.$k; break } }
        foreach ($k in @('rows', 'rowsCount')) { if ($m.$k) { $rows = [int]$m.$k; break } }
        foreach ($k in @('frameWidth', 'frame_width', 'cellWidth', 'width')) { if ($m.$k) { $cellW = [int]$m.$k; break } }
        foreach ($k in @('frameHeight', 'frame_height', 'cellHeight', 'height')) { if ($m.$k) { $cellH = [int]$m.$k; break } }
    }
    return @{ cols = $cols; rows = $rows; cellW = $cellW; cellH = $cellH }
}

function Get-ActionRow([string]$action) {
    $idx = $StateKeys.IndexOf($action)
    if ($idx -lt 0) { return 0 }
    return $idx
}

# ---------------- UI ----------------
$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Kun Pet" Width="200" Height="240"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent"
        Topmost="True" ShowInTaskbar="False" SizeToContent="WidthAndHeight"
        ResizeMode="NoResize" ShowActivated="False"
        UseLayoutRounding="True" SnapsToDevicePixels="True">
  <Grid x:Name="rootLayer" Margin="8" Background="Transparent">
    <!-- 三层变换：浮动（逐帧动画写 floatTransform）/ 入场位移 / 入场缩放。
         后两层只由「切虚拟桌面之后的出现过渡」驱动（Play-DesktopEnterAnimation），
         动画循环不碰它们，所以不会和呼吸/浮动打架。 -->
    <Grid.RenderTransform>
      <TransformGroup>
        <TranslateTransform x:Name="floatTransform" X="0" Y="0"/>
        <TranslateTransform x:Name="enterOffset" X="0" Y="0"/>
        <ScaleTransform x:Name="enterScale" ScaleX="1" ScaleY="1" CenterX="0" CenterY="0"/>
      </TransformGroup>
    </Grid.RenderTransform>
    <StackPanel>
      <Border x:Name="alertBorder" Background="#F2E8453C" CornerRadius="10"
              Padding="8,5" HorizontalAlignment="Center" Margin="0,0,0,4"
              Visibility="Collapsed">
        <TextBlock x:Name="alertText" Text="" FontSize="12" FontWeight="Bold"
                   Foreground="White" TextWrapping="Wrap" MaxWidth="184" TextAlignment="Center"/>
      </Border>
      <!-- 待审批操作面板：有权限确认时直接点「同意 / 拒绝」，不用切回 Harness -->
      <Border x:Name="approvalBorder" Background="#F52E7D32" CornerRadius="10"
              Padding="8,6" HorizontalAlignment="Center" Margin="0,0,0,4"
              Visibility="Collapsed">
        <StackPanel>
          <TextBlock x:Name="approvalText" Text="" FontSize="12" FontWeight="Bold"
                     Foreground="White" TextWrapping="Wrap" MaxWidth="184" TextAlignment="Center"
                     Margin="0,0,0,6"/>
          <StackPanel Orientation="Horizontal" HorizontalAlignment="Center">
            <Button x:Name="btnApprove" Content="✓ 同意" Width="78" Height="28" Margin="0,0,8,0"
                    Background="#FF4CAF50" Foreground="White" FontWeight="Bold"
                    BorderThickness="0" Cursor="Hand" ToolTip="允许这次执行（allowed-once）"/>
            <Button x:Name="btnReject" Content="✗ 拒绝" Width="78" Height="28"
                    Background="#FFE53935" Foreground="White" FontWeight="Bold"
                    BorderThickness="0" Cursor="Hand" ToolTip="拒绝这次执行（rejected）"/>
          </StackPanel>
        </StackPanel>
      </Border>
      <!-- 气泡与小宠贴合：尾巴叠在气泡下方（Grid 叠层，不占额外行高），
           并用负边距把气泡压到贴近头顶。
           bubbleWrap 命名是为了整体收起：没任务时气泡不该一直挂着，
           隐藏时要连小尾巴一起收（只藏气泡会剩一条孤零零的尾巴） -->
      <Grid x:Name="bubbleWrap" HorizontalAlignment="Center" Margin="0,0,10,0" Panel.ZIndex="3">
        <Grid.RowDefinitions>
          <RowDefinition Height="Auto"/>
          <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>
        <Border x:Name="bubble" Grid.Row="0" Background="#F5FFFFFF" CornerRadius="12"
                BorderBrush="#1A000000" BorderThickness="1" Padding="10,6"
                HorizontalAlignment="Center">
          <StackPanel>
            <TextBlock x:Name="bubbleText" Text="..." FontSize="13" Foreground="#333"
                       TextWrapping="Wrap" MaxWidth="176" TextAlignment="Center"/>
            <TextBlock x:Name="progressText" Text="" FontSize="10" Foreground="#888"
                       TextWrapping="Wrap" MaxWidth="176" TextAlignment="Center"
                       Margin="0,2,0,0" Visibility="Collapsed"/>
          </StackPanel>
        </Border>
        <!-- 小尾巴：负上边距使其与气泡底边无缝相接 -->
        <Path x:Name="bubbleTail" Grid.Row="1" Fill="#F5FFFFFF" Stroke="#1A000000"
              StrokeThickness="1" Data="M0,0 L8,10 L16,0 Z"
              HorizontalAlignment="Center" Margin="0,-2,0,0"/>
      </Grid>
      <Grid x:Name="petShell" Width="140" Height="140" HorizontalAlignment="Center"
            Margin="0,-18,0,0">
        <!-- LayoutTransform（而非 RenderTransform）：参与布局，整体等比缩放不裁剪 -->
        <Grid.LayoutTransform>
          <ScaleTransform x:Name="userScale" ScaleX="1" ScaleY="1"/>
        </Grid.LayoutTransform>
        <Grid>
          <Grid.RenderTransform>
            <ScaleTransform x:Name="petScale" ScaleX="1" ScaleY="1" CenterX="70" CenterY="70"/>
          </Grid.RenderTransform>
          <StackPanel x:Name="vectorPet" HorizontalAlignment="Center" VerticalAlignment="Center">
            <Grid Width="128" Height="110">
              <Canvas x:Name="whaleCanvas" Width="128" Height="110">
                <Path x:Name="tailPath" Fill="#2F7FC4" Data="M100,84 q16,-6 20,-22 q-14,2 -22,10 z"/>
                <Ellipse x:Name="bodyEllipse" Canvas.Left="22" Canvas.Top="38" Width="84" Height="68" Fill="#3A8FD4"/>
                <Ellipse x:Name="bellyEllipse" Canvas.Left="38" Canvas.Top="66" Width="52" Height="36" Fill="#EAF4FD"/>
                <Path x:Name="finPath" Fill="#2F7FC4" Data="M32,76 q-14,4 -16,18 q12,2 20,-8 z"/>
                <Ellipse x:Name="blushLeft" Canvas.Left="33" Canvas.Top="70" Width="14" Height="9" Fill="#FFB3C1" Opacity="0.8"/>
                <Ellipse x:Name="blushRight" Canvas.Left="81" Canvas.Top="70" Width="14" Height="9" Fill="#FFB3C1" Opacity="0.8"/>
                <Ellipse x:Name="eyeLeft" Canvas.Left="45" Canvas.Top="56" Width="11" Height="13" Fill="#22303C"/>
                <Ellipse x:Name="eyeRight" Canvas.Left="71" Canvas.Top="56" Width="11" Height="13" Fill="#22303C"/>
                <Ellipse x:Name="glintLeft" Canvas.Left="48" Canvas.Top="58" Width="4" Height="4" Fill="White"/>
                <Ellipse x:Name="glintRight" Canvas.Left="74" Canvas.Top="58" Width="4" Height="4" Fill="White"/>
                <Path x:Name="mouthPath" Stroke="#22303C" StrokeThickness="3" StrokeStartLineCap="Round"
                      StrokeEndLineCap="Round" Data="M56,86 q8,8 16,0"/>
                <TextBlock x:Name="badgeText" Text="" FontSize="26" Canvas.Left="96" Canvas.Top="4"/>
              </Canvas>
            </Grid>
          </StackPanel>
          <Image x:Name="sheetPet" Stretch="Uniform" HorizontalAlignment="Center" VerticalAlignment="Center" Visibility="Collapsed"/>
        </Grid>
      </Grid>
      <TextBlock x:Name="hintText" Text="" FontSize="10" Foreground="#666"
                 HorizontalAlignment="Center" Margin="0,4,0,0"/>
    </StackPanel>
  </Grid>
</Window>
'@

try {
    $window = [Windows.Markup.XamlReader]::Parse($xaml)
} catch {
    Write-Log ("xaml parse failed: " + $_.Exception.Message); exit 1
}
$floatTransform = $window.FindName('floatTransform')
# 切虚拟桌面后的「出现」过渡用（见 Play-DesktopEnterAnimation）
$rootLayerEl    = $window.FindName('rootLayer')
$enterOffsetEl  = $window.FindName('enterOffset')
$enterScaleEl   = $window.FindName('enterScale')
$petScale       = $window.FindName('petScale')
$userScaleEl    = $window.FindName('userScale')
$petShellEl     = $window.FindName('petShell')
$vectorPet      = $window.FindName('vectorPet')
$sheetPetEl     = $window.FindName('sheetPet')
$badgeTextEl    = $window.FindName('badgeText')
$bubbleTextEl   = $window.FindName('bubbleText')
$bubbleEl       = $window.FindName('bubble')
$bubbleWrapEl   = $window.FindName('bubbleWrap')
$alertBorderEl  = $window.FindName('alertBorder')
$alertTextEl    = $window.FindName('alertText')
$progressTextEl = $window.FindName('progressText')
$bubbleTailEl   = $window.FindName('bubbleTail')
$hintTextEl     = $window.FindName('hintText')
$approvalBorderEl = $window.FindName('approvalBorder')
$approvalTextEl   = $window.FindName('approvalText')
$btnApproveEl     = $window.FindName('btnApprove')
$btnRejectEl      = $window.FindName('btnReject')
$bodyEllipse    = $window.FindName('bodyEllipse')
$eyeLeftEl      = $window.FindName('eyeLeft')
$eyeRightEl     = $window.FindName('eyeRight')
$glintLeftEl    = $window.FindName('glintLeft')
$glintRightEl   = $window.FindName('glintRight')
$mouthPathEl    = $window.FindName('mouthPath')
$tailPathEl     = $window.FindName('tailPath')
$finPathEl      = $window.FindName('finPath')

try {
    $workArea = [System.Windows.SystemParameters]::WorkArea
    $window.Left = $workArea.Right - 260
    $window.Top  = $workArea.Bottom - 320
} catch { }

# ---------------- 声音 ----------------
function New-BeepStream([double[]]$freqs, [int]$durMs, [int]$gapMs) {
    $sampleRate = 22050
    $memStream = New-Object System.IO.MemoryStream
    $writer = [System.IO.BinaryWriter]::new($memStream)
    $samples = New-Object System.Collections.Generic.List[byte]
    $spanMs = $gapMs + $durMs
    $total = [int]($freqs.Count * $spanMs / 1000.0 * $sampleRate)
    $amp = 9000
    for ($i = 0; $i -lt $total; $i++) {
        $t = $i / $sampleRate
        $idx = [int]($t * 1000 / $spanMs)
        $v = 0
        if ($idx -lt $freqs.Count) {
            $local = $t - ($idx * $spanMs / 1000.0)
            if ($local -lt ($durMs / 1000.0)) {
                $envelope = [math]::Min(1.0, $local * 20) * [math]::Exp(-3.0 * $local)
                $v = [int]($amp * $envelope * [math]::Sin(2 * [math]::PI * $freqs[$idx] * $local))
            }
        }
        $samples.Add([byte]($v -band 0xFF))
        $samples.Add([byte](($v -shr 8) -band 0xFF))
    }
    $dataLen = $samples.Count
    $writer.Write([char[]]'RIFF'); $writer.Write([int](36 + $dataLen)); $writer.Write([char[]]'WAVE')
    $writer.Write([char[]]'fmt '); $writer.Write([int]16); $writer.Write([int16]1); $writer.Write([int16]1)
    $writer.Write([int]$sampleRate); $writer.Write([int]($sampleRate * 2)); $writer.Write([int16]2); $writer.Write([int16]16)
    $writer.Write([char[]]'data'); $writer.Write([int]$dataLen)
    $writer.Write($samples.ToArray())
    $writer.Flush()
    $memStream.Position = 0
    return $memStream
}

function Play-Tones([double[]]$freqs, [int]$durMs, [int]$gapMs) {
    try {
        $stream = New-BeepStream -freqs $freqs -durMs $durMs -gapMs $gapMs
        $player = [System.Media.SoundPlayer]::new($stream)
        $script:currentPlayer = $player
        $script:currentStream = $stream
        $player.Play()
    } catch {
        Write-Log ("play sound failed: " + $_.Exception.Message)
    }
}

# ---------------- 托盘 ----------------
$notify = New-Object System.Windows.Forms.NotifyIcon
$notify.Text = 'Kun Like 桌宠'
try {
    $bmp = [System.Drawing.Bitmap]::new(32, 32)
    $gfx = [System.Drawing.Graphics]::FromImage($bmp)
    $gfx.Clear([System.Drawing.Color]::Transparent)
    $gfx.FillEllipse([System.Drawing.Brushes]::DodgerBlue, 2, 6, 28, 22)
    $gfx.FillEllipse([System.Drawing.Brushes]::White, 20, 10, 6, 5)
    $gfx.Dispose()
    $hIcon = $bmp.GetHicon()
    $tmpIcon = [System.Drawing.Icon]::FromHandle($hIcon)
    $notify.Icon = $tmpIcon.Clone()
    $tmpIcon.Dispose()
    $bmp.Dispose()
} catch {
    $notify.Icon = [System.Drawing.SystemIcons]::Application
}

function Update-TrayIcon {
    if (-not $script:shellIconAvailable) { return }
    $ico = Join-Path $script:logDir 'assets\kun-pet-icon.ico'
    if (-not (Test-Path -LiteralPath $ico)) { return }
    try {
        $icon = [KunPet.ShellIcon]::Load($ico, 32)
        if ($null -eq $icon) { return }
        $old = $notify.Icon
        $notify.Icon = $icon
        if ($old -and -not [object]::ReferenceEquals($old, [System.Drawing.SystemIcons]::Application)) {
            try { $old.Dispose() } catch { }
        }
    } catch {
        Write-Log ('tray icon: ' + $_.Exception.Message)
    }
}
Update-TrayIcon

# ---------------- 状态 ----------------
$state = [hashtable]::Synchronized(@{
    mode         = 'disconnected'
    action       = 'idle'
    modeStart    = Get-Date
    seq          = -1
    lastSource   = 'none'
    reaction     = $null
    reactionEnd  = [datetime]::MinValue
    dragging     = $false
    dragDir      = 'running-right'
    # 右键/托盘/Ctrl+, 菜单开着：走动暂停，动画少抢线程，菜单才不卡、宠物也不会跑走
    menuOpen     = $false
    paused       = $false
    clickThrough = $false
    scale        = [double]$Config.Scale
    lookIndex    = 0
    lookTick     = 0
    frame        = 0
    frameAt      = Get-Date
    petIndex     = -1
    # 素材形态：'vector' 内置矢量形象 / 'sprite' 使用已装素材
    # 用独立字段而不是 petIndex<0 判断，这样「上次选的是内置形象」也能被记住并恢复
    petMode      = 'vector'
    petId        = 'none'
    lastAlertKey = $null
    progressText = ''
    # 多任务进展展示方式：all 全部列出 / rotate 轮换切换 / single 只看最活跃
    multiTaskMode   = 'all'
    rotateSec       = 4
    taskLines       = @()
    rotateIndex     = 0
    rotateAt        = Get-Date
    rotateLastCount = -1
    approvalItems       = @()
    # 待审批信息的来源通道：'http'（插件端点，可在桌宠上点同意/拒绝）
    # 或 'file'（插件状态快照文件，只能提示、要切回 Harness 确认）
    approvalChannel     = $null
    # 这次待审批还能不能在桌宠上答（插件 answerable=false ⇒ 已交给 Harness 那只确认框）
    approvalAnswerable  = $true
    # 当前实际可用的插件通道（只用于变化时打一行日志，排查「审批时气泡没反应」）
    # 初值刻意用 'init' 这种哨兵值：启动后第一轮一定打一行，把当前通道写进日志
    dshChannel          = 'init'
    # ---- pi coding agent 相关（与 DSH 完全并行，互不影响）----
    # piEnabled: 是否把 pi 当作数据源（右键菜单可切换，持久化到 kun-pet-settings.json）
    piEnabled           = $true
    # 本帧 pi 源是否真的给出了快照（用于来源标签与气泡前缀）
    piActive            = $false
    # pi 当前模型/提供方（DSH 路径拿不到这些信息，只有 pi 会话里有）
    piModel             = ''
    piProvider          = ''
    # 本帧的源标记：'dsh' / 'pi' / 'dsh+pi'，气泡底部据此显示
    agentSource         = 'dsh'
    # 动作速度：0.5 慢 / 1 正常 / 2 快 / 'still' 完全静止（帧与浮动都冻结，气泡照常）
    animSpeed           = 1.0
    # pi 源通道变化（'ext'=扩展状态文件 / 'sessions'=会话尾随 / $null=未生效）打一行日志
    piChannel           = 'init'
    lastApprovalAlertId = $null
    # （v2.4.6：粘性游标改用 $script: 变量，见 Get-StateFromDsh 之后的轮询合并段）
    alertFlashUntil = [datetime]::MinValue
    taskText = ''
    questionText = ''
    # 等待用户介入（权限审批 / 提问选择）：气泡要单独、显眼地提示这些内容。
    # waiting 由轮询写入，暂停时也会照常更新（暂停只冻结小宠动画）。
    waiting         = $false
    waitingKind     = $null      # 'approval' | 'question' | $null
    waitingSeconds  = 0
    questionHeader  = ''
    questionDetail  = ''
    questionOptions = @()
    questionMulti   = $false
    questionKind    = ''         # 'plan-review' = Agent 提交方案等批准
    questionApprove = ''
    questionKey     = ''         # 问题指纹（callId/哈希）：新问题一定重新提醒
    gapPx = -18
    floating = $true
    # ---- 气泡（信息框）配色 ----
    # bubbleTheme: 'light' 浅色(默认) / 'dark' 深色(深底白字) / 'system' 跟随系统 / 'custom' 自定义
    # bubbleBg / bubbleFg: custom 时的底色与文字色（#RRGGBB 或 #AARRGGBB；bubbleFg 留空 = 按底色自动配）
    # 配色只改气泡（信息框），不动小宠形象本身 —— 用户要的是「信息框换个颜色」。
    bubbleTheme = 'light'
    bubbleBg = ''
    bubbleFg = ''
    # ---- 虚拟桌面（Windows 多桌面）----
    # vdMode: 'follow' 跟随所有桌面（切到哪跟到哪，默认）/ 'fixed' 只留在启动时那个桌面 /
    #         'off' 不管理（Windows 默认行为：窗口只在最初那个桌面）
    # 默认 follow：Windows 没有「钉在所有桌面」的 API，跟随是唯一能保持「一直看得见」的做法。
    vdMode = 'follow'
    # vdEnterAnim: 切虚拟桌面时小宠「进场」的过渡动画（Play-DesktopEnterAnimation 用）
    #   'off'      无过渡，直接出现
    #   'simple'   简约淡入（淡入+上浮+微放大）
    #   'bounce'   弹跳出场（默认：缩放带回弹，像 Q 弹地蹦出来）
    #   'run-in'   跑场入场（在窗口内从侧边小跑进来，配走路动画；不越出桌面）
    #   'drop'     空降落地（从上方 1.2 个身位落下，BounceEase 落地弹两下）
    #   'teleport' 传送闪现（关键帧闪烁 + 冲出）
    #   'random'   每次随机挑一个（不含 off）
    # 默认 bounce：轮询跟随先天「晚到」，硬切/淡入都像凭空闪现；
    # 带弹性的出场把「搬过来」的突兀感变成「小宠自己登场」的观感。
    # 所有非 off 样式统一延后 vdEnterDelayMs 登场：等系统桌面滑动收尾，动效不被整屏运动吞掉。
    vdEnterAnim = 'bounce'
    # ---- 随机移动（到处跑）----
    # wanderEnabled: 是否让小宠自己在桌面上溜达（右键菜单开关，持久化）
    # 默认**关**：宠物自己会动是有打扰性的，必须由用户主动开启。
    wanderEnabled = $false
    # pluginAutoHeal: 允许「启动时自动补装 DSH 插件」。默认**关** —— 零插件模式下
    # 桌宠完全靠会话投影缓存（明文 JSON）读任务进展与提问提示，不装任何 DSH 插件；
    # 以后想要桌宠上直接点同意/拒绝（插件通道）的人再手动打开。
    pluginAutoHeal = $false
    wanderTargetX = $null      # 当前目标点（$null = 需要挑一个新的）
    wanderTargetY = $null
    wanderRestUntil = [datetime]::MinValue   # 走到目标后歇到什么时候
    wanderLastDir = 'idle'
    # ---- 临时提示（走气泡，不走弹窗）----
    # 为什么用气泡而不是 MessageBox：实测过（见 docs/internals.md）——
    # WinForms 的 MessageBox **不带 Topmost**，而桌宠本身是 Topmost，
    # 于是那个对话框会出现在**桌宠之下**，可能被挡住；而且它会抢焦点打断你打字。
    # 气泡贴在置顶的桌宠上，天然总在最上层，且不打断任何操作。
    # noticeText 非空时优先显示；noticeUntil 到期自动消失。
    noticeText = ''
    noticeUntil = [datetime]::MinValue
})

$script:tickErrors = 0
function Note-TickError([string]$where, $err) {
    if ($script:tickErrors -lt 25) {
        $script:tickErrors++
        Write-Log ("{0} error: {1}" -f $where, $err.Exception.Message)
    }
}

# ---------------- 后台任务（所有不能在 UI 线程上做的 I/O 统一走这里）----------------
# 背景（实测踩过的坑）：DispatcherTimer 的回调跑在 UI 线程，里面任何同步网络 I/O
# 都会把桌宠整个冻住——气泡不重绘、点不动，正是「宠物完全静止、操作不了」的
# 一种来源。检查更新最初就是同步联网（冻 ~10 秒），后来「执行更新」又重蹈覆辙
# （下载替换 11 个文件期间全冻结）。这里的模式：UI 线程只登记任务，真正的 I/O
# 跑在独立 runspace；完成的任务由轮询定时器把结果交回 UI 线程执行回调。
$script:bgOps = New-Object System.Collections.ArrayList
function Start-BgOp([scriptblock]$body, $bgArgs, [scriptblock]$onDone, [string]$where) {
    try {
        $ps = [powershell]::Create()
        [void]$ps.AddScript([string]$body)
        foreach ($a in @($bgArgs)) { [void]$ps.AddArgument($a) }
        $handle = $ps.BeginInvoke()
        [void]$script:bgOps.Add(@{ ps = $ps; handle = $handle; onDone = $onDone; where = $where })
    } catch {
        Note-TickError $where $_
    }
}

# ---------------- 素材加载 ----------------
$script:pets = @()
$script:sheetCache = @{}
$script:sheetFailures = @{}

function Load-PetSheet([int]$petIndex) {
    if ($petIndex -lt 0 -or $petIndex -ge $script:pets.Count) { return $null }
    $pet = $script:pets[$petIndex]
    if ($script:sheetCache.ContainsKey($pet.Sheet)) { return $script:sheetCache[$pet.Sheet] }
    # 失败同样缓存：否则每个动画帧都会重试解码一次（WebP 在无 WIC 编解码器时必失败）
    if ($script:sheetFailures.ContainsKey($pet.Sheet)) { return $null }
    $stream = $null
    try {
        # 用文件流而非 Uri：避免相对路径被当成非法 scheme；OnLoad 后即可关闭流
        $stream = [System.IO.File]::OpenRead($pet.Sheet)
        $decoder = [System.Windows.Media.Imaging.BitmapDecoder]::Create(
            $stream,
            [System.Windows.Media.Imaging.BitmapCreateOptions]::PreservePixelFormat,
            [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad)
        $frame = $decoder.Frames[0]
        $frame.Freeze()
        $layout = Get-SheetLayout $pet
        # 每行可用帧（跳过末尾空帧）：不做这一步的话，动画会走到全透明的格子上，
        # 小宠就会周期性「消失一瞬」= 频闪。
        $usable = $null
        if ($script:spriteScanAvailable) {
            try {
                $conv = [System.Windows.Media.Imaging.FormatConvertedBitmap]::new(
                    $frame, [System.Windows.Media.PixelFormats]::Bgra32, $null, 0)
                $pw = [int]$conv.PixelWidth; $ph = [int]$conv.PixelHeight
                $stride = $pw * 4
                $buf = New-Object byte[] ($stride * $ph)
                $conv.CopyPixels($buf, $stride, 0)
                $usable = [KunPet.SpriteScan]::UsableCols($buf, $stride, $pw, $ph, [int]$layout.cols, [int]$layout.rows)
            } catch {
                Note-TickError 'sprite-scan' $_
                $usable = $null
            }
        }
        if ($null -eq $usable) {
            # 扫描不可用：退化成「整行 8 列」（旧行为），至少不改变可用性
            $cols = [int]$layout.cols; $rows = [int]$layout.rows
            $usable = New-Object 'int[][]' $rows
            for ($ri = 0; $ri -lt $rows; $ri++) { $usable[$ri] = [int[]](0..($cols - 1)) }
        }
        $entry = @{ bitmap = $frame; layout = $layout; usable = $usable }
        $script:sheetCache[$pet.Sheet] = $entry
        $framesPerRow = @()
        foreach ($u in $usable) { $framesPerRow += $u.Count }
        Write-Log ("sheet loaded: {0} ({1}x{2}, {3}x{4} grid, frames/row: {5})" -f $pet.Sheet, $frame.PixelWidth, $frame.PixelHeight, $layout.cols, $layout.rows, ($framesPerRow -join ','))
        return $entry
    } catch {
        # WPF 原生不支持 WebP：加载失败即回退内置矢量形象，并记入失败缓存
        $script:sheetFailures[$pet.Sheet] = $_.Exception.Message
        Write-Log ("sheet load failed ({0}): {1}" -f $pet.Sheet, $_.Exception.Message)
        return $null
    } finally {
        if ($stream) { try { $stream.Dispose() } catch { } }
    }
}

function Test-PetLoadable([int]$petIndex) {
    # 素材是否真的能渲染（WebP 缺编解码器、文件损坏时不能）。
    # 复用 Load-PetSheet 的成功/失败缓存，因此重复调用不会重复解码。
    if ($petIndex -lt 0 -or $petIndex -ge $script:pets.Count) { return $false }
    return [bool](Load-PetSheet $petIndex)
}

function Set-PetSelection([int]$idx, [bool]$persist) {
    # 统一切换素材形态的唯一入口：调用方只需给「素材下标」，-1 = 内置形象。
    if ($idx -ge 0 -and $idx -lt $script:pets.Count -and (Test-PetLoadable $idx)) {
        $state.petMode = 'sprite'
        $state.petIndex = $idx
        $state.petId = [string]$script:pets[$idx].Id
    } else {
        # 显式选「内置形象」：用 'builtin' 记录，避免被当成「没保存过」而在下次启动回落
        $state.petMode = 'vector'
        $state.petIndex = -1
        $state.petId = 'builtin'
    }
    # 换了形象：帧缓存失效，否则会沿用上一个素材的裁剪结果
    $script:lastFrameKey = ''
    Show-PetFrame $state.action
    Rebuild-PetMenu
    if ($persist) { Save-Settings }
}

function Show-PetFrame([string]$action) {
    $sheetEntry = $null
    if ($state.petMode -eq 'sprite') { $sheetEntry = Load-PetSheet $state.petIndex }
    if (-not $sheetEntry) {
        # 内置矢量形象（含素材临时加载失败时的兜底）
        if ($vectorPet.Visibility -ne 'Visible') { $vectorPet.Visibility = 'Visible' }
        if ($sheetPetEl.Visibility -ne 'Collapsed') { $sheetPetEl.Visibility = 'Collapsed' }
        if ([double]$petShellEl.Width -ne 140 -or [double]$petShellEl.Height -ne 140) {
            $petShellEl.Width = 140
            $petShellEl.Height = 140
        }
        return
    }
    try {
        $layout = $sheetEntry.layout
        $cols = [int]$layout.cols
        $cellW = [int]$layout.cellW
        $cellH = [int]$layout.cellH
        $row = Get-ActionRow $action
        $maxRow = [int]$layout.rows - 1
        if ($row -gt $maxRow) { $row = $maxRow }
        # 只在该行真正有内容的列之间循环（素材末尾的空帧会让小宠一闪一闪）
        $usableCols = $null
        if ($sheetEntry.ContainsKey('usable') -and $sheetEntry.usable) {
            $usableCols = $sheetEntry.usable[$row]
        }
        if ($null -eq $usableCols -or $usableCols.Count -eq 0) { $usableCols = [int[]](0..([int]$layout.cols - 1)) }
        $col = [int]$usableCols[[int]($state.frame % $usableCols.Count)]
        if ($col -ge $cols) { $col = $cols - 1 }

        # 同一帧不重复解码；帧号变化才重建 CroppedBitmap（避免每帧新建造成内存增长）
        $frameKey = '{0}:{1}:{2}' -f $state.petIndex, $row, $col
        if ($script:lastFrameKey -ne $frameKey) {
            $script:lastFrameKey = $frameKey
            $rect = [System.Windows.Int32Rect]::new(($col * $cellW), ($row * $cellH), $cellW, $cellH)
            $crop = [System.Windows.Media.Imaging.CroppedBitmap]::new($sheetEntry.bitmap, $rect)
            $crop.Freeze()
            $sheetPetEl.Source = $crop
        }

        # 保持素材原始像素尺寸：大小统一由 userScale 缩放层处理，
        # 否则会与缩放层叠加造成双重缩放
        if ([double]$sheetPetEl.Width -ne [double]$cellW) { $sheetPetEl.Width = $cellW }
        if ([double]$sheetPetEl.Height -ne [double]$cellH) { $sheetPetEl.Height = $cellH }
        # 容器尺寸 = 一格素材的尺寸：让布局把整张贴图算进窗口大小。
        # 容器固定 140x140 时贴图（192x208）会溢出布局盒，窗口按布局算尺寸，
        # 于是气泡一窄、窗口一窄，小宠左右就被裁掉一截（气泡宽窄一变就是一次闪）。
        if ([double]$petShellEl.Width -ne [double]$cellW -or [double]$petShellEl.Height -ne [double]$cellH) {
            $petShellEl.Width = [double]$cellW
            $petShellEl.Height = [double]$cellH
        }

        if ($vectorPet.Visibility -ne 'Collapsed') { $vectorPet.Visibility = 'Collapsed' }
        if ($sheetPetEl.Visibility -ne 'Visible') { $sheetPetEl.Visibility = 'Visible' }
    } catch {
        Note-TickError 'sheet-frame' $_
    }
}

function Render-PausedFrame {
    # 暂停时动画不再推进，但仍要把「当前状态」渲染一次：
    # 否则启动时就是暂停的话，气泡会停在初始的 "..."、底部提示为空。
    try {
        $action = [string]$state.action
        if ($ModeToActionMap.ContainsKey([string]$state.mode)) { $action = [string]$ModeToActionMap[[string]$state.mode] }
        if ($state.petMode -eq 'sprite') { Show-PetFrame $action } else { Update-VectorLook $action }
        $bubbleValue = '怎么还不来找我~有事找我'
        if ($BubbleMap.ContainsKey($action)) { $bubbleValue = $BubbleMap[$action] }
        if ($action -eq 'idle' -and $state.mode -eq 'disconnected') { $bubbleValue = $BubbleMap['disconnected'] }
        if ($bubbleTextEl.Text -ne $bubbleValue) { $bubbleTextEl.Text = $bubbleValue }
        $sourceLabel = switch ($state.lastSource) {
            'harness'  { 'Harness 实时' }
            'dsh'      { 'DSH 插件接口' }
            'dsh-file' { 'DSH 插件快照文件' }
            'pi'       { 'pi coding agent' }
            'sessions' { '会话活跃度（兜底）' }
            default    { '未连接' }
        }
        $hintValue = '{0} · 已暂停' -f $sourceLabel
        if ($hintTextEl.Text -ne $hintValue) { $hintTextEl.Text = $hintValue }
    } catch {
        Note-TickError 'paused-render' $_
    }
}

# ---------------- 矢量形象：按状态改写外观 + 视线方向 ----------------
# 画刷/几何体启动时一次性构建，避免每帧 CreateInstance（原实现每帧重建导致 CPU 空转）
$script:brushNormal = [System.Windows.Media.Brush][System.Windows.Media.BrushConverter]::new().ConvertFromString('#3A8FD4')
$script:brushNormalDark = [System.Windows.Media.Brush][System.Windows.Media.BrushConverter]::new().ConvertFromString('#2F7FC4')
$script:brushFailed = [System.Windows.Media.Brush][System.Windows.Media.BrushConverter]::new().ConvertFromString('#D97B7B')
$script:brushFailedDark = [System.Windows.Media.Brush][System.Windows.Media.BrushConverter]::new().ConvertFromString('#C96A6A')
$script:geometryMouthNormal = [System.Windows.Media.Geometry]::Parse('M56,86 q8,8 16,0')
$script:geometryMouthFailed = [System.Windows.Media.Geometry]::Parse('M56,92 q8,-8 16,0')
$script:vectorState = @{ failed = $null; happy = $null; eyeHeight = $null; badge = $null }

# 气泡原色（等待提示结束后要还原）+ 等待提示配色
$script:brushBubble = $bubbleEl.Background
$script:brushBubbleBorder = $bubbleEl.BorderBrush
$script:brushWaitQuestion = [System.Windows.Media.Brush][System.Windows.Media.BrushConverter]::new().ConvertFromString('#FFFFF4DC')
$script:brushWaitQuestionBorder = [System.Windows.Media.Brush][System.Windows.Media.BrushConverter]::new().ConvertFromString('#FFE0A64B')
$script:brushWaitApproval = [System.Windows.Media.Brush][System.Windows.Media.BrushConverter]::new().ConvertFromString('#FFE8F6EA')
$script:brushWaitApprovalBorder = [System.Windows.Media.Brush][System.Windows.Media.BrushConverter]::new().ConvertFromString('#FF4CAF50')
$script:bubbleTint = ''

# ---------------- 气泡（信息框）配色 ----------------
# 需求：信息框颜色要能改 —— 例如换成深色面板那种「深底 + 白字」。
# 调色板的计算放在 kun-pet-ui.ps1（纯函数、可脱离桌宠自测），这里只负责：
# 颜色字符串 → WPF 画刷 → 贴到控件上，并保证「等待提示色」跟着主题一起换。
function ConvertTo-BubbleBrush([string]$hex) {
    if (-not $hex) { return $null }
    try { return [System.Windows.Media.Brush][System.Windows.Media.BrushConverter]::new().ConvertFromString($hex) }
    catch { return $null }
}

# 菜单勾选：菜单在 Load-Settings 之前建，所以这里必须能容错（早调用不报错）
function Update-BubbleMenuChecks {
    try {
        if (-not $script:bubbleItems) { return }
        foreach ($key in @($script:bubbleItems.Keys)) {
            $script:bubbleItems[$key].Checked = ([string]$state.bubbleTheme -eq [string]$key)
        }
    } catch { }
}

function Apply-BubbleTheme([bool]$persist) {
    try {
        if (-not (Get-Command -Name 'Get-BubblePalette' -CommandType Function -ErrorAction SilentlyContinue)) {
            Write-Log 'bubble theme skipped: kun-pet-ui.ps1 helpers missing'
            return
        }
        $pal = Get-BubblePalette ([string]$state.bubbleTheme) ([string]$state.bubbleBg) ([string]$state.bubbleFg)
        if (-not $pal) { return }

        # 先换「每帧都会用到」的原色与等待色：tint 切换时读的就是这几个变量
        $bBg = ConvertTo-BubbleBrush $pal.bg
        $bBorder = ConvertTo-BubbleBrush $pal.border
        $bText = ConvertTo-BubbleBrush $pal.text
        $bSub = ConvertTo-BubbleBrush $pal.sub
        $bHint = ConvertTo-BubbleBrush $pal.hint
        $bWq = ConvertTo-BubbleBrush $pal.waitQuestion
        $bWqB = ConvertTo-BubbleBrush $pal.waitQuestionBorder
        $bWa = ConvertTo-BubbleBrush $pal.waitApproval
        $bWaB = ConvertTo-BubbleBrush $pal.waitApprovalBorder
        if ($bBg) { $script:brushBubble = $bBg }
        if ($bBorder) { $script:brushBubbleBorder = $bBorder }
        if ($bWq) { $script:brushWaitQuestion = $bWq }
        if ($bWqB) { $script:brushWaitQuestionBorder = $bWqB }
        if ($bWa) { $script:brushWaitApproval = $bWa }
        if ($bWaB) { $script:brushWaitApprovalBorder = $bWaB }

        # 立刻按「当前是否在等用户」重画一次，不等下一帧（等待中要保留等待色）
        $tint = [string]$script:bubbleTint
        $bgNow = $script:brushBubble
        $borderNow = $script:brushBubbleBorder
        if ($tint -eq 'approval') { $bgNow = $script:brushWaitApproval; $borderNow = $script:brushWaitApprovalBorder }
        elseif ($tint -eq 'question') { $bgNow = $script:brushWaitQuestion; $borderNow = $script:brushWaitQuestionBorder }
        $bubbleEl.Background = $bgNow
        $bubbleEl.BorderBrush = $borderNow
        $bubbleTailEl.Fill = $bgNow
        $bubbleTailEl.Stroke = $borderNow
        # tint 缓存清空：否则下一帧会认为「配色标签没变」而跳过重画（切主题时正好卡在这里）
        $script:bubbleTint = $null

        if ($bText) { $bubbleTextEl.Foreground = $bText }
        if ($bSub) { $progressTextEl.Foreground = $bSub }
        if ($bHint) { $hintTextEl.Foreground = $bHint }

        Update-BubbleMenuChecks
        Write-Log ('bubble theme: {0} · bg={1} · text={2}' -f [string]$state.bubbleTheme, [string]$pal.bg, [string]$pal.text)
        if ($persist) { Save-Settings }
    } catch {
        Note-TickError 'apply-bubble-theme' $_
    }
}

function Update-VectorLook([string]$action) {
    try {
        $failed = ($action -eq 'failed')
        $happy = ($action -eq 'jumping' -or $action -eq 'waving')

        if ($script:vectorState.failed -ne $failed) {
            $script:vectorState.failed = $failed
            if ($failed) {
                $bodyEllipse.Fill = $script:brushFailed
                $finPathEl.Fill = $script:brushFailedDark
                $tailPathEl.Fill = $script:brushFailedDark
                $mouthPathEl.Data = $script:geometryMouthFailed
            } else {
                $bodyEllipse.Fill = $script:brushNormal
                $finPathEl.Fill = $script:brushNormalDark
                $tailPathEl.Fill = $script:brushNormalDark
                $mouthPathEl.Data = $script:geometryMouthNormal
            }
        }

        if ($script:vectorState.happy -ne $happy) {
            $script:vectorState.happy = $happy
            $eyeVisibility = if ($happy) { 'Collapsed' } else { 'Visible' }
            $eyeLeftEl.Visibility = $eyeVisibility
            $eyeRightEl.Visibility = $eyeVisibility
            $glintLeftEl.Visibility = $eyeVisibility
            $glintRightEl.Visibility = $eyeVisibility
        }

        if (-not $happy) {
            $eyeHeight = if ($action -eq 'review') { 5.0 } else { 13.0 }
            if ($script:vectorState.eyeHeight -ne $eyeHeight) {
                $script:vectorState.eyeHeight = $eyeHeight
                $eyeLeftEl.Height = $eyeHeight
                $eyeRightEl.Height = $eyeHeight
            }
        }

        # 16 向视线：从正上开始顺时针
        $dirIdx = [int]($state.lookIndex % 16)
        $angle = ($dirIdx * 22.5 - 90.0) * [math]::PI / 180.0
        $dx = [math]::Cos($angle) * 2.6
        $dy = [math]::Sin($angle) * 2.2
        [System.Windows.Controls.Canvas]::SetLeft($eyeLeftEl, 45 + $dx)
        [System.Windows.Controls.Canvas]::SetTop($eyeLeftEl, 56 + $dy)
        [System.Windows.Controls.Canvas]::SetLeft($eyeRightEl, 71 + $dx)
        [System.Windows.Controls.Canvas]::SetTop($eyeRightEl, 56 + $dy)
        [System.Windows.Controls.Canvas]::SetLeft($glintLeftEl, 48 + $dx)
        [System.Windows.Controls.Canvas]::SetTop($glintLeftEl, 58 + $dy)
        [System.Windows.Controls.Canvas]::SetLeft($glintRightEl, 74 + $dx)
        [System.Windows.Controls.Canvas]::SetTop($glintRightEl, 58 + $dy)

        $badgeValue = ''
        if ($BadgeMap.ContainsKey($action)) { $badgeValue = $BadgeMap[$action] }
        if ($script:vectorState.badge -ne $badgeValue) {
            $script:vectorState.badge = $badgeValue
            $badgeTextEl.Text = $badgeValue
        }
    } catch {
        Note-TickError 'vector-look' $_
    }
}

# ---------------- 状态来源 ----------------
# 首选：直接读 DSH 的会话投影缓存（明文 JSON，始终可用、无需插件、无需端口）
#       路径 ~/.dsh/storages/session_projcache/sessions/<id>.json
# 次选：插件 HTTP 端点（若已加载，可额外提供“正在执行哪个工具”）
# 兜底：会话目录活跃度
$script:endpointUrl = $Config.StateUrl
$script:endpointCheckedAt = [datetime]::MinValue

function Resolve-EndpointUrl {
    if (((Get-Date) - $script:endpointCheckedAt).TotalSeconds -lt 30) { return $script:endpointUrl }
    $script:endpointCheckedAt = Get-Date
    try {
        $endpointFile = Join-Path $env:USERPROFILE '.dsh\kun-pet-endpoint.json'
        if (Test-Path $endpointFile) {
            $meta = Get-Content -Raw -Path $endpointFile -Encoding UTF8 | ConvertFrom-Json
            if ($meta -and $meta.url) {
                if ($script:endpointUrl -ne [string]$meta.url) { Write-Log ("endpoint discovered: {0}" -f $meta.url) }
                $script:endpointUrl = [string]$meta.url
            }
        }
    } catch { }
    return $script:endpointUrl
}

# PowerShell 5.1 跑在 .NET Framework 上，[datetime]::UnixEpoch 是 .NET 6+ 才有的 API。
# 用固定的纪元参考时间做减法来获取毫秒级时间戳，兼容所有 .NET Framework 版本。
$script:epochRef = [System.DateTime]::new(1970, 1, 1, 0, 0, 0, [System.DateTimeKind]::Utc)

function Get-EpochMs {
    return [int64]((Get-Date).ToUniversalTime() - $script:epochRef).TotalMilliseconds
}

function Get-SessionRowValue($rows, [string]$name) {
    try {
        $row = $rows.$name
        if ($null -eq $row) { return $null }
        return $row.val
    } catch { return $null }
}

function Test-IsSubagentSession($doc) {
    # 子代理会话在 subagent.val.identity 里有 mode（continuable / one-shot）与 label；
    # 主会话的 subagent 行是“子代理清单”（含 childCreatedAt），没有 identity.mode。
    # 必须排除子代理，否则它们干活更新更频繁，会把主任务进展顶掉。
    try {
        $row = $doc.record.rows.subagent
        if ($null -eq $row -or $null -eq $row.val) { return $false }
        $val = $row.val
        if ($null -eq $val.identity) { return $false }
        if ($val.identity.mode) { return $true }
        return $false
    } catch { return $false }
}

# ---- 多会话聚合基础设施 ----
# 桌面桌宠是“全局”的：可能同时有多个任务会话在跑。旧实现只取“最近写入的一个
# 会话文件”，别的会话就算还在进展也会被忽略，表现为“任务在跑却没有气泡提示”。
# 这里改为：扫描全部活跃主会话、逐会话跟踪开关状态、聚合出全局模式与逐任务进展。
$script:docCache = @{}          # 文件路径 -> @{ stamp; doc }，文件没写入就不重复 JSON 解析
$script:docCacheMark = @{}      # 本轮扫描见过的文件（用于裁剪缓存）
$script:sessionOpenPrev = @{}   # 会话 id -> 上一帧是否在跑（逐会话下降沿检测）
$script:sessionWaitSince = @{}  # 会话 id -> 开始等待用户回答的时刻（ms）
$script:completions = @()       # 最近完成事件：@{ at; summary; text }

function Get-SessionDoc($file) {
    $key = [string]$file.FullName
    $stamp = '{0}:{1}' -f $file.LastWriteTimeUtc.Ticks, $file.Length
    $hit = $script:docCache[$key]
    if ($null -ne $hit -and [string]$hit.stamp -eq $stamp) {
        $script:docCacheMark[$key] = $true
        return $hit.doc
    }
    $doc = $null
    try {
        $doc = Get-Content -Raw -Path $file.FullName -Encoding UTF8 | ConvertFrom-Json
    } catch { $doc = $null }
    $script:docCache[$key] = @{ stamp = $stamp; doc = $doc }
    $script:docCacheMark[$key] = $true
    return $doc
}

function Clear-DocCache {
    # 只保留本轮见过的文件，防止长期运行后缓存无限增长
    if ($script:docCache.Count -gt 64) {
        foreach ($key in @($script:docCache.Keys)) {
            if (-not $script:docCacheMark.ContainsKey($key)) { [void]$script:docCache.Remove($key) }
        }
    }
    $script:docCacheMark = @{}
}

function Add-CompletionEvent([double]$atMs, [string]$summary, [string]$text) {
    $script:completions += @{ at = $atMs; summary = $summary; text = $text }
    $kept = @()
    foreach ($c in $script:completions) {
        if (($atMs - [double]$c.at) -le 60000) { $kept += $c }
    }
    $script:completions = $kept
}

function Limit-Text([string]$text, [int]$max) {
    if (-not $text) { return '' }
    $t = $text -replace '\s+', ' '
    $t = $t.Trim()
    if ($t.Length -le $max) { return $t }
    return $t.Substring(0, $max) + '…'
}

# ---------------- pi coding agent 源适配器（可选，fail-soft） ----------------
# 必须放在 Limit-Text / Get-EpochMs / Note-TickError 之后：模块内部要复用它们。
# 单独成文件（而不是内联在这里）是为了能被 tests/ 下的自测脚本直接 dot-source，
# 用夹具驱动纯函数 Get-PiStateFromRecords 做回归，不需要真的起一只桌宠。
# 文件缺失 / 语法不兼容时只记一行日志：DSH 侧功能完全不受影响。
$script:piModuleLoaded = $false
try {
    $script:piModulePath = Join-Path $script:logDir 'kun-pet-pi-source.ps1'
    if (Test-Path -LiteralPath $script:piModulePath) {
        . $script:piModulePath
        $script:piModuleLoaded = $true
        # 用模块自己提供的 setter 写路径，而不是直接赋值 $script:piSessionsRoot：
        # 跨文件写 $script: 变量的作用域解析很微妙，交给模块内的函数写，
        # 读写一定落在同一个作用域里（自测脚本也走同一套入口）。
        Set-PiSourcePaths ([string]$Config.PiSessionsDir) ([string]$Config.PiStateFile)
        # 就绪日志放在设置之后：否则打印的是模块默认路径，排查时会误导
        $piInfo = Get-PiSourceInfo
        $piDirOk = Test-Path -LiteralPath ([string]$piInfo.sessionsRoot)
        Write-Log ('pi source ready: sessions={0} exists={1} stateFile={2}' -f
                   $piInfo.sessionsRoot, $piDirOk, $piInfo.stateFile)
    } else {
        Write-Log ('pi source module not found; pi compatibility disabled ({0})' -f $script:piModulePath)
    }
} catch {
    Write-Log ('pi source module failed to load: ' + $_.Exception.Message)
}

# 没有模块时提供一个永远返回 $null 的同名函数，
# 这样轮询里那句 $piSnap = Get-StateFromPi 不必到处写 if 判断。
if (-not $script:piModuleLoaded -and -not (Get-Command -Name 'Get-StateFromPi' -CommandType Function -ErrorAction SilentlyContinue)) {
    function Get-StateFromPi { return $null }
}

# ---------------- 随机移动（到处跑）的纯函数模块 ----------------
# 与 pi 模块同样单独成文件：几何计算（选点/步进/夹取）是纯函数，
# 可以脱离 WPF 单独自测（tests/test-wander.ps1）。
# 驱动窗口的那部分（Update-Wander）留在本文件，因为它要访问 $window/$state。
$script:wanderModuleLoaded = $false
try {
    $script:wanderModulePath = Join-Path $script:logDir 'kun-pet-wander.ps1'
    if (Test-Path -LiteralPath $script:wanderModulePath) {
        . $script:wanderModulePath
        $script:wanderModuleLoaded = $true
    } else {
        Write-Log ('wander module not found; random movement disabled ({0})' -f $script:wanderModulePath)
    }
} catch {
    Write-Log ('wander module failed to load: ' + $_.Exception.Message)
}

# wander 模块缺失时，拖拽 MouseMove 仍会调用 Convert-PxToDip / Get-DragWindowPos。
# 函数不存在会抛 CommandNotFound，被 drag-move 的 catch 吞掉 → 完全拖不动。
# 这里退化为旧行为（1:1、不夹紧），比「拖不动」稳。
if (-not (Get-Command -Name 'Convert-PxToDip' -CommandType Function -ErrorAction SilentlyContinue)) {
    function Convert-PxToDip([double]$px, [double]$scale) {
        if ($scale -le 0) { return $px }
        return $px
    }
}
if (-not (Get-Command -Name 'Get-ClampedPos' -CommandType Function -ErrorAction SilentlyContinue)) {
    function Get-ClampedPos($bounds, [double]$winW, [double]$winH, [double]$x, [double]$y, [double]$keepPx = 0.0) {
        return @{ x = $x; y = $y }
    }
}
if (-not (Get-Command -Name 'Get-DragWindowPos' -CommandType Function -ErrorAction SilentlyContinue)) {
    function Get-DragWindowPos(
        [double]$startLeft, [double]$startTop,
        [double]$deltaPxX, [double]$deltaPxY,
        [double]$scale,
        $bounds, [double]$winW, [double]$winH, [double]$keepPx = 0.0
    ) {
        $dx = Convert-PxToDip $deltaPxX $scale
        $dy = Convert-PxToDip $deltaPxY $scale
        $dir = 'running-right'
        if ($dx -lt -2.0) { $dir = 'running-left' }
        return @{
            left = ($startLeft + $dx); top = ($startTop + $dy)
            moved = ([math]::Abs($dx) -gt 3.0 -or [math]::Abs($dy) -gt 3.0)
            dir = $dir; deltaX = $dx; deltaY = $dy
        }
    }
}
if (-not (Get-Command -Name 'Get-PetTickPlan' -CommandType Function -ErrorAction SilentlyContinue)) {
    function Get-PetTickPlan($ctx) {
        $dragging = $false; $paused = $false; $menuOpen = $false; $walking = $false
        if ($null -ne $ctx) {
            if ($ctx.ContainsKey('dragging')) { $dragging = [bool]$ctx.dragging }
            if ($ctx.ContainsKey('paused')) { $paused = [bool]$ctx.paused }
            if ($ctx.ContainsKey('menuOpen')) { $menuOpen = [bool]$ctx.menuOpen }
            if ($ctx.ContainsKey('walking')) { $walking = [bool]$ctx.walking }
        }
        $holdSize = ($dragging -or $menuOpen -or $walking)
        return @{
            updateSprite = ((-not $paused) -and (-not $menuOpen))
            updateChrome = (-not $holdSize)
            wander = ((-not $dragging) -and (-not $paused) -and (-not $menuOpen))
            poll = (-not $holdSize)
        }
    }
}

# ---------------- 纯 UI 辅助（可自测） ----------------
# 只放不碰 WPF 对象的纯函数，例如「气泡该显示什么」（含临时提示的优先级与过期）。
# 放模块里是为了能被测试**直接调用产品代码**，而不是在测试里复制一份逻辑
# —— 复制品会随产品代码失真而测试照样全绿。
$script:uiModuleLoaded = $false
try {
    $script:uiModulePath = Join-Path $script:logDir 'kun-pet-ui.ps1'
    if (Test-Path -LiteralPath $script:uiModulePath) {
        . $script:uiModulePath
        $script:uiModuleLoaded = $true
    } else {
        Write-Log ('ui module not found ({0})' -f $script:uiModulePath)
    }
} catch {
    Write-Log ('ui module failed to load: ' + $_.Exception.Message)
}
# 模块缺失时的兜底：至少保证气泡还能按常态显示，不至于整只宠物崩掉
if (-not (Get-Command -Name 'Resolve-BubbleText' -CommandType Function -ErrorAction SilentlyContinue)) {
    function Resolve-BubbleText([string]$normalText, [string]$noticeText, $noticeUntil, $now) {
        return @{ bubble = [string]$normalText; noticeText = [string]$noticeText }
    }
}
if (-not (Get-Command -Name 'Resolve-BubbleVisibility' -CommandType Function -ErrorAction SilentlyContinue)) {
    # 兜底 = 旧行为：气泡常显（宁可多显示也不能因为模块缺失把气泡藏没了）
    function Resolve-BubbleVisibility([bool]$worth, $idleSince, $now, [int]$graceMs = 6000) {
        return @{ visible = $true; idleSince = $null }
    }
}
# 「没话可说」的计时起点（Resolve-BubbleVisibility 在帧间传递的游标）
$script:bubbleIdleSince = $null

# ---------------- 更新模块（检查更新 / 一键更新） ----------------
# 同样单独成文件：版本比较、文件筛选、内容校验、原子替换与回滚都是可自测的逻辑。
$script:updateModuleLoaded = $false
try {
    $script:updateModulePath = Join-Path $script:logDir 'kun-pet-update.ps1'
    if (Test-Path -LiteralPath $script:updateModulePath) {
        . $script:updateModulePath
        $script:updateModuleLoaded = $true
        Set-UpdateSource ([string]$Config.UpdateRawBase)
    } else {
        Write-Log ('update module not found; check-for-update disabled ({0})' -f $script:updateModulePath)
    }
} catch {
    Write-Log ('update module failed to load: ' + $_.Exception.Message)
}

# 版本号以 version.json 为准（与更新源里那份同名文件同构），
# 读不到就用 Config.Version 的兜底值 —— 这样「忘记同步版本号」不会让功能失效。
$script:versionFile = Join-Path $script:logDir 'version.json'
$script:cachedPetVersion = $null
function Get-PetVersion {
    if ($null -ne $script:cachedPetVersion -and $script:cachedPetVersion -ne '') {
        return $script:cachedPetVersion
    }
    try {
        if (Test-Path -LiteralPath $script:versionFile) {
            $m = Get-Content -LiteralPath $script:versionFile -Raw -Encoding UTF8 | ConvertFrom-Json
            $v = Get-ManifestVersion $m
            if ($v) {
                $script:cachedPetVersion = $v
                return $v
            }
        }
    } catch { }
    $script:cachedPetVersion = [string]$Config.Version
    return $script:cachedPetVersion
}

# 【v2.4.4 性能】会话投影缓存扫描节流：Get-ChildItem 160 文件 + 排序 + 活跃文件冷读
# ConvertFrom-Json 都在 UI 线程。缓存由 DSH 秒级重写，1 秒节流对气泡无可感知影响。
$script:harnessScanCache = $null
$script:harnessScanCacheAt = [datetime]::MinValue
$script:harnessScanIntervalMs = 1000
# 真实数据源粘性游标（v2.4.6）：最后一次真实快照的时刻与快照本体。
# 用 $script: 而不是 $state 字段：轮询回调里赋值要落在脚本作用域，$state 只是哈希表。
$script:lastRealSourceAt = Get-Date
$script:lastRealSnap = $null

Function Get-StateFromHarness {
    try {
        # 节流窗口内直接复用上一次扫描结果（含 $null），避免每 500ms 全量列目录
        $now = Get-Date
        if (($now - $script:harnessScanCacheAt).TotalMilliseconds -lt $script:harnessScanIntervalMs) {
            return $script:harnessScanCache
        }
        $script:harnessScanCacheAt = $now
        $files = $null
        try {
            $files = Get-ChildItem -Path $Config.ProjCacheDir -Filter *.json -File -ErrorAction Stop
        } catch { $script:harnessScanCache = $null; return $null }
        if ($null -eq $files) { $script:harnessScanCache = $null; return $null }
        $arr = @($files | Sort-Object LastWriteTime -Descending)
        if ($arr.Count -eq 0) { $script:harnessScanCache = $null; return $null }
        $now = Get-Date
        $nowMs = Get-EpochMs

        # 关注范围：最近 15 分钟写过的会话 + 之前跟踪中的会话（保证收尾边沿能观测到）
        $candidates = @()
        foreach ($f in $arr) {
            $fAgeSec = ($now - $f.LastWriteTime).TotalSeconds
            $tracked = $script:sessionOpenPrev.ContainsKey([string]$f.BaseName)
            if ($fAgeSec -le 900 -or $tracked) { $candidates += $f }
            if ($candidates.Count -ge 24) { break }
        }
        if ($candidates.Count -eq 0) { $script:harnessScanCache = $null; return $null }
        $script:docCacheMark = @{}

        $workingSessions = @()
        $waitingSessions = @()
        $seenIds = @{}
        $anyFresh = $false
        $totalTurns = 0
        $totalSteps = 0

        # ---- 逐会话提取（多会话聚合）----
        foreach ($file in $candidates) {
            $id = [string]$file.BaseName
            $seenIds[$id] = $true
            $doc = Get-SessionDoc $file
            if ($null -eq $doc -or $null -eq $doc.record) { continue }
            if (Test-IsSubagentSession $doc) { continue }
            $rows = $doc.record.rows
            if ($null -eq $rows) { continue }
            $ageSec = ($now - $file.LastWriteTime).TotalSeconds
            if ($ageSec -lt 20) { $anyFresh = $true }

            $turnBoundary = Get-SessionRowValue $rows 'turnBoundary'
            $sessionStats = Get-SessionRowValue $rows 'sessionStats'
            $userQuestions = Get-SessionRowValue $rows 'userQuestions'
            $turnOutline = Get-SessionRowValue $rows 'turnOutline'

            # 是否正在跑（有未结束的轮次 / 未结束的步骤 / 未落地的工具调用）
            $openTurn = $null
            if ($turnBoundary) { $openTurn = $turnBoundary.openTurnStartSeq }
            $openStep = $null
            $pendingCount = 0
            $turns = 0; $steps = 0; $llmMs = 0; $toolMs = 0
            if ($sessionStats) {
                $openStep = $sessionStats.openStep
                # 注意：pendingCalls 常为空对象 {}。PS 5.1 下 @($obj.PSObject.Properties).Count
                # 对空对象会算出 1，必须按“属性名数量”显式统计，否则会误判为仍在运行
                if ($sessionStats.pendingCalls) {
                    $names = @()
                    foreach ($prop in $sessionStats.pendingCalls.PSObject.Properties) {
                        if ($prop.Name -and $prop.Name -notmatch '^PS') { $names += $prop.Name }
                    }
                    $pendingCount = $names.Count
                }
                if ($sessionStats.turns) { $turns = [int]$sessionStats.turns }
                if ($sessionStats.steps) { $steps = [int]$sessionStats.steps }
                if ($sessionStats.llmMs) { $llmMs = [int]$sessionStats.llmMs }
                if ($sessionStats.toolMs) { $toolMs = [int]$sessionStats.toolMs }
            }
            $isRawOpen = (($null -ne $openTurn) -or ($null -ne $openStep) -or ($pendingCount -gt 0))
            # 关键：会话缓存只在有活动时被写入，最后一次快照里的 openStep/openTurn 会
            # 一直保留。因此必须结合“文件新鲜度”判断是否真的在跑，否则任务结束后
            # 桌宠会永久卡在“进行中”。
            # 阈值取 180 秒：既容忍长时间思考/生成长文本时缓存不更新的情况，
            # 又能在 DSH 异常退出后把陈旧的“进行中”收回来。
            $isFresh = ($ageSec -lt 180)
            $isOpen = ($isRawOpen -and $isFresh)

            # 正在等待用户回答的问题（= 需要你介入）。
            # DSH 会话投影里的真实结构（app.asar 中的 userQuestions schema）：
            #   active: [ { callId, state: 'open'|'continued',
            #               questions: [ { id, question, detail?, header?,
            #                              options?: [{label, description?}],
            #                              multiSelect?,
            #                              intent?: {kind:'plan-review', approve} } ] } ]
            # 两个坑：① 问题字段嵌在 questions[] 里（不是直接挂在条目上）；
            # ② state='continued' 表示已经答过、Agent 正在继续，不能再当成等待。
            # 以前这两点都没处理，所以气泡永远只说“Agent 正在等待你的回答”。
            $activeQuestions = @()
            $activeCallIds = @()   # 与 activeQuestions 平行：每个问题所在条目的 callId
            if ($userQuestions -and $userQuestions.questions -and $userQuestions.questions.active) {
                foreach ($entry in @($userQuestions.questions.active)) {
                    if ($null -eq $entry) { continue }
                    $entryState = ''
                    try { if ($entry.state) { $entryState = [string]$entry.state } } catch { }
                    if ($entryState -eq 'continued') { continue }
                    $entryCallId = ''
                    try { if ($entry.callId) { $entryCallId = [string]$entry.callId } } catch { }
                    $nested = @()
                    try { $nested = @($entry.questions) } catch { $nested = @() }
                    if ($nested.Count -eq 0) { $nested = @($entry) }   # 兼容扁平结构
                    foreach ($q in $nested) {
                        if ($null -ne $q) {
                            $activeQuestions += $q
                            $activeCallIds += $entryCallId
                        }
                    }
                }
            }
            $questionText = ''
            $questionHeader = ''
            $questionDetail = ''
            $questionOptions = @()
            $questionMulti = $false
            $questionKind = ''
            $questionApprove = ''
            $questionKey = ''
            if ($activeQuestions.Count -gt 0) {
                $q = $activeQuestions[0]
                # 问题指纹：callId（挂在条目上）优先，取不到就用问题文本哈希。
                # 用途：Update-Alerts 的 key 带上它 —— 同一会话第二次提问（key 相同的
                # 老问题）不再重复喊人，但「新问题」一定会重新提示音 + 托盘通知 + 日志。
                $qCallId = ''
                if ($activeCallIds.Count -gt 0) { $qCallId = [string]$activeCallIds[0] }
                if (-not $qCallId) { try { if ($q.callId) { $qCallId = [string]$q.callId } } catch { } }
                if (-not $qCallId) { try { if ($q.id) { $qCallId = [string]$q.id } } catch { } }
                $questionKey = $qCallId
                if (-not $questionKey) { $questionKey = 'q-' + [string]([math]::Abs((Limit-Text $q.question 60).GetHashCode())) }
                foreach ($field in @('question', 'text', 'prompt', 'title', 'message')) {
                    try {
                        if ($q.$field) { $questionText = [string]$q.$field; break }
                    } catch { }
                }
                if (-not $questionText) { $questionText = 'Agent 正在等待你的回答' }
                try { if ($q.header) { $questionHeader = [string]$q.header } } catch { }
                try { if ($q.detail) { $questionDetail = [string]$q.detail } } catch { }
                try { if ($q.multiSelect) { $questionMulti = [bool]$q.multiSelect } } catch { }
                # intent.kind='plan-review' = Agent 提交了方案等你批准（“选方案”那一类）
                try {
                    if ($q.intent -and $q.intent.kind) {
                        $questionKind = [string]$q.intent.kind
                        if ($q.intent.approve) { $questionApprove = [string]$q.intent.approve }
                    }
                } catch { }
                # 选项：DSH 的 ask_user_question 用 label / description，这里对常见字段名都兼容。
                # 桌面气泡要把「要选什么」列出来，用户不用切回 Harness 才知道。
                foreach ($opt in @($q.options)) {
                    if ($null -eq $opt) { continue }
                    $label = ''
                    foreach ($f in @('label', 'text', 'title', 'value', 'name')) {
                        try { if ($opt.$f) { $label = [string]$opt.$f; break } } catch { }
                    }
                    if (-not $label) { $label = [string]$opt }
                    if (-not $label) { continue }
                    $desc = ''
                    foreach ($f in @('description', 'desc', 'detail')) {
                        try { if ($opt.$f) { $desc = [string]$opt.$f; break } } catch { }
                    }
                    if ($desc) { $questionOptions += ('{0}（{1}）' -f $label, (Limit-Text $desc 22)) }
                    else { $questionOptions += $label }
                }
            }

            # 当前任务（取最近一轮的用户输入）
            $lastPrompt = ''
            if ($turnOutline -and $turnOutline.turns) {
                $allTurns = @($turnOutline.turns)
                if ($allTurns.Count -gt 0) {
                    $lastTurn = $allTurns[$allTurns.Count - 1]
                    if ($lastTurn.prompt) { $lastPrompt = [string]$lastTurn.prompt }
                }
            }

            $totalTurns += $turns
            $totalSteps += $steps

            # ---- 逐会话下降沿：任务结束 ----
            # 必须逐会话记录“上一帧是否在跑”：多会话时若共用一个全局标记，
            # 会把 B 会话的静止误当成 A 会话收尾（误报完成 / 漏报完成都会发生）。
            $prevOpen = $false
            if ($script:sessionOpenPrev.ContainsKey($id)) { $prevOpen = [bool]$script:sessionOpenPrev[$id] }
            $script:sessionOpenPrev[$id] = $isOpen
            if ($prevOpen -and -not $isOpen) {
                $summary = '· {0} 轮 / {1} 步 · 模型 {2}s · 工具 {3}s' -f $turns, $steps,
                    [math]::Round($llmMs / 1000.0, 1), [math]::Round($toolMs / 1000.0, 1)
                Add-CompletionEvent $nowMs $summary (Limit-Text $lastPrompt 40)
            }

            if ($activeQuestions.Count -gt 0) {
                if (-not $script:sessionWaitSince.ContainsKey($id) -or [double]$script:sessionWaitSince[$id] -le 0) {
                    $script:sessionWaitSince[$id] = [double]$nowMs
                }
                $waitingSessions += @{
                    id      = $id
                    text    = (Limit-Text $questionText 60)
                    header  = (Limit-Text $questionHeader 20)
                    detail  = (Limit-Text $questionDetail 40)
                    options = @($questionOptions | Select-Object -First 6)
                    multi   = [bool]$questionMulti
                    kind    = [string]$questionKind
                    approve = (Limit-Text $questionApprove 16)
                    qkey    = [string]$questionKey
                    since   = [double]$script:sessionWaitSince[$id]
                }
            } elseif ($script:sessionWaitSince.ContainsKey($id)) {
                $script:sessionWaitSince[$id] = 0
            }

            if ($isOpen) {
                $workingSessions += @{
                    id     = $id
                    prompt = (Limit-Text $lastPrompt 60)
                    turns  = $turns
                    steps  = $steps
                }
            }
        }

        # 从磁盘消失的会话不再跟踪（其收尾边沿早已在文件变旧阶段观测到）
        foreach ($k in @($script:sessionOpenPrev.Keys)) {
            if (-not $seenIds.ContainsKey($k)) {
                [void]$script:sessionOpenPrev.Remove($k)
                [void]$script:sessionWaitSince.Remove($k)
            }
        }
        Clear-DocCache

        # ---- 模式判定（多会话聚合）----
        # 优先级：等待回答 > 有任务在跑 > 刚完成 > 收尾 > 待机。
        # 关键：只要还有任何一个任务在跑，就必须显示“进行中”与逐任务进展，
        # 不允许被其他会话的完成/收尾顶掉。
        $mode = 'idle'
        $waitingKind = $null
        $waitingSeconds = 0
        $questionOut = ''
        $questionHeaderOut = ''
        $questionDetailOut = ''
        $questionOptionsOut = @()
        $questionMultiOut = $false
        $questionKindOut = ''
        $questionApproveOut = ''
        $questionKeyOut = ''
        $waitingCount = 0

        if ($waitingSessions.Count -gt 0) {
            $mode = 'waiting'
            $waitingKind = 'question'
            $primaryWait = $waitingSessions[0]
            foreach ($w in $waitingSessions) {
                if ([double]$w.since -lt [double]$primaryWait.since) { $primaryWait = $w }
            }
            $questionOut = [string]$primaryWait.text
            if ($primaryWait.ContainsKey('header')) { $questionHeaderOut = [string]$primaryWait.header }
            if ($primaryWait.ContainsKey('detail')) { $questionDetailOut = [string]$primaryWait.detail }
            if ($primaryWait.ContainsKey('options')) { $questionOptionsOut = @($primaryWait.options) }
            if ($primaryWait.ContainsKey('multi')) { $questionMultiOut = [bool]$primaryWait.multi }
            if ($primaryWait.ContainsKey('kind')) { $questionKindOut = [string]$primaryWait.kind }
            if ($primaryWait.ContainsKey('approve')) { $questionApproveOut = [string]$primaryWait.approve }
            if ($primaryWait.ContainsKey('qkey')) { $questionKeyOut = [string]$primaryWait.qkey }
            $waitingCount = $waitingSessions.Count
            $waitingSeconds = [int](($nowMs - [double]$primaryWait.since) / 1000)
        } elseif ($workingSessions.Count -gt 0) {
            $mode = 'working'
        } else {
            $lastDone = $null
            foreach ($c in $script:completions) {
                if ($null -eq $lastDone -or [double]$c.at -gt [double]$lastDone.at) { $lastDone = $c }
            }
            $sinceCompleted = -1
            if ($null -ne $lastDone) { $sinceCompleted = $nowMs - [double]$lastDone.at }
            if ($null -ne $lastDone -and $sinceCompleted -ge 0 -and $sinceCompleted -lt 5000) {
                $mode = 'celebrating'
            } elseif ($anyFresh) {
                $mode = 'review'
            } else {
                $mode = 'idle'
            }
        }

        # 最近一次完成（供提醒与摘要使用）
        $completedAt = 0
        $lastSummary = $null
        $lastDoneText = ''
        foreach ($c in $script:completions) {
            if ([double]$c.at -gt $completedAt) {
                $completedAt = [double]$c.at
                $lastSummary = [string]$c.summary
                $lastDoneText = [string]$c.text
            }
        }

        # ---- 文案与进展行（气泡内容）----
        $message = '待机中'
        $detail = ''
        $taskText = ''
        $progressLines = @()
        if ($mode -eq 'waiting') {
            if ($waitingCount -gt 1) {
                $message = '需要你回答：{0} 个任务在等你' -f $waitingCount
            } else {
                $message = '需要你回答：' + (Limit-Text $questionOut 60)
            }
            foreach ($w in $waitingSessions) {
                $progressLines += ('· ' + (Limit-Text ([string]$w.text) 40))
            }
            if ($progressLines.Count -gt 3) {
                $progressLines = @($progressLines[0..2])
                $progressLines += ('… 共 {0} 个任务等待回答' -f $waitingCount)
            }
        } elseif ($mode -eq 'working') {
            if ($workingSessions.Count -eq 1) {
                $w = $workingSessions[0]
                $taskText = [string]$w.prompt
                $message = '进行中：' + (Limit-Text $taskText 46)
                $detail = '{0} 轮 / {1} 步' -f [int]$w.turns, [int]$w.steps
                $progressLines += ('正在处理：' + (Limit-Text $taskText 40) + ' · ' + $detail)
            } else {
                $message = '{0} 个任务进行中' -f $workingSessions.Count
                $detail = '共 {0} 轮 / {1} 步' -f $totalTurns, $totalSteps
                foreach ($w in $workingSessions) {
                    $line = '· ' + (Limit-Text ([string]$w.prompt) 36)
                    $line += ('（{0} 轮 / {1} 步）' -f [int]$w.turns, [int]$w.steps)
                    $progressLines += $line
                }
                if ($progressLines.Count -gt 3) {
                    $progressLines = @($progressLines[0..2])
                    $progressLines += ('… 共 {0} 个任务进行中' -f $workingSessions.Count)
                }
            }
        } elseif ($mode -eq 'review') {
            $message = '收尾中…'
            $progressLines = @('收尾中…')
        } elseif ($mode -eq 'celebrating') {
            $message = '任务结束 ✓'
            if ($lastSummary) { $message = $message + ' ' + [string]$lastSummary }
            if ($lastDoneText) {
                $progressLines += ('完成：' + $lastDoneText)
                if ($lastSummary) { $progressLines += ([string]$lastSummary) }
            } elseif ($lastSummary) {
                $progressLines += ([string]$lastSummary)
            }
        }

        # seq 用“轮次+步骤+任务数+模式”做指纹：
        # 不能用 ageSec（每帧都在变），否则 Set-Mode 每帧都被调用、modeStart 被反复重置，
        # 底部“已 Ns”永远显示 0，状态也就无法稳定停留。
        $modeWeight = 5
        if ($mode -eq 'waiting') { $modeWeight = 1 }
        elseif ($mode -eq 'working') { $modeWeight = 2 }
        elseif ($mode -eq 'celebrating') { $modeWeight = 3 }
        elseif ($mode -eq 'review') { $modeWeight = 4 }
        $seqFingerprint = [int](($totalTurns * 100000) + ($totalSteps * 10) + ($workingSessions.Count * 6) + ($waitingSessions.Count * 3) + $modeWeight)

        # 【v2.4.6 修闪】成功结果必须写节流缓存：v2.4.4 只在三个空出口写了，
        # 成功出口漏写 —— 节流窗口内返回 $null，外层粘性逻辑只好合成缺 progressLines
        # 的瘦快照，气泡第二行被改写成「进行中…」，下一轮真扫描又写回详情行，
        # 如此每 500ms 翻一次 = 用户看到的一闪一闪。
        $result = @{
            mode           = $mode
            seq            = $seqFingerprint
            source         = 'harness'
            message        = $message
            waiting        = ($waitingSessions.Count -gt 0)
            waitingKind    = $waitingKind
            waitingCount   = $waitingCount
            waitingSeconds = $waitingSeconds
            runningAgents  = $workingSessions.Count
            toolCount      = $totalSteps
            lastTool       = $null
            lastSummary    = $lastSummary
            completedAt    = $completedAt
            failureCount   = 0
            taskText       = (Limit-Text $taskText 60)
            questionText   = (Limit-Text $questionOut 60)
            questionHeader = $questionHeaderOut
            questionDetail = $questionDetailOut
            questionOptions = @($questionOptionsOut)
            questionMulti  = [bool]$questionMultiOut
            questionKind   = $questionKindOut
            questionApprove = $questionApproveOut
            questionKey    = $questionKeyOut
            detail         = $detail
            progressLines  = $progressLines
        }
        $script:harnessScanCache = $result
        return $result
    } catch {
        Note-TickError 'harness-state' $_
        return $null
    }
}

$script:dshBackoffUntil = [datetime]::MinValue

# 插件状态快照文件（host 半区的第二通道）：HTTP 路由注册不上/端口不通时，
# 桌宠仍然能从这份 JSON 里读到 waiting / pendingApprovals，气泡照常提示。
$script:stateFilePath = Join-Path $env:USERPROFILE '.dsh\kun-pet-state.json'
$script:stateFileFreshSec = 30

# 把插件快照（HTTP 响应体或状态文件内容）映射成桌宠内部快照，两个通道共用
function Convert-DshSnapshot($resp, [string]$source) {
    if ($null -eq $resp) { return $null }
    if (-not $resp.mode) { return $null }
    $lastToolValue = $null
    if ($resp.lastTool) { $lastToolValue = [string]$resp.lastTool }
    $waitingKindValue = $null
    if ($resp.waitingKind) { $waitingKindValue = [string]$resp.waitingKind }
    $msgText = [string]$resp.message
    $approvals = @()
    if ($resp.pendingApprovals) { $approvals = @($resp.pendingApprovals) }
    return @{
        mode           = [string]$resp.mode
        seq            = [int]$resp.seq
        source         = $source
        message        = $msgText
        progressLines  = @($msgText)
        waiting        = [bool]$resp.waiting
        waitingKind    = $waitingKindValue
        waitingCount   = [int]$resp.waitingCount
        waitingSeconds = [int]$resp.waitingSeconds
        runningAgents  = [int]$resp.runningAgents
        toolCount      = [int]$resp.toolCount
        lastTool       = $lastToolValue
        lastSummary    = [string]$resp.lastSummary
        completedAt    = [double]$resp.completedAt
        failureCount   = [int]$resp.failureCount
        taskText       = ''
        questionText   = ''
        pendingApprovals = $approvals
        approvalChannel = 'http'
    }
}

# 【v2.4.4 性能】HTTP 通道整体挪到后台 runspace。
# 背景（实测）：Invoke-RestMethod 每次调用都要新建连接（PS 5.1 无连接复用），
# 端点响应稍慢（>50ms）UI 线程就顿一下；端点不在时第一次要白等满超时（原 2 秒），
# 表现就是「宠物动着动着停一下，像卡住了」。现在：UI 线程只读缓存快照，
# 真正的 HTTP 跑在 Start-BgOp 的后台 runspace 里，完成后把结果交回 UI 线程。
$script:dshHttpSnap = $null            # 后台拉到的最新快照（UI 线程只读）
$script:dshHttpSnapAt = [datetime]::MinValue      # 快照成功获取的时刻（新鲜度判断）
$script:dshHttpRefreshAt = [datetime]::MinValue   # 上次发起后台刷新的时刻
$script:dshHttpInFlight = $false       # 防止上一轮还没回来又派新一轮
$script:dshHttpIntervalMs = 2000       # 后台刷新节流：插件端点 1 秒内多次变化也只 2 秒一拉

# 后台执行体：自包含（不引用主脚本的任何函数/变量 —— runspace 是空的）。
# 参数：$url。返回： @{ ok; resp; error }（resp 已是 PSCustomObject）。
$script:dshHttpFetchBody = {
    param([string]$url)
    try {
        $resp = Invoke-RestMethod -Uri $url -TimeoutSec 2 -UseBasicParsing -ErrorAction Stop
        return @{ ok = $true; resp = $resp; error = '' }
    } catch {
        return @{ ok = $false; resp = $null; error = $_.Exception.Message }
    }
}

# UI 侧入口：节流地派后台任务；结果由 bgOps 收尾回调写进 $script:dshHttpSnap。
function Start-DshHttpRefresh {
    if ($script:dshHttpInFlight) { return }
    $now = Get-Date
    if (($now - $script:dshHttpRefreshAt).TotalMilliseconds -lt $script:dshHttpIntervalMs) { return }
    # 端点退避期间不派任务（退避逻辑保留：端点不在时别白白打网络）
    if ($now -lt $script:dshBackoffUntil) { return }
    $url = Resolve-EndpointUrl
    if (-not $url) { return }
    $script:dshHttpRefreshAt = $now
    $script:dshHttpInFlight = $true
    Start-BgOp $script:dshHttpFetchBody @($url) {
        param($result, $errText)
        $script:dshHttpInFlight = $false
        if ($null -ne $result -and $result.ok) {
            $script:dshBackoffUntil = [datetime]::MinValue
            $script:dshHttpSnap = (Convert-DshSnapshot $result.resp 'dsh')
            $script:dshHttpSnapAt = Get-Date
        } else {
            # 失败：**不清空旧快照**（保留上一次成功的数据继续显示）+ 退避重试。
            # 【v2.4.5 修闪】清空会让来源标签在「Harness 实时 ↔ 会话活跃度（兜底）」之间
            # 翻转，气泡文字跟着变，SizeToContent 窗口每几秒重排 = 用户看到的一闪一闪。
            # 旧快照超过 15 秒仍没成功才真正弃用（Get-StateFromDshHttp 里按时间判断）。
            $script:dshBackoffUntil = (Get-Date).AddSeconds(3)
            if ($errText) { Write-Log ('dsh http: ' + $errText) }
        }
    } 'dsh-http'
}

function Get-StateFromDshHttp {
    # 只返回后台已拉到的缓存快照；刷新由 Start-DshHttpRefresh 触发（UI 线程零网络 I/O）。
    # 快照超过 15 秒没刷新视为失效（插件真的退出了），否则一直沿用旧值 ——
    # 短暂失败时显示略旧的状态远好过标签来回翻转（那才是用户看得见的 bug）。
    if ($null -ne $script:dshHttpSnap) {
        $ageMs = ((Get-Date) - $script:dshHttpSnapAt).TotalMilliseconds
        if ($ageMs -gt 15000) { $script:dshHttpSnap = $null }
    }
    return $script:dshHttpSnap
}

# 文件通道：只在快照还新鲜时采信（插件每次状态变化都会重写它；
# 等审批时秒数每秒在变，所以等待期间一定是新鲜的；DSH 崩了留下的陈旧文件会被忽略）
# 【v2.4.13 性能】先比对文件指纹（大小+mtime），没变化就直接复用上次结果
# （包括「陈旧→$null」这个结论）：插件空闲时文件长期不变，轮询每 500ms 一次的
# 读文件 + ConvertFrom-Json 全部省掉；只有文件真的被重写才重新解析。
$script:dshFileCacheKey = ''
$script:dshFileCacheSnap = $null
function Get-StateFromDshFile {
    try {
        if (-not (Test-Path -LiteralPath $script:stateFilePath)) { return $null }
        $fi = Get-Item -LiteralPath $script:stateFilePath -ErrorAction Stop
        $fkey = '{0}|{1}' -f $fi.Length, $fi.LastWriteTimeUtc.Ticks
        if ($fkey -eq $script:dshFileCacheKey) { return $script:dshFileCacheSnap }
        $resp = Get-Content -LiteralPath $script:stateFilePath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($null -eq $resp) {
            $script:dshFileCacheKey = $fkey; $script:dshFileCacheSnap = $null
            return $null
        }
        $updatedAt = 0
        try { if ($resp.updatedAt) { $updatedAt = [int64]$resp.updatedAt } } catch { $updatedAt = 0 }
        $fresh = $false
        if ($updatedAt -gt 0) {
            $ageSec = ((Get-Date).ToUniversalTime() - $script:epochRef).TotalMilliseconds - $updatedAt
            $fresh = ($ageSec -ge -5000 -and $ageSec -lt ($script:stateFileFreshSec * 1000))
        } else {
            $ageSec = ((Get-Date) - $fi.LastWriteTime).TotalSeconds
            $fresh = ($ageSec -lt $script:stateFileFreshSec)
        }
        if (-not $fresh) {
            $script:dshFileCacheKey = $fkey; $script:dshFileCacheSnap = $null
            return $null
        }
        $snap = Convert-DshSnapshot $resp 'dsh-file'
        if ($null -ne $snap) { $snap.approvalChannel = 'file' }
        $script:dshFileCacheKey = $fkey
        $script:dshFileCacheSnap = $snap
        return $snap
    } catch { return $null }
}

function Get-StateFromDsh {
    # 先确保后台刷新在跑（节流 2s 一次，UI 线程零阻塞），再用缓存快照
    Start-DshHttpRefresh
    $snap = Get-StateFromDshHttp
    if ($null -ne $snap) { return $snap }
    return (Get-StateFromDshFile)
}

function Get-StateFromSessions {
    try {
        $newest = Get-ChildItem -Path $Config.SessionsDir -Recurse -File -ErrorAction Stop |
                  Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($null -eq $newest) { return $null }
        $ageSec = ((Get-Date) - $newest.LastWriteTime).TotalSeconds
        if ($ageSec -lt 30)  { return @{ mode = 'working'; source = 'sessions' } }
        if ($ageSec -lt 120) { return @{ mode = 'review';  source = 'sessions' } }
        return @{ mode = 'idle'; source = 'sessions' }
    } catch { return $null }
}

# ---------------- 待审批操作：桌宠上直接同意 / 拒绝 ----------------
# 插件端点 /kun-pet/state 的 pendingApprovals 列出等待确认的权限请求；
# 点按钮把决策 POST 到 /kun-pet/approval（与 GUI 弹窗竞速，谁先操作听谁的）。
# 两种情况只提示、不显示按钮（点了也送不出去，显示按钮只会误导）：
#   1) 只有文件通道（插件状态快照 /kun-pet-state.json）可用；
#   2) 插件已经把这次请求交给了 Harness（answerable=false），由网页端那只确认框负责。
function Update-ApprovalPanel($dshSnap) {
    try {
        $items = @()
        $channel = $null
        if ($null -ne $dshSnap -and $dshSnap.ContainsKey('pendingApprovals')) {
            $items = @($dshSnap.pendingApprovals)
            if ($dshSnap.ContainsKey('approvalChannel') -and $dshSnap.approvalChannel) {
                $channel = [string]$dshSnap.approvalChannel
            }
        }
        $state.approvalItems = $items
        $state.approvalChannel = $channel
        # answerable 缺省（老版本插件没有这个字段）= 还能在桌宠上答
        $canAnswer = $true
        if ($items.Count -gt 0) {
            try { if ($null -ne $items[0].answerable) { $canAnswer = [bool]$items[0].answerable } } catch { $canAnswer = $true }
        }
        $state.approvalAnswerable = $canAnswer
        $visible = ($items.Count -gt 0 -and $channel -eq 'http' -and $canAnswer)
        $targetVis = if ($visible) { 'Visible' } else { 'Collapsed' }
        if ([string]$approvalBorderEl.Visibility -ne $targetVis) { $approvalBorderEl.Visibility = $targetVis }
        if ($items.Count -eq 0) {
            $state.lastApprovalAlertId = $null
            return
        }
        $first = $items[0]
        $text = '需要你确认：{0}' -f [string]$first.toolName
        if ($items.Count -gt 1) { $text += ('（共 {0} 个待确认）' -f $items.Count) }
        $reason = ''
        try { if ($first.reason) { $reason = [string]$first.reason } } catch { }
        if ($reason) { $text += ("`n" + (Limit-Text $reason 40)) }
        if ($channel -ne 'http') { $text += "`n" + '切回 Harness 窗口点「同意 / 拒绝」' }
        elseif (-not $canAnswer) { $text += "`n" + 'Harness 已弹出确认框，去窗口里点' }
        if ($approvalTextEl.Text -ne $text) { $approvalTextEl.Text = $text }
        # 新的待确认请求：提示音 + 托盘通知 + 抢置顶（同一请求只喊一次）
        $firstId = [string]$first.id
        if ($state.lastApprovalAlertId -ne $firstId) {
            $state.lastApprovalAlertId = $firstId
            Play-Tones -freqs @(880, 1174.7, 880) -durMs 160 -gapMs 130
            try {
                $hint = if ($channel -eq 'http' -and $canAnswer) { '可在桌宠上直接同意 / 拒绝：' } else { '请切回 Harness 窗口确认：' }
                $notify.ShowBalloonTip(6000, '⚠ 需要你确认',
                    ($hint + [string]$first.toolName),
                    [System.Windows.Forms.ToolTipIcon]::Warning)
            } catch { }
            try { $window.Topmost = $false; $window.Topmost = $true } catch { }
            $state.alertFlashUntil = (Get-Date).AddSeconds(6)
            Write-Log ('approval pending: {0} via {1}' -f [string]$first.toolName, $(if ($channel) { $channel } else { '?' }))
        }
    } catch {
        Note-TickError 'approval-panel' $_
    }
}

function Send-ApprovalDecision([string]$decision) {
    try {
        $items = @($state.approvalItems)
        if ($items.Count -eq 0) { return }
        $first = $items[0]
        $id = [string]$first.id
        # 即时反馈 + 乐观移除当前项（下一轮轮询与真源对齐），不再等 POST 回来
        $state.approvalItems = @($items | Select-Object -Skip 1)
        if (@($state.approvalItems).Count -eq 0) {
            $approvalBorderEl.Visibility = 'Collapsed'
            $state.lastApprovalAlertId = $null
        }
        if ($decision -eq 'allowed-once') { Set-Action 'jumping' 1200 } else { Set-Action 'waving' 1200 }
        Play-Tones -freqs @(660, 880) -durMs 90 -gapMs 90
        Write-Log ('approval {0}: {1} ({2})' -f $decision, [string]$first.toolName, $id)
        # POST 丢后台：原来在 UI 线程同步发（超时 2 秒），端点 hang 时一点按钮桌宠就冻住。
        # 结果只用于记一行日志，没有必须等它的 UI 逻辑。
        # （onDone 在 UI 线程的独立作用域里执行，拿不到本函数的局部变量，
        #   所以 id 要先放到 script 作用域再传进去。）
        $base = (Resolve-EndpointUrl) -replace '/kun-pet/state$', ''
        $postBody = (@{ id = $id; decision = $decision } | ConvertTo-Json)
        $script:lastApprovalPostId = $id
        Start-BgOp {
            param($url, $body)
            return (Invoke-RestMethod -Uri $url -Method Post -ContentType 'application/json; charset=utf-8' -Body $body -TimeoutSec 2)
        } @(($base + '/kun-pet/approval'), $postBody) {
            param($result, $errText)
            if ($errText) {
                Write-Log ('approval send failed: ' + $errText)
                return
            }
            try { if ($result -and $result.ok -eq $false) { Write-Log ('approval already handled: ' + [string]$script:lastApprovalPostId) } } catch { }
        } 'approval-send'
    } catch {
        Note-TickError 'approval-send' $_
        Write-Log ('approval send failed: ' + $_.Exception.Message)
    }
}

# ---------------- 大小 / 缩放（用户可自定义） ----------------
# 缩放作用在独立的 userScale 层，与动画脉冲（petScale）相乘叠加，
# 因此动画不会再覆盖用户设置的大小。
$script:scaleMin = 0.25
$script:scaleMax = 3.0
$script:settingsFile = Join-Path $script:logDir 'kun-pet-settings.json'
$script:sizeItems = @()

function Update-SizeMenuChecks {
    try {
        foreach ($item in $script:sizeItems) {
            $target = [double]$item.Tag
            $item.Checked = ([math]::Abs([double]$state.scale - $target) -lt 0.001)
        }
    } catch { }
}

function Save-Settings {
    try {
        $payload = @{
            scale   = [double]$state.scale
            # petId 是恢复上次形象的关键：'builtin'=内置形象，素材 id=已装素材，'none'=从未选择过
            petId   = [string]$state.petId
            petMode = [string]$state.petMode
            paused  = [bool]$state.paused
            gapPx   = [int]$state.gapPx
            floating = [bool]$state.floating
            multiMode = [string]$state.multiTaskMode
            rotateSec = [int]$state.rotateSec
            # pi 兼容开关：默认开。存的就是「是否启用」，读的时候用 $null -ne 判断存在性，
            # 避免把「用户主动关掉」误判成「没保存过」而自动打开（petId 踩过同样的坑）。
            piEnabled = [bool]$state.piEnabled
            # 随机移动：默认关，同样用「字段是否存在」判断（见 Load-Settings）
            wander = [bool]$state.wanderEnabled
            # 插件自愈（自动补装 DSH 插件）：默认关，同样用「字段是否存在」判断
            pluginAutoHeal = [bool]$state.pluginAutoHeal
            # 多桌面显示模式：'follow' 跟随所有桌面 / 'fixed' 只留初始桌面 / 'off' 不管理
            vdMode = [string]$state.vdMode
            # 切桌面入场动画样式：off/simple/bounce/run-in/teleport/random（见 $state 注释）
            vdEnterAnim = [string]$state.vdEnterAnim
            animSpeed = $state.animSpeed
            # 气泡配色：主题 + 自定义色（custom 才用到后两项，存着方便下次改回来）
            bubbleTheme = [string]$state.bubbleTheme
            bubbleBg = [string]$state.bubbleBg
            bubbleFg = [string]$state.bubbleFg
            posLeft = [double]$window.Left
            posTop  = [double]$window.Top
            # 窗口是 SizeToContent：尺寸随气泡文字变，只存左上角的话，
            # 重启后气泡内容一不同，小宠的位置就跟上次差一截。
            # 连尺寸一起存，启动时按「底边 + 水平中心」还原。
            posW    = [double]$window.ActualWidth
            posH    = [double]$window.ActualHeight
        }
        $payload | ConvertTo-Json -Depth 3 | Set-Content -Path $script:settingsFile -Encoding UTF8
    } catch {
        Note-TickError 'save-settings' $_
    }
}

# 虚拟屏幕 bounds（多屏并集，DIP）。Left/Top 允许为负。
# 位置恢复 / 拖拽夹紧都必须用它，而不是只看主屏 PrimaryScreen*。
function Get-VirtualScreenBounds {
    $l = [double][System.Windows.SystemParameters]::VirtualScreenLeft
    $t = [double][System.Windows.SystemParameters]::VirtualScreenTop
    return @{
        Left   = $l
        Top    = $t
        Right  = $l + [double][System.Windows.SystemParameters]::VirtualScreenWidth
        Bottom = $t + [double][System.Windows.SystemParameters]::VirtualScreenHeight
    }
}

function Get-WindowDpiScale($w) {
    try {
        $src = [System.Windows.PresentationSource]::FromVisual($w)
        if ($src) {
            $s = [double]$src.CompositionTarget.TransformToDevice.M11
            if ($s -gt 0) { return $s }
        }
    } catch { }
    return 1.0
}

# ---------------- 桌面边界约束（所有位置变化共用） ----------------
# 坐标约定与拖拽一致：WinForms Screen / GetWindowRect / SetWindowPos 是物理像素；
# WPF 的 Left/Top/ActualWidth/ActualHeight 是 DIP。运行时护栏统一用物理像素判断和落位，
# 因此换分辨率、拔副屏、任务栏换边、跨不同 DPI 的显示器时，最终矩形仍然可验证。
function Get-PetWorkAreasPx {
    $out = New-Object System.Collections.ArrayList
    try {
        foreach ($scr in [System.Windows.Forms.Screen]::AllScreens) {
            $r = $scr.WorkingArea
            if ($r.Width -gt 0 -and $r.Height -gt 0) {
                [void]$out.Add(@{
                    Left = [double]$r.Left; Top = [double]$r.Top
                    Right = [double]$r.Right; Bottom = [double]$r.Bottom
                    Primary = [bool]$scr.Primary; Device = [string]$scr.DeviceName
                })
            }
        }
    } catch { }
    return @($out)
}

function Convert-PetAreaToDip($area, [double]$dpi) {
    if ($null -eq $area) { return $null }
    if ($dpi -le 0 -or [double]::IsNaN($dpi) -or [double]::IsInfinity($dpi)) { $dpi = 1.0 }
    return @{
        Left = ([double]$area.Left / $dpi); Top = ([double]$area.Top / $dpi)
        Right = ([double]$area.Right / $dpi); Bottom = ([double]$area.Bottom / $dpi)
        Primary = [bool]$area.Primary; Device = [string]$area.Device
    }
}

# 每个物理工作区换算成当前窗口 DPI 下的逻辑坐标；供 WPF 侧的移动/尺寸重排使用。
function Get-PetWorkAreasDip([double]$dpi = 1.0) {
    $out = New-Object System.Collections.ArrayList
    foreach ($a in @(Get-PetWorkAreasPx)) {
        [void]$out.Add((Convert-PetAreaToDip $a $dpi))
    }
    return @($out)
}

function Get-PetWorkAreasDipAtPx([double]$px, [double]$py, [double]$dpi = 1.0) {
    try {
        $pt = [System.Drawing.Point]::new([int][math]::Round($px), [int][math]::Round($py))
        $scr = [System.Windows.Forms.Screen]::FromPoint($pt)
        $r = $scr.WorkingArea
        $one = @{ Left = [double]$r.Left; Top = [double]$r.Top; Right = [double]$r.Right; Bottom = [double]$r.Bottom; Primary = [bool]$scr.Primary; Device = [string]$scr.DeviceName }
        return @((Convert-PetAreaToDip $one $dpi))
    } catch { return @() }
}

$script:petBoundsCorrectionCount = 0
$script:petBoundsLastLogAt = [datetime]::MinValue

# 硬约束：只要窗口还在运行，它的实际矩形就必须完整落在某块屏的工作区内。
# 这是兜底而不是某一条路径的补丁：拖拽、随机走动、气泡改尺寸、缩放、改分辨率、
# 拔副屏、外部程序挪窗，任何一条路径把 HWND 挪出去，最多一个护栏周期就会拉回。
function Protect-PetWindowPosition {
    try {
        if ($null -eq $window) { return $false }
        if (-not [bool]$script:windowDragAvailable) { return $false }
        $hwnd = [System.Windows.Interop.WindowInteropHelper]::new($window).Handle
        if ($hwnd -eq [IntPtr]::Zero) { return $false }
        $rc = New-Object KunPet.DragRect
        if (-not [KunPet.WindowDrag]::GetWindowRect($hwnd, [ref]$rc)) { return $false }
        $pw = [double]($rc.Right - $rc.Left)
        $ph = [double]($rc.Bottom - $rc.Top)
        if ($pw -le 0 -or $ph -le 0) { return $false }

        $areas = @(Get-PetWorkAreasPx)
        if ($areas.Count -eq 0) { return $false }
        $g = Get-PetContainedPos $areas $pw $ph ([double]$rc.Left) ([double]$rc.Top)
        if ($null -eq $g -or $null -eq $g.area) { return $false }
        $dpi = Get-WindowDpiScale $window
        if ($dpi -le 0) { $dpi = 1.0 }
        # 极端情况（很小的工作区 + 300% 大小 / 很长气泡）下窗口本身可能比工作区还大。
        # 只夹左上角仍会溢出，因此把布局的最大宽高同步限制到当前工作区；
        # 正常大小完全不受影响，换到更大的屏后上限自动放宽。
        try {
            $limW = ([double]$g.area.Right - [double]$g.area.Left) / $dpi
            $limH = ([double]$g.area.Bottom - [double]$g.area.Top) / $dpi
            if ($limW -gt 0 -and [math]::Abs([double]$window.MaxWidth - $limW) -gt 0.5) { $window.MaxWidth = $limW }
            if ($limH -gt 0 -and [math]::Abs([double]$window.MaxHeight - $limH) -gt 0.5) { $window.MaxHeight = $limH }
        } catch { }
        $tx = [int][math]::Round([double]$g.x)
        $ty = [int][math]::Round([double]$g.y)
        if ($tx -eq [int]$rc.Left -and $ty -eq [int]$rc.Top) { return $false }

        if (-not [KunPet.WindowDrag]::MoveTo($hwnd, $tx, $ty)) { return $false }
        # 从落位后的真实矩形反推 WPF 的 DIP，避免 Left/Top 留着旧值：
        # 否则下一次 SizeChanged 的基准锚定会按旧坐标重算，又把它推出去。
        $rc2 = New-Object KunPet.DragRect
        if ([KunPet.WindowDrag]::GetWindowRect($hwnd, [ref]$rc2)) {
            $nl = Convert-PxToDip ([double]$rc2.Left) $dpi
            $nt = Convert-PxToDip ([double]$rc2.Top) $dpi
            $script:syncingSize = $true
            try {
                if ([math]::Abs([double]$window.Left - $nl) -gt 0.01) { $window.Left = $nl }
                if ([math]::Abs([double]$window.Top - $nt) -gt 0.01) { $window.Top = $nt }
            } finally {
                $script:syncingSize = $false
            }
            $script:winW = [double]$window.ActualWidth
            $script:winH = [double]$window.ActualHeight
        }
        $script:petBoundsCorrectionCount++
        $now = Get-Date
        if (($now - $script:petBoundsLastLogAt).TotalMilliseconds -ge 1000) {
            $script:petBoundsLastLogAt = $now
            $dev = ''
            try { $dev = [string]$g.area.Device } catch { }
            Write-Log ('bounds guard: ({0},{1}) {2}x{3} -> ({4},{5}) area={6} fits={7} count={8}' -f
                $rc.Left, $rc.Top, ($rc.Right - $rc.Left), ($rc.Bottom - $rc.Top), $rc2.Left, $rc2.Top, $dev, [bool]$g.fits, $script:petBoundsCorrectionCount)
        }
        return $true
    } catch {
        try { Note-TickError 'bounds-guard' $_ } catch { }
        return $false
    }
}

function Load-Settings {
    try {
        if (-not (Test-Path $script:settingsFile)) { return }
        $saved = Get-Content -Raw -Path $script:settingsFile -Encoding UTF8 | ConvertFrom-Json
        if ($null -eq $saved) { return }
        if ($saved.scale) {
            $v = [double]$saved.scale
            if ($v -ge $script:scaleMin -and $v -le $script:scaleMax) { $state.scale = $v }
        }
        # 注意：这里判断的是「字段存在」而不是「非空字符串」。
        # 旧版把内置形象存成空串，用 if ($saved.petId) 会把「用户选的就是内置形象」
        # 误判成「没保存过」，于是每次启动都回落默认形象。
        if ($null -ne $saved.petId) {
            $pid2 = [string]$saved.petId
            if ($pid2 -and $pid2 -ne 'none') { $state.petId = $pid2 }
        }
        if ($null -ne $saved.petMode) {
            $pm = [string]$saved.petMode
            if ($pm -eq 'sprite' -or $pm -eq 'vector') { $state.petMode = $pm }
        }
        if ($saved.paused) { $state.paused = [bool]$saved.paused }
        if ($null -ne $saved.floating) { $state.floating = [bool]$saved.floating }
        if ($null -ne $saved.gapPx) {
            $gp = [int]$saved.gapPx
            if ($gp -ge -32 -and $gp -le 0) { $state.gapPx = $gp }
        }
        # 气泡配色：主题非法时保持默认（浅色），不写半套配置。
        # 刻意放在最前面几项里：Load-Settings 是**整段 try**，中间任何一处抛异常都会让
        # 后面所有字段读不进来（animSpeed 的坏重载就坑过位置恢复），配色不能跟着陪葬。
        if ($null -ne $saved.bubbleTheme) {
            $bt = ([string]$saved.bubbleTheme).Trim().ToLowerInvariant()
            if ($bt -eq 'light' -or $bt -eq 'dark' -or $bt -eq 'system' -or $bt -eq 'custom') { $state.bubbleTheme = $bt }
        }
        # 自定义色原样存回字符串，合法性交给 Get-BubblePalette 判断（看不懂就按默认）
        if ($null -ne $saved.bubbleBg) { $state.bubbleBg = [string]$saved.bubbleBg }
        if ($null -ne $saved.bubbleFg) { $state.bubbleFg = [string]$saved.bubbleFg }
        if ($saved.multiMode) {
            $mm = [string]$saved.multiMode
            if ($mm -eq 'all' -or $mm -eq 'rotate' -or $mm -eq 'single') { $state.multiTaskMode = $mm }
        }
        if ($null -ne $saved.rotateSec) {
            $rs = 0
            if ([int]::TryParse([string]$saved.rotateSec, [ref]$rs)) {
                if ($rs -ge 1 -and $rs -le 60) { $state.rotateSec = $rs }
            }
        }
        # pi 兼容：用「字段是否存在」判断，而不是真假值 ——
        # 与 petId 同一个坑：if ($saved.piEnabled) 会把「用户关掉了」当成「没存过」而重新打开。
        if ($null -ne $saved.piEnabled) {
            $state.piEnabled = [bool]$saved.piEnabled
            if ($script:piModuleLoaded) { Set-PiEnabled $state.piEnabled }
        }
        # 随机移动：同一个坑，同样用「字段是否存在」判断。
        # 默认关；只有明确存了 true 才开。
        if ($null -ne $saved.wander) {
            $state.wanderEnabled = [bool]$saved.wander
        }
        # 插件自愈：同一个坑，同样用「字段是否存在」判断。默认关（零插件模式）。
        if ($null -ne $saved.pluginAutoHeal) {
            $state.pluginAutoHeal = [bool]$saved.pluginAutoHeal
        }
        # 多桌面显示：只接受三个合法值，其他（旧配置/手改坏了）保持默认 follow
        if ($null -ne $saved.vdMode) {
            $vm = ([string]$saved.vdMode).Trim().ToLowerInvariant()
            if ($vm -eq 'follow' -or $vm -eq 'fixed' -or $vm -eq 'off') { $state.vdMode = $vm }
        }
        # 切桌面入场动画：七选一，非法值保持默认 bounce
        if ($null -ne $saved.vdEnterAnim) {
            $vea = ([string]$saved.vdEnterAnim).Trim().ToLowerInvariant()
            if ($vea -eq 'off' -or $vea -eq 'simple' -or $vea -eq 'bounce' -or
                $vea -eq 'run-in' -or $vea -eq 'teleport' -or $vea -eq 'drop' -or $vea -eq 'random') {
                $state.vdEnterAnim = $vea
            }
        }
        # 动作速度：数字倍率或 'still'；非法值保持默认 1.0
        if ($null -ne $saved.animSpeed) {
            $as = $saved.animSpeed
            if ($as -eq 'still') { $state.animSpeed = 'still' }
            else {
                $asn = 0.0
                # 【v2.4.8 修】原来写的是 TryParse(string, IFormatProvider, out double) —— 没有这个重载，
                # 于是每次带 animSpeed 的配置都会抛「找不到 TryParse 的重载」，被下面的 catch 吞掉：
                # 表现为 Load-Settings 读到一半中断，**后面的位置与气泡配色全部读不进来**（桌宠每次启动回默认位置）。
                # 正确写法是 4 参数的 TryParse(string, NumberStyles, IFormatProvider, out double)。
                if ([double]::TryParse([string]$as,
                        [System.Globalization.NumberStyles]::Float,
                        [System.Globalization.CultureInfo]::InvariantCulture,
                        [ref]$asn)) {
                    if ($asn -ge 0.25 -and $asn -le 4) { $state.animSpeed = $asn }
                }
            }
        }
        if ($null -ne $saved.posLeft -and $null -ne $saved.posTop) {
            try {
                $cw = 120.0
                $ch = 120.0
                if ($null -ne $saved.posW -and [double]$saved.posW -gt 0) { $cw = [double]$saved.posW }
                if ($null -ne $saved.posH -and [double]$saved.posH -gt 0) { $ch = [double]$saved.posH }
                $dpi = Get-WindowDpiScale $window
                $areas = @(Get-PetWorkAreasDip $dpi)
                $c = Get-PetContainedPos $areas $cw $ch ([double]$saved.posLeft) ([double]$saved.posTop)
                if ($null -eq $c -or $null -eq $c.area) { throw 'no usable desktop work area' }
                $window.Left = $c.x
                $window.Top = $c.y
                if ($null -ne $saved.posW) { $script:pendingPosW = [double]$saved.posW }
                if ($null -ne $saved.posH) { $script:pendingPosH = [double]$saved.posH }
            } catch {
                # 坏坐标不直接写回窗口；等窗口完成布局后由尺寸锚定/护栏放回可用桌面。
                $wa = [System.Windows.SystemParameters]::WorkArea
                $window.Left = [math]::Max([double]$wa.Left, [double]$wa.Right - 260.0)
                $window.Top = [math]::Max([double]$wa.Top, [double]$wa.Bottom - 320.0)
                if ($null -ne $saved.posW) { $script:pendingPosW = [double]$saved.posW }
                if ($null -ne $saved.posH) { $script:pendingPosH = [double]$saved.posH }
            }
        }
        Write-Log ("settings loaded: scale={0} pet={1} mode={2} multi={3} rotate={4}s" -f $state.scale, $state.petId, $state.petMode, $state.multiTaskMode, $state.rotateSec)
    } catch {
        Write-Log ("settings load failed: " + $_.Exception.Message)
    }
}

# ---------------- 虚拟桌面：跟随 / 锚定 ----------------
# 这两个函数只负责「窗口该在哪个桌面」；什么时候调用由末尾的 vdTimer 决定。
$script:vdHwnd = [IntPtr]::Zero
$script:vdFixedGuid = ''      # 启动时窗口所在桌面（fixed 模式的锚点，也用作「最开始的桌面」）
$script:vdLastGood = ''       # 最近一次确认「宠物就在当前桌面」时的桌面 GUID
$script:vdFollowCount = 0
$script:vdLastMode = ''
$script:vdErrorCount = 0

# 读注册表里这台机器的虚拟桌面 GUID 列表（顺序即桌面顺序）。
# 只在「当前桌面上一个窗口都没有」时用于逐个试探 —— 空桌面没有窗口可问，只能试。
function Get-VdDesktopGuids {
    try {
        $raw = (Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\VirtualDesktops' -ErrorAction Stop).VirtualDesktopIDs
        $out = New-Object System.Collections.ArrayList
        $i = 0
        while ($null -ne $raw -and ($i + 16) -le $raw.Count) {
            [void]$out.Add((New-Object guid (,[byte[]]($raw[$i..($i + 15)]))).ToString())
            $i += 16
        }
        return @($out)
    } catch {
        return @()
    }
}

# 切虚拟桌面之后的「出现」过渡 —— 按 $state.vdEnterAnim 分样式（值域见 $state 处注释）。
# 为什么需要：窗口是被 MoveWindowToDesktop 瞬间搬到新桌面的，用户看到的就是「啪」一下出现；
# 换成带缓动的入场，观感上像「小宠自己登场」，不再是硬切。
# 所有样式共同的三条约束：
#   1) 只动 rootLayer.Opacity / enterOffset / enterScale（run-in 额外动 Window.Left）——
#      前三样都不在逐帧动画的写入路径上（floatTransform / petScale 才是），
#      所以不会和呼吸/浮动/走路抢同一属性（抢了会互相覆盖，画面会抖）。
#   2) 动画开始前先把 Opacity 压到 0：窗口刚被搬到新桌面、到动画第一帧之间会渲染一帧，
#      不压的话那一帧是全亮的（正是「啪一下出现」的来源），压完再交给动画。
#   3) 兜底在 Play-DesktopEnterAnimation 的 catch：Opacity 可能停在 0，必须拉回 1，
#      否则宠物会「消失」。
$script:enterAnimCount = 0

# 入场统一延后一点：桌宠是轮询发现的（最多晚 ~180ms），被搬过来时多半还撞上
# 系统桌面滑动动画的尾巴 —— 整屏都在动的时候，任何原地淡入/缩放都会被吞掉，等于没放。
# 先隐身（本地 Opacity=0）等 ~260ms 让画面落定，再让小宠登场：
# 「屏幕停稳 → 小宠上场」是一个完整的节拍，动效这才看得见。
$script:vdEnterDelayMs = 260

# run-in / drop 现在只动窗口内的内容层（enterOffset），不再改 Window.Left/Top。
# busy 窗口仍用于让 wander 步进暂停片刻，避免切桌面入场时它已经走开。
# 用时间戳而不是动画 Completed 事件：动画可能被下一次 BeginAnimation 打断而永远不触发
# Completed，时间戳到点自动失效，不存在「卡死在 busy」的可能。
$script:vdEnterBusyUntil = [datetime]::MinValue
function Test-VdEnterBusy {
    return (Get-Date) -lt $script:vdEnterBusyUntil
}

# 用户抓起小宠（拖拽激活）时调用：立刻停掉入场动画并解除 busy。
# 要清的内容层属性：enterOffset.X/Y、淡入、缩放 —— 它们带 260ms 的 BeginTime，
# 延迟期里宠物是隐身的，拖在手里必须立刻现形（Opacity 基值被压成过 0，
# 清完动画要显式拉回 1）。清掉动画后各属性落回基值：enterOffset=0 / enterScale=1。
function Stop-VdEnterWindowAnim {
    try {
        $script:vdEnterBusyUntil = [datetime]::MinValue
        if ($null -ne $window) {
            $window.BeginAnimation([System.Windows.Window]::LeftProperty, $null)
            $window.BeginAnimation([System.Windows.Window]::TopProperty, $null)
        }
        if ($null -ne $rootLayerEl) {
            $rootLayerEl.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $null)
            $rootLayerEl.Opacity = 1.0
            $enterOffsetEl.BeginAnimation([System.Windows.Media.TranslateTransform]::XProperty, $null)
            $enterOffsetEl.BeginAnimation([System.Windows.Media.TranslateTransform]::YProperty, $null)
            $enterScaleEl.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleXProperty, $null)
            $enterScaleEl.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleYProperty, $null)
        }
    } catch { }
}

# 给一段动画统一挂「延迟登场」的 BeginTime（延迟期间动画不生效，隐身等场）
function Add-EnterBeginTime([object]$anim) {
    try { $anim.BeginTime = [TimeSpan]::FromMilliseconds($script:vdEnterDelayMs) } catch { }
}

# simple：淡入 + 上浮 + 微放大（底边中心），~400ms。
# 原版 220ms/10px/0.94 的观感太微妙，肉眼基本无感，等于没放；这里拉长加猛一档。
function Invoke-VdEnterSimple {
    $dur = New-Object System.Windows.Duration -ArgumentList ([TimeSpan]::FromMilliseconds(400))
    $ease = New-Object System.Windows.Media.Animation.CubicEase
    $ease.EasingMode = [System.Windows.Media.Animation.EasingMode]::EaseOut

    $rootLayerEl.Opacity = 0.0
    $fade = New-Object System.Windows.Media.Animation.DoubleAnimation -ArgumentList @(0.0, 1.0, $dur)
    $fade.EasingFunction = $ease
    Add-EnterBeginTime $fade
    $rootLayerEl.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $fade)

    $move = New-Object System.Windows.Media.Animation.DoubleAnimation -ArgumentList @(24.0, 0.0, $dur)
    $move.EasingFunction = $ease
    Add-EnterBeginTime $move
    $enterOffsetEl.BeginAnimation([System.Windows.Media.TranslateTransform]::YProperty, $move)

    # 以「底边中心」为基准放大：像是从桌面里冒出来，而不是整块凭空变大。
    # 尺寸是 SizeToContent（气泡一变就变），所以每次动画前都重算中心点。
    $w = [double]$rootLayerEl.ActualWidth
    $h = [double]$rootLayerEl.ActualHeight
    if ($w -gt 1 -and $h -gt 1) {
        $enterScaleEl.CenterX = $w / 2.0
        $enterScaleEl.CenterY = $h
        $sx = New-Object System.Windows.Media.Animation.DoubleAnimation -ArgumentList @(0.75, 1.0, $dur)
        $sx.EasingFunction = $ease
        Add-EnterBeginTime $sx
        $sy = New-Object System.Windows.Media.Animation.DoubleAnimation -ArgumentList @(0.75, 1.0, $dur)
        $sy.EasingFunction = $ease
        Add-EnterBeginTime $sy
        $enterScaleEl.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleXProperty, $sx)
        $enterScaleEl.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleYProperty, $sy)
    }
}

# bounce（默认）：弹跳出场。缩放从 0.4 带回弹冲到 1（BackEase 过冲再回落），像 Q 弹地蹦出来；
# 淡入只给 160ms —— 弹跳本身是主角，透明度只需把「第一帧全亮」压掉。
function Invoke-VdEnterBounce {
    $dur = New-Object System.Windows.Duration -ArgumentList ([TimeSpan]::FromMilliseconds(550))
    $back = New-Object System.Windows.Media.Animation.BackEase
    $back.Amplitude = 0.5
    $back.EasingMode = [System.Windows.Media.Animation.EasingMode]::EaseOut

    $rootLayerEl.Opacity = 0.0
    $fade = New-Object System.Windows.Media.Animation.DoubleAnimation -ArgumentList @(0.0, 1.0, (New-Object System.Windows.Duration -ArgumentList ([TimeSpan]::FromMilliseconds(160))))
    Add-EnterBeginTime $fade
    $rootLayerEl.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $fade)

    $w = [double]$rootLayerEl.ActualWidth
    $h = [double]$rootLayerEl.ActualHeight
    if ($w -gt 1 -and $h -gt 1) {
        $enterScaleEl.CenterX = $w / 2.0
        $enterScaleEl.CenterY = $h
        $sx = New-Object System.Windows.Media.Animation.DoubleAnimation -ArgumentList @(0.40, 1.0, $dur)
        $sx.EasingFunction = $back
        Add-EnterBeginTime $sx
        $sy = New-Object System.Windows.Media.Animation.DoubleAnimation -ArgumentList @(0.40, 1.0, $dur)
        $sy.EasingFunction = $back
        Add-EnterBeginTime $sy
        $enterScaleEl.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleXProperty, $sx)
        $enterScaleEl.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleYProperty, $sy)
    }
}

# teleport：传送闪现。透明度关键帧快速闪一下（0→1→0.2→1），同时缩放 0.3 带过冲冲到 1，
# 观感是「啪地传送进来、还带一点余韵」。
function Invoke-VdEnterTeleport {
    $durMs = 420
    $rootLayerEl.Opacity = 0.0
    $blink = New-Object System.Windows.Media.Animation.DoubleAnimationUsingKeyFrames
    foreach ($spec in @(@(0.0, 0), @(1.0, 110), @(0.2, 220), @(1.0, $durMs))) {
        $kf = New-Object System.Windows.Media.Animation.LinearDoubleKeyFrame -ArgumentList (
            [double]$spec[0],
            [System.Windows.Media.Animation.KeyTime]::FromTimeSpan([TimeSpan]::FromMilliseconds([int]$spec[1]))
        )
        # IList.Add 会把索引吐到输出流，必须吞掉，否则每次传送闪现都往控制台漏 4 行数字
        [void]$blink.KeyFrames.Add($kf)
    }
    Add-EnterBeginTime $blink
    $rootLayerEl.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $blink)

    $back = New-Object System.Windows.Media.Animation.BackEase
    $back.Amplitude = 0.3
    $back.EasingMode = [System.Windows.Media.Animation.EasingMode]::EaseOut
    $dur = New-Object System.Windows.Duration -ArgumentList ([TimeSpan]::FromMilliseconds($durMs))
    $w = [double]$rootLayerEl.ActualWidth
    $h = [double]$rootLayerEl.ActualHeight
    if ($w -gt 1 -and $h -gt 1) {
        $enterScaleEl.CenterX = $w / 2.0
        $enterScaleEl.CenterY = $h
        $sx = New-Object System.Windows.Media.Animation.DoubleAnimation -ArgumentList @(0.30, 1.0, $dur)
        $sx.EasingFunction = $back
        Add-EnterBeginTime $sx
        $sy = New-Object System.Windows.Media.Animation.DoubleAnimation -ArgumentList @(0.30, 1.0, $dur)
        $sy.EasingFunction = $back
        Add-EnterBeginTime $sy
        $enterScaleEl.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleXProperty, $sx)
        $enterScaleEl.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleYProperty, $sy)
    }
}

# drop：空降落地。只在窗口自己的透明边距里向下落 + 落地回弹，**不移动窗口**。
# 旧版动 Window.Top、从上移窗口高度 1.2 倍的位置落下：连续切虚拟桌面时，上一次动画
# 尚未结束就读到被动画改小的 Top 作为新的终点，每次都再往上叠一段，最后整只跑到
# 屏幕上方几千像素外（真实事故）。桌面宠物的位置是受保护状态，入场效果只许动内容层。
function Invoke-VdEnterDrop {
    $w = [double]$window.ActualWidth
    $h = [double]$window.ActualHeight
    if ($h -le 1 -or $w -le 1) { Invoke-VdEnterBounce; return }
    $rise = [math]::Max(12.0, [math]::Min(28.0, $h * 0.18))
    $ms = 650
    $script:vdEnterBusyUntil = (Get-Date).AddMilliseconds($script:vdEnterDelayMs + $ms + 300)

    $rootLayerEl.Opacity = 0.0
    $fade = New-Object System.Windows.Media.Animation.DoubleAnimation -ArgumentList @(0.0, 1.0, (New-Object System.Windows.Duration -ArgumentList ([TimeSpan]::FromMilliseconds(110))))
    Add-EnterBeginTime $fade
    $rootLayerEl.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $fade)

    $bounce = New-Object System.Windows.Media.Animation.BounceEase
    $bounce.Bounces = 2
    $bounce.Bounciness = 3.0
    $bounce.EasingMode = [System.Windows.Media.Animation.EasingMode]::EaseOut
    $dur = New-Object System.Windows.Duration -ArgumentList ([TimeSpan]::FromMilliseconds($ms))
    $fall = New-Object System.Windows.Media.Animation.DoubleAnimation -ArgumentList @((0.0 - $rise), 0.0, $dur)
    $fall.EasingFunction = $bounce
    Add-EnterBeginTime $fall
    $enterOffsetEl.BeginAnimation([System.Windows.Media.TranslateTransform]::YProperty, $fall)
}

# run-in：在窗口内部从左侧/右侧小跑进站位，配走路动作；窗口本身严格留在桌面内。
# 旧版从屏幕边缘外动画 Window.Left，既是「宠物跑到桌面外」的另一个入口，也会像 drop
# 一样在动画被打断时拿中间值当下一轮终点。现在只动内容层的 enterOffset.X，不碰窗口坐标。
function Invoke-VdEnterRunIn {
    $w = [double]$window.ActualWidth
    $h = [double]$window.ActualHeight
    if ($w -le 1 -or $h -le 1) { Invoke-VdEnterBounce; return }
    $finalLeft = [double]$window.Left
    $finalTop = [double]$window.Top
    $areas = @()
    try { $areas = @(Get-PetWorkAreasDip (Get-WindowDpiScale $window)) } catch { }
    $midX = $finalLeft + ($w / 2.0)
    if ($areas.Count -gt 0) {
        $fit = Get-PetContainedPos $areas $w $h $finalLeft $finalTop
        if ($null -ne $fit -and $null -ne $fit.area) { $midX = (([double]$fit.area.Left + [double]$fit.area.Right) / 2.0) }
        else { $midX = (([double]$areas[0].Left + [double]$areas[0].Right) / 2.0) }
    }
    $petCenterX = $finalLeft + ($w / 2.0)
    $slide = [math]::Max(18.0, [math]::Min(36.0, $w * 0.18))
    if ($petCenterX -le $midX) { $fromOffset = 0.0 - $slide; $dir = 'running-right' }
    else { $fromOffset = $slide; $dir = 'running-left' }
    $ms = 420
    $script:vdEnterBusyUntil = (Get-Date).AddMilliseconds($script:vdEnterDelayMs + $ms + 300)
    $dur = New-Object System.Windows.Duration -ArgumentList ([TimeSpan]::FromMilliseconds($ms))

    $rootLayerEl.Opacity = 0.0
    $fade = New-Object System.Windows.Media.Animation.DoubleAnimation -ArgumentList @(0.0, 1.0, (New-Object System.Windows.Duration -ArgumentList ([TimeSpan]::FromMilliseconds(140))))
    Add-EnterBeginTime $fade
    $rootLayerEl.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $fade)

    $ease = New-Object System.Windows.Media.Animation.CubicEase
    $ease.EasingMode = [System.Windows.Media.Animation.EasingMode]::EaseOut
    $run = New-Object System.Windows.Media.Animation.DoubleAnimation -ArgumentList @($fromOffset, 0.0, $dur)
    $run.EasingFunction = $ease
    Add-EnterBeginTime $run
    $enterOffsetEl.BeginAnimation([System.Windows.Media.TranslateTransform]::XProperty, $run)
    Set-Action $dir ($script:vdEnterDelayMs + $ms + 200)
}

function Play-DesktopEnterAnimation {
    try {
        if ($null -eq $rootLayerEl) { return }
        $style = [string]$state.vdEnterAnim
        if ($style -eq 'random') {
            # 随机换花样：每次进场随机挑一个具体样式（off 不参与 —— 选 random 就是要看戏）
            $style = Get-Random -InputObject @('simple', 'bounce', 'run-in', 'teleport', 'drop')
        }
        $script:enterAnimCount++
        # 只在切桌面时触发，量很小；带样式名，便于确认「过渡真的播了、播的是哪套」
        Write-Log ('virtual desktop: enter animation (' + $style + ' #' + $script:enterAnimCount + ')')
        if ($style -eq 'off') { return }
        if ($style -eq 'run-in') { Invoke-VdEnterRunIn; return }
        if ($style -eq 'drop') { Invoke-VdEnterDrop; return }
        if ($style -eq 'teleport') { Invoke-VdEnterTeleport; return }
        if ($style -eq 'bounce') { Invoke-VdEnterBounce; return }
        Invoke-VdEnterSimple   # 兜底：未知值按 simple（原版观感）处理
    } catch {
        # 兜底：透明度可能停在 0（动画没跑成），必须恢复，否则宠物会「消失」
        try { $rootLayerEl.Opacity = 1.0 } catch { }
        try { $script:vdEnterBusyUntil = [datetime]::MinValue } catch { }
        Note-TickError 'enter-anim' $_
    }
}

function Update-VirtualDesktopMode {
    try {
        if (-not $script:vdeskInteropAvailable) { return }
        $h = [IntPtr]$script:vdHwnd
        if ($h -eq [IntPtr]::Zero) { return }
        $mode = [string]$state.vdMode

        if ($mode -ne $script:vdLastMode) {
            $script:vdLastMode = $mode
            Write-Log ('virtual desktop mode: ' + $mode)
        }
        if ($mode -eq 'off') { return }

        # 首次运行：记下「启动时所在桌面」，fixed 模式靠它把窗口拉回来
        if (-not $script:vdFixedGuid) {
            $g0 = [KunPet.VDesk]::DesktopId($h)
            if ($g0) {
                $script:vdFixedGuid = $g0
                Write-Log ('virtual desktop: initial desktop = ' + $g0)
            }
        }

        if ($mode -eq 'fixed') {
            if (-not $script:vdFixedGuid) { return }
            $cur = [KunPet.VDesk]::DesktopId($h)
            if ($cur -and $cur -ne $script:vdFixedGuid) {
                if ([KunPet.VDesk]::MoveTo($h, $script:vdFixedGuid)) {
                    Write-Log ('virtual desktop: pulled back to initial desktop ' + $script:vdFixedGuid)
                    # 被拉回时若用户正看着那个桌面，同样给一段淡入，避免「啪」一下冒出来
                    Play-DesktopEnterAnimation
                }
            }
            return
        }

        # follow：就在当前桌面时只顺手记住「当前桌面是谁」，切走以后少猜几步
        if ([KunPet.VDesk]::IsOnCurrent($h)) {
            $g1 = [KunPet.VDesk]::DesktopId($h)
            if ($g1) { $script:vdLastGood = $g1 }
            return
        }

        # 不在当前桌面 → 问出当前桌面 GUID，搬过去
        $target = [KunPet.VDesk]::CurrentDesktopId()
        if ($target) {
            if ([KunPet.VDesk]::MoveTo($h, $target) -and [KunPet.VDesk]::IsOnCurrent($h)) {
                $script:vdLastGood = $target
                $script:vdFollowCount++
                Write-Log ('virtual desktop: followed to ' + $target + ' (#' + $script:vdFollowCount + ')')
                Play-DesktopEnterAnimation
                return
            }
        }

        # 兜底：当前桌面是「空桌面」（没有窗口可问）→ 按注册表列表逐个试
        foreach ($g in (Get-VdDesktopGuids)) {
            if ($g -eq $script:vdLastGood) { continue }
            if ([KunPet.VDesk]::MoveTo($h, $g) -and [KunPet.VDesk]::IsOnCurrent($h)) {
                $script:vdLastGood = $g
                $script:vdFollowCount++
                Write-Log ('virtual desktop: followed to ' + $g + ' by probing (#' + $script:vdFollowCount + ')')
                Play-DesktopEnterAnimation
                return
            }
        }
    } catch {
        if ($script:vdErrorCount -lt 5) {
            $script:vdErrorCount++
            Write-Log ('virtual desktop error: ' + $_.Exception.Message)
        }
    }
}

function Update-VdMenuChecks {
    try {
        foreach ($k in @($script:vdItems.Keys)) {
            $script:vdItems[$k].Checked = ([string]$state.vdMode -eq [string]$k)
        }
    } catch { }
}

# 「切换入场动画」子菜单的勾选同步，模式与 Update-VdMenuChecks 相同
function Update-VdEnterAnimMenuChecks {
    try {
        foreach ($k in @($script:vdEnterAnimItems.Keys)) {
            $script:vdEnterAnimItems[$k].Checked = ([string]$state.vdEnterAnim -eq [string]$k)
        }
    } catch { }
}

function Apply-Scale {
    try {
        $v = [double]$state.scale
        if ($v -lt $script:scaleMin) { $v = $script:scaleMin }
        if ($v -gt $script:scaleMax) { $v = $script:scaleMax }
        $state.scale = $v
        # LayoutTransform 参与布局：整体等比缩放，容器尺寸自动跟随，不会裁剪内容
        $userScaleEl.ScaleX = $v
        $userScaleEl.ScaleY = $v
        # 文案跟着缩放，避免 300% 的小宠配 13px 文字显得失衡（下限保证可读性）
        $bubbleFont = [math]::Round(13 * [math]::Max(1.0, [math]::Min($v, 2.0)), 1)
        $hintFont = [math]::Round(10 * [math]::Max(1.0, [math]::Min($v, 2.0)), 1)
        $bubbleTextEl.FontSize = $bubbleFont
        $alertTextEl.FontSize = [math]::Round($bubbleFont * 0.92, 1)
        $hintTextEl.FontSize = $hintFont
        if ($state.petMode -eq 'sprite') { Show-PetFrame $state.action }
        Update-SizeMenuChecks
    } catch {
        Note-TickError 'apply-scale' $_
    }
}

function Set-Scale([double]$value, [bool]$persist) {
    $state.scale = $value
    Apply-Scale
    if ($persist) { Save-Settings }
}

function Apply-Gap {
    try {
        $gap = [int]$state.gapPx
        if ($gap -gt 0) { $gap = 0 }
        if ($gap -lt -32) { $gap = -32 }
        $state.gapPx = $gap
        $petShellEl.Margin = [System.Windows.Thickness]::new(0, $gap, 0, 0)
    } catch {
        Note-TickError 'apply-gap' $_
    }
}

function Set-Gap([int]$value, [bool]$persist) {
    $state.gapPx = $value
    Apply-Gap
    Update-GapMenuChecks
    if ($persist) { Save-Settings }
}

function Set-Action([string]$action, [int]$holdMs) {
    if (-not $ActionAnimMap.ContainsKey($action)) { $action = 'idle' }
    $state.action = $action
    if ($holdMs -gt 0) {
        $state.reaction = $action
        $state.reactionEnd = (Get-Date).AddMilliseconds($holdMs)
    } else {
        $state.reaction = $null
    }
    $state.frame = 0
    $state.frameAt = Get-Date
}

# 在气泡里显示一条**临时提示**（几秒后自动消失）。
#
# 为什么不用 MessageBox（实测结论，见 docs/internals.md）：
#   WinForms 的 MessageBox **不是 Topmost**，而桌宠是 Topmost 窗口，
#   于是对话框会出现在桌宠**之下**、可能被挡住；而且它会抢焦点，打断你正在打的字。
#   气泡贴在置顶的桌宠上，天然总在最上层，且完全不打断操作。
#
# 顺带：提示在「暂停」时也要能看到（暂停只冻结小宠动画，气泡照常刷新），
# 所以这里不检查 paused。
function Show-Notice([string]$text, [int]$seconds = 8) {
    try {
        if (-not $text) { return }
        $state.noticeText = [string]$text
        $state.noticeUntil = (Get-Date).AddSeconds($seconds)
        # 顺手抬一下存在感：小宠闪一下（与「需要你介入」同一套视觉语言）
        $state.alertFlashUntil = (Get-Date).AddSeconds(2)
    } catch {
        Note-TickError 'show-notice' $_
    }
}

function Set-Mode([string]$mode) {
    if ($state.mode -eq $mode) { return }
    $prevMode = $state.mode
    $state.mode = $mode
    $state.modeStart = Get-Date
    $action = 'idle'
    if ($ModeToActionMap.ContainsKey($mode)) { $action = $ModeToActionMap[$mode] }
    Set-Action $action 0
    if ($mode -eq 'celebrating' -and $prevMode -ne 'celebrating') {
        Play-Tones -freqs @(523.25, 659.25, 783.99, 1046.5) -durMs 220 -gapMs 120
        # 不在这里弹托盘通知：Update-Alerts 会根据 completedAt 弹带摘要的通知，
        # 两处都弹会导致用户收到重复通知
    }
    if ($mode -eq 'failed' -and $prevMode -ne 'failed') {
        try { [System.Media.SystemSounds]::Hand.Play() } catch { }
    }
}

# ---------------- 多任务进展展示（全部 / 轮换 / 单条） ----------------
# 多会话并行时，气泡里的进展按「多任务展示」菜单的配置渲染：
#   all    —— 逐条全部列出（默认），一眼看到所有任务
#   rotate —— 每隔 N 秒轮换一条（带 i/N 序号），气泡保持小巧
#   single —— 只显示最活跃的一条（标注任务总数）
function Apply-ProgressDisplay {
    try {
        $lines = @($state.taskLines)
        $n = $lines.Count
        if ([int]$state.rotateLastCount -ne $n) {
            $state.rotateLastCount = $n
            $state.rotateIndex = 0
            $state.rotateAt = Get-Date
        }
        if ($n -le 0) {
            if ([string]$state.progressText -ne '') { $state.progressText = '' }
            return
        }
        if ($n -eq 1) {
            $only = [string]$lines[0]
            if ([string]$state.progressText -ne $only) { $state.progressText = $only }
            return
        }
        $displayMode = [string]$state.multiTaskMode
        if ($displayMode -eq 'rotate') {
            if ((Get-Date) -ge $state.rotateAt) {
                $state.rotateIndex = ([int]$state.rotateIndex + 1) % $n
                $state.rotateAt = (Get-Date).AddSeconds([double]$state.rotateSec)
            }
            $idx = [int]$state.rotateIndex
            if ($idx -ge $n -or $idx -lt 0) { $idx = 0; $state.rotateIndex = 0 }
            $line = ([string]$lines[$idx]) -replace '^·\s*', ''
            $text = '({0}/{1}) {2}' -f ($idx + 1), $n, $line
        } elseif ($displayMode -eq 'single') {
            $first = ([string]$lines[0]) -replace '^·\s*', ''
            $text = '{0}（共 {1} 个任务）' -f $first, $n
        } else {
            $text = ($lines -join "`n")
        }
        if ([string]$state.progressText -ne $text) { $state.progressText = $text }
    } catch {
        Note-TickError 'progress-display' $_
    }
}

# ---------------- 主动提醒：等待确认 / 任务结束 ----------------
# 关键点：同一件事只喊一次，避免每 500ms 轮询重复弹窗；用户确认后自动复位
function Update-Alerts($snap) {
    try {
        $alertText = ''
        $alertVisible = $false

        # 只有来自真实状态源的快照才能触发提醒，活跃度兜底来源不参与，避免误报。
        # 'pi' 是真实源（pi 会话 JSONL / pi 扩展状态文件），同样要能喊人 ——
        # 否则 pi 那边的「任务结束 / 出错 / 等你确认」全都不会提示。
        # DSH+pi 并列在跑时的合并快照带 combinedSource='dsh+pi'（source 保持 DSH 侧原值），
        # 同样是真实源 —— 少了这个判断，两边同时在跑时的等待/完成提醒会被当成兜底静音。
        $isRealSource = ($null -ne $snap -and $snap.ContainsKey('source') -and
                         ($snap.source -eq 'harness' -or $snap.source -eq 'dsh' -or $snap.source -eq 'pi' -or
                          ($snap.ContainsKey('combinedSource') -and $snap.combinedSource -eq 'dsh+pi')))
        if ($isRealSource) {
            # 气泡前缀：让「是哪个 agent 在等你」一目了然
            $who = 'Harness'
            try {
                if ($snap.ContainsKey('agentSource') -and $snap.agentSource -eq 'pi') { $who = 'pi' }
                elseif ($snap.ContainsKey('source') -and $snap.source -eq 'pi') { $who = 'pi' }
            } catch { }
            # ---- 1) 需要你确认 / 回答 ----
            if ($snap.waiting) {
                # pi 的「等你」永远走「回答」这条语义：它来自 pi 的 ui_prompt_start
                # （pi 自己的确认框/选择框），**不是** DSH 那种能在桌宠上代答的权限审批
                # —— pi 侧目前没有批准通道。这样 $who='pi' 时绝不会落到「等待审批」措辞，
                # 用户不会被误导去找一个并不存在的桌宠审批按钮。
                $isQuestion = ($snap.waitingKind -eq 'question' -or $who -eq 'pi')
                $headline = '需要你确认'
                $detail = $who + ' 等待审批'
                if ($isQuestion) {
                    $headline = '需要你回答'
                    $detail = if ($who -eq 'pi') { 'pi 正在向你提问' } else { 'Agent 正在向你提问' }
                    # 提问：把问题本身写进横幅（plan-review 单独措辞）
                    try {
                        if ($snap.ContainsKey('questionKind') -and $snap.questionKind -eq 'plan-review') {
                            $headline = '需要你确认方案'
                            $detail = 'Agent 提交了方案待批准'
                        } elseif ($snap.ContainsKey('questionText') -and $snap.questionText) {
                            $detail = '问：' + (Limit-Text ([string]$snap.questionText) 30)
                        }
                    } catch { }
                }
                # 权限审批：把工具名一并写进横幅，桌面上不切窗口就知道要确认什么
                if (-not $isQuestion) {
                    $tipTool = ''
                    try {
                        if ($snap.ContainsKey('pendingApprovals')) {
                            $pa = @($snap.pendingApprovals)
                            if ($pa.Count -gt 0 -and $pa[0].toolName) { $tipTool = '：' + [string]$pa[0].toolName }
                        }
                    } catch { }
                    $detail = $who + ' 等待审批' + $tipTool
                }
                $waited = ''
                if ($snap.waitingSeconds -gt 0) { $waited = '（已等 {0} 秒）' -f $snap.waitingSeconds }
                $alertText = '{0}：{1}{2}' -f $headline, $detail, $waited
                $alertVisible = $true

                # key 里带上源：DSH 与 pi 同时在等时，两边各自喊一次，不会互相吞掉
                # 【v2.4.14】再带上问题指纹（questionKey）：同一会话连着问两道题时，
                # 老的 key（只有 waiting:Harness:question）不变 → 第二道题没有提示音、
                # 没有托盘通知、日志也不记 —— 用户只被提醒第一次。
                $qKeyPart = ''
                try { if ($snap.ContainsKey('questionKey') -and $snap.questionKey) { $qKeyPart = [string]$snap.questionKey } } catch { }
                if ($isQuestion -and -not $qKeyPart -and $who -eq 'pi') { $qKeyPart = 'pi' }
                $key = 'waiting:' + $who + ':' + [string]$snap.waitingKind + ':' + $qKeyPart
                if ($state.lastAlertKey -ne $key) {
                    $state.lastAlertKey = $key
                    # 主动喊人：提示音 + 托盘通知（比气泡更显眼）
                    Play-Tones -freqs @(880, 1174.7, 880) -durMs 160 -gapMs 130
                    $tip = $who + ' 正在等待你的确认/审批'
                    if ($isQuestion) { $tip = if ($who -eq 'pi') { 'pi 正在向你提问，请回到 pi 回答' } else { 'Agent 正在向你提问，请回到 Harness 回答' } }
                    elseif ($who -eq 'pi') { $tip = 'pi 正在等你回答' + $tipTool + '，请回到 pi 窗口处理' }
                    elseif ($tipTool) { $tip = '待确认工具' + $tipTool + '，可在桌宠上直接同意/拒绝' }
                    try { $notify.ShowBalloonTip(6000, '⚠ ' + $headline, $tip, [System.Windows.Forms.ToolTipIcon]::Warning) } catch { }
                    # 置顶抢一下存在感（不激活输入焦点，避免打断打字）
                    try { $window.Topmost = $false; $window.Topmost = $true } catch { }
                    $state.alertFlashUntil = (Get-Date).AddSeconds(6)
                    Write-Log ('alert: ' + $alertText)
                }
            } else {
                # ---- 2) 任务结束 ----
                # 完成事件只在“刚刚发生”的时间窗内提醒（默认 20 秒），避免重启桌宠后翻旧账
                $isRecent = ($snap.completedAt -gt 0 -and (Get-EpochMs - $snap.completedAt) -lt 20000)
                if ($isRecent) {
                    $summary = ''
                    if ($snap.lastSummary) { $summary = ' ' + [string]$snap.lastSummary }
                    $alertText = '任务结束 ✓' + $summary
                    $alertVisible = $true

                    $key = 'done:' + $who + ':' + [string]([int64]$snap.completedAt)
                    if ($state.lastAlertKey -ne $key) {
                        $state.lastAlertKey = $key
                        $body = $who + ' 任务已结束' + $summary
                        try { $notify.ShowBalloonTip(7000, '✓ Kun Like 桌宠', $body, [System.Windows.Forms.ToolTipIcon]::Info) } catch { }
                        $state.alertFlashUntil = (Get-Date).AddSeconds(8)
                        Write-Log ('alert: ' + $alertText)
                    }
                } else {
                    # 回到常态：允许下一次提醒
                    if ($state.lastAlertKey -and $state.lastAlertKey.StartsWith('done:')) { $state.lastAlertKey = $null }
                    if ($state.lastAlertKey -and $state.lastAlertKey.StartsWith('waiting:')) { $state.lastAlertKey = $null }
                }
            }

            # 刷新进展摘要（显示在气泡内，紧贴形象）。
            # 多会话时 progressLines 为逐任务进展；具体展示方式（全部/轮换/单条）
            # 由「多任务展示」菜单配置，统一交给 Apply-ProgressDisplay 渲染。
            $lines = @()
            if ($snap.ContainsKey('progressLines')) { $lines = @($snap.progressLines) }
            if ($lines.Count -eq 0) {
                if ($snap.mode -eq 'working') {
                    $bit = ''
                    if ($snap.ContainsKey('detail') -and $snap.detail) { $bit = ' · ' + [string]$snap.detail }
                    if ($snap.taskText) { $lines = @(('正在处理：' + $snap.taskText + $bit)) }
                    elseif ($snap.lastTool) { $lines = @(('正在执行 {0}（第 {1} 次）' -f $snap.lastTool, $snap.toolCount)) }
                    else { $lines = @(('进行中…' + $bit)) }
                } elseif ($snap.mode -eq 'waiting') {
                    if ($snap.questionText) { $lines = @([string]$snap.questionText) }
                    else { $lines = @('等待你的回答') }
                } elseif ($snap.mode -eq 'review') {
                    $lines = @('收尾中…')
                }
            }
            $state.taskLines = $lines
            Apply-ProgressDisplay
        } else {
            $state.taskLines = @()
            $state.progressText = ''
            if ($state.lastAlertKey -and $state.lastAlertKey.StartsWith('waiting:')) { $state.lastAlertKey = $null }
        }

        # 应用到 UI（仅在变化时写属性，避免无谓重绘）
        $targetVisibility = if ($alertVisible) { 'Visible' } else { 'Collapsed' }
        if ([string]$alertBorderEl.Visibility -ne $targetVisibility) { $alertBorderEl.Visibility = $targetVisibility }
        if ($alertVisible -and $alertTextEl.Text -ne $alertText) { $alertTextEl.Text = $alertText }
    } catch {
        Note-TickError 'alerts' $_
    }
}

# ---------------- 菜单 ----------------
$menu = New-Object System.Windows.Forms.ContextMenuStrip

$petMenu = [System.Windows.Forms.ToolStripMenuItem]::new('宠物')
$menu.Items.Add($petMenu) | Out-Null

$actionMenu = [System.Windows.Forms.ToolStripMenuItem]::new('动作')
foreach ($act in $StateKeys) {
    $item = [System.Windows.Forms.ToolStripMenuItem]::new($act)
    $item.Tag = $act
    $item.add_Click({ param($sender, $eventArgs) Set-Action ([string]$sender.Tag) 2600 })
    $actionMenu.DropDownItems.Add($item) | Out-Null
}
$menu.Items.Add($actionMenu) | Out-Null

$sizeMenu = [System.Windows.Forms.ToolStripMenuItem]::new('大小')
$script:sizePresets = @(
    @{ label = '25%';  value = 0.25 },
    @{ label = '50%';  value = 0.5 },
    @{ label = '75%';  value = 0.75 },
    @{ label = '100%'; value = 1.0 },
    @{ label = '125%'; value = 1.25 },
    @{ label = '150%'; value = 1.5 },
    @{ label = '200%'; value = 2.0 },
    @{ label = '300%'; value = 3.0 }
)
foreach ($preset in $script:sizePresets) {
    $item = [System.Windows.Forms.ToolStripMenuItem]::new([string]$preset.label)
    $item.Tag = [double]$preset.value
    $item.add_Click({
        param($sender, $eventArgs)
        Set-Scale ([double]$sender.Tag) $true
    })
    $script:sizeItems += $item
    $sizeMenu.DropDownItems.Add($item) | Out-Null
}
$sizeMenu.DropDownItems.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null

$miScaleUp = [System.Windows.Forms.ToolStripMenuItem]::new('放大（滚轮上）')
$miScaleUp.add_Click({ Set-Scale ([double]$state.scale + 0.1) $true })
$sizeMenu.DropDownItems.Add($miScaleUp) | Out-Null

$miScaleDown = [System.Windows.Forms.ToolStripMenuItem]::new('缩小（滚轮下）')
$miScaleDown.add_Click({ Set-Scale ([double]$state.scale - 0.1) $true })
$sizeMenu.DropDownItems.Add($miScaleDown) | Out-Null

$miScaleCustom = [System.Windows.Forms.ToolStripMenuItem]::new('自定义…')
$miScaleCustom.add_Click({
    try {
        $current = [int]([double]$state.scale * 100)
        $input = [Microsoft.VisualBasic.Interaction]::InputBox(
            "输入桌宠大小百分比（25 - 300）：", '自定义桌宠大小', [string]$current)
        if ($input) {
            $pct = 0
            if ([int]::TryParse($input.Trim(), [ref]$pct)) {
                if ($pct -ge 25 -and $pct -le 300) { Set-Scale ($pct / 100.0) $true }
                else { [System.Windows.Forms.MessageBox]::Show('请输入 25 到 300 之间的数字。', '桌宠大小') | Out-Null }
            } else {
                [System.Windows.Forms.MessageBox]::Show('请输入数字，例如 125。', '桌宠大小') | Out-Null
            }
        }
    } catch {
        Note-TickError 'scale-custom' $_
    }
})
$sizeMenu.DropDownItems.Add($miScaleCustom) | Out-Null

$miScaleReset = [System.Windows.Forms.ToolStripMenuItem]::new('恢复默认 (62%)')
$miScaleReset.add_Click({ Set-Scale ([double]$Config.Scale) $true })
$sizeMenu.DropDownItems.Add($miScaleReset) | Out-Null

$menu.Items.Add($sizeMenu) | Out-Null

# 间距菜单：气泡与头顶的距离
$gapMenu = [System.Windows.Forms.ToolStripMenuItem]::new('间距')
$script:gapPresets = @(
    @{ label = '紧贴'; value = -28 },
    @{ label = '较近'; value = -22 },
    @{ label = '标准'; value = -18 },
    @{ label = '稍远'; value = -12 },
    @{ label = '较远'; value = -6 },
    @{ label = '最远'; value = -4 }
)
$script:gapItems = @()
foreach ($preset in $script:gapPresets) {
    $item = [System.Windows.Forms.ToolStripMenuItem]::new([string]$preset.label)
    $item.Tag = [int]$preset.value
    $item.add_Click({
        param($sender, $eventArgs)
        Set-Gap ([int]$sender.Tag) $true
    })
    $script:gapItems += $item
    $gapMenu.DropDownItems.Add($item) | Out-Null
}
$gapMenu.DropDownItems.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null
$miGapCloser = [System.Windows.Forms.ToolStripMenuItem]::new('更近（快捷）')
$miGapCloser.add_Click({ Set-Gap ([int]$state.gapPx - 3) $true })
$gapMenu.DropDownItems.Add($miGapCloser) | Out-Null
$miGapFarther = [System.Windows.Forms.ToolStripMenuItem]::new('更远（快捷）')
$miGapFarther.add_Click({ Set-Gap ([int]$state.gapPx + 3) $true })
$gapMenu.DropDownItems.Add($miGapFarther) | Out-Null
$menu.Items.Add($gapMenu) | Out-Null

# 气泡（信息框）配色：默认浅色；想要深色面板那种「深底 + 白字」直接选「深色」。
# 只调气泡的底色/文字色，不动小宠形象（形象是素材决定的）。
# 等待提示（提问=琥珀 / 审批=绿）会跟着主题换成同色系的暗底，不会闪回一块白底。
$bubbleMenu = [System.Windows.Forms.ToolStripMenuItem]::new('气泡配色')
$script:bubbleItems = @{}
$script:bubblePresets = @(
    @{ label = '浅色（白底黑字）'; value = 'light' },
    @{ label = '深色（深底白字）'; value = 'dark' },
    @{ label = '跟随系统';         value = 'system' }
)
foreach ($preset in $script:bubblePresets) {
    $bubbleValue = [string]$preset.value
    $item = [System.Windows.Forms.ToolStripMenuItem]::new([string]$preset.label)
    $item.Tag = $bubbleValue
    $item.add_Click({
        param($sender, $eventArgs)
        $state.bubbleTheme = [string]$sender.Tag
        Apply-BubbleTheme $true
    })
    $script:bubbleItems[$bubbleValue] = $item
    $bubbleMenu.DropDownItems.Add($item) | Out-Null
}
$bubbleMenu.DropDownItems.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null

$miBubbleCustom = [System.Windows.Forms.ToolStripMenuItem]::new('自定义颜色…')
$miBubbleCustom.add_Click({
    try {
        $suggest = [string]$state.bubbleBg
        if (-not $suggest) { $suggest = '#FF1F1F1F' }
        $text = "输入气泡底色（#RRGGBB 或 #AARRGGBB）。" + [Environment]::NewLine +
                "想一起定文字色就写成「底色,文字色」，例如 #1F1F1F,#FFFFFF。" + [Environment]::NewLine +
                "只填底色 = 文字色按底色深浅自动配（深底自动白字）。"
        $input = [Microsoft.VisualBasic.Interaction]::InputBox($text, '自定义气泡颜色', $suggest)
        if (-not $input) { return }
        $parts = @(([string]$input).Split([char[]]@(',', ';', ' '), [System.StringSplitOptions]::RemoveEmptyEntries))
        if ($parts.Count -eq 0) { return }
        $bg = Convert-BubbleColor $parts[0]
        if (-not $bg) {
            [System.Windows.Forms.MessageBox]::Show('颜色看不懂，请用 #RRGGBB 或 #AARRGGBB，例如 #1F1F1F。', '自定义气泡颜色') | Out-Null
            return
        }
        $fg = ''
        if ($parts.Count -ge 2) {
            $fg = Convert-BubbleColor $parts[1]
            if (-not $fg) {
                [System.Windows.Forms.MessageBox]::Show('文字色看不懂，请用 #RRGGBB 或 #AARRGGBB；留空则自动配对比色。', '自定义气泡颜色') | Out-Null
                return
            }
        }
        $state.bubbleTheme = 'custom'
        $state.bubbleBg = [string]$bg
        $state.bubbleFg = [string]$fg
        Apply-BubbleTheme $true
    } catch {
        Note-TickError 'bubble-custom' $_
    }
})
$bubbleMenu.DropDownItems.Add($miBubbleCustom) | Out-Null

$miBubbleReset = [System.Windows.Forms.ToolStripMenuItem]::new('恢复默认（浅色）')
$miBubbleReset.add_Click({
    $state.bubbleTheme = 'light'
    Apply-BubbleTheme $true
})
$bubbleMenu.DropDownItems.Add($miBubbleReset) | Out-Null
$menu.Items.Add($bubbleMenu) | Out-Null

# 多任务展示菜单：多会话并行时气泡里怎么展示进展（全部 / 轮换 / 单条）
$multiMenu = [System.Windows.Forms.ToolStripMenuItem]::new('多任务展示')
$script:multiItems = @{}
$script:multiModes = @(
    @{ label = '全部展示（逐条列出）';   value = 'all' },
    @{ label = '轮换展示（每几秒一条）'; value = 'rotate' },
    @{ label = '仅展示最活跃任务';       value = 'single' }
)
foreach ($preset in $script:multiModes) {
    $multiValue = [string]$preset.value
    $item = [System.Windows.Forms.ToolStripMenuItem]::new([string]$preset.label)
    $item.Tag = $multiValue
    $item.add_Click({
        param($sender, $eventArgs)
        $state.multiTaskMode = [string]$sender.Tag
        $state.rotateIndex = 0
        $state.rotateLastCount = -1
        $state.rotateAt = Get-Date
        Update-MultiMenuChecks
        Save-Settings
    })
    $script:multiItems[$multiValue] = $item
    $multiMenu.DropDownItems.Add($item) | Out-Null
}
$multiMenu.DropDownItems.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null
$rotateIntervalMenu = [System.Windows.Forms.ToolStripMenuItem]::new('轮换间隔')
$script:rotateItems = @()
$script:rotatePresets = @(
    @{ label = '2 秒'; value = 2 },
    @{ label = '4 秒'; value = 4 },
    @{ label = '8 秒'; value = 8 }
)
foreach ($preset in $script:rotatePresets) {
    $item = [System.Windows.Forms.ToolStripMenuItem]::new([string]$preset.label)
    $item.Tag = [int]$preset.value
    $item.add_Click({
        param($sender, $eventArgs)
        $state.rotateSec = [int]$sender.Tag
        $state.rotateAt = Get-Date
        Update-MultiMenuChecks
        Save-Settings
    })
    $script:rotateItems += $item
    $rotateIntervalMenu.DropDownItems.Add($item) | Out-Null
}
$multiMenu.DropDownItems.Add($rotateIntervalMenu) | Out-Null
$menu.Items.Add($multiMenu) | Out-Null

function Update-MultiMenuChecks {
    try {
        foreach ($key in @($script:multiItems.Keys)) {
            $script:multiItems[$key].Checked = ([string]$state.multiTaskMode -eq [string]$key)
        }
        foreach ($item in $script:rotateItems) {
            $item.Checked = ([int]$state.rotateSec -eq [int]$item.Tag)
        }
    } catch { }
}

function Update-GapMenuChecks {
    try {
        foreach ($item in $script:gapItems) {
            $target = [int]$item.Tag
            $item.Checked = ([int]$state.gapPx -eq $target)
        }
    } catch { }
}

$miPause = [System.Windows.Forms.ToolStripMenuItem]::new('暂停')
$miPause.add_Click({
    $state.paused = -not $state.paused
    if ($state.paused) { $miPause.Text = '继续' } else { $miPause.Text = '暂停' }
    # 暂停瞬间把当前状态画出来（动画停了，但气泡/提示不该停在旧内容或 "..."）
    if ($state.paused) { Render-PausedFrame }
    Save-Settings
})
$menu.Items.Add($miPause) | Out-Null

# 浮动开关：关闭后小宠静止不动，不分散注意力
$miFloat = [System.Windows.Forms.ToolStripMenuItem]::new('浮动动画')
$miFloat.Checked = $true
$miFloat.add_Click({
    $state.floating = -not $state.floating
    $miFloat.Checked = $state.floating
    if (-not $state.floating) {
        # 关闭浮动时立即归零，避免停在半空
        $floatTransform.Y = 0
        $floatTransform.X = 0
    }
    Save-Settings
})
$menu.Items.Add($miFloat) | Out-Null

# 【v2.4.5】动作速度：慢 / 正常 / 快 / 完全静止（最慢 = 不动，帧与浮动都冻结，气泡照常）。
# 动作太快容易拉走注意力，所以速度可调；「完全静止」给想要绝对安静的用户。
$speedMenu = [System.Windows.Forms.ToolStripMenuItem]::new('动作速度')
$script:speedItems = @()
$script:speedPresets = @(
    @{ label = '慢';      value = 0.5 },
    @{ label = '正常';    value = 1.0 },
    @{ label = '快';      value = 2.0 },
    @{ label = '完全静止'; value = 'still' }
)
foreach ($preset in $script:speedPresets) {
    $item = [System.Windows.Forms.ToolStripMenuItem]::new([string]$preset.label)
    $item.Tag = $preset.value
    $item.add_Click({
        param($sender, $eventArgs)
        $state.animSpeed = $sender.Tag
        if ($state.animSpeed -eq 'still') {
            # 立即静止：浮动归零，停在当前帧
            $floatTransform.Y = 0
            $floatTransform.X = 0
        }
        Update-SpeedMenuChecks
        Save-Settings
    })
    $script:speedItems += $item
    $speedMenu.DropDownItems.Add($item) | Out-Null
}
$menu.Items.Add($speedMenu) | Out-Null

function Update-SpeedMenuChecks {
    try {
        foreach ($item in $script:speedItems) {
            $item.Checked = ([string]$state.animSpeed -eq [string]$item.Tag)
        }
    } catch { }
}

# 随机移动（到处跑）开关。默认关：宠物自己会动是有打扰性的，必须用户主动开。
# 关掉的那一刻如果正走在半路，会把目标清掉，让它立刻停在原地。
$miWander = [System.Windows.Forms.ToolStripMenuItem]::new('到处跑（随机移动）')
$miWander.Checked = $false
$miWander.add_Click({
    try {
        $state.wanderEnabled = -not $state.wanderEnabled
        $miWander.Checked = $state.wanderEnabled
        if (-not $state.wanderEnabled) {
            # 停：清掉目标与朝向，避免残留状态让它「抖」一下
            $state.wanderTargetX = $null
            $state.wanderTargetY = $null
            $state.wanderLastDir = 'idle'
            $state.wanderRestUntil = [datetime]::MinValue
        } else {
            # 开：从「歇着」状态起步，下一帧就会自己挑目标
            $state.wanderRestUntil = [datetime]::MinValue
            $state.wanderTargetX = $null
            $state.wanderTargetY = $null
        }
        Write-Log ('wander ' + $(if ($state.wanderEnabled) { 'enabled' } else { 'disabled' }))
        Save-Settings
    } catch {
        Note-TickError 'wander-toggle' $_
    }
})
$menu.Items.Add($miWander) | Out-Null

# 多桌面显示：Windows 没有「钉在所有桌面」的公开 API（见文件顶部的 VDesk 说明），
# 所以「一直在所有桌面」的做法是「跟着切过去」——切桌面后 0.4 秒内小宠出现在新桌面上，
# 体感与置顶所有桌面一致；「只留在初始桌面」则相反，把窗口锁回启动时那个桌面。
$script:vdItems = @{}
$vdMenu = [System.Windows.Forms.ToolStripMenuItem]::new('多桌面显示')
$vdMenu.Enabled = $script:vdeskInteropAvailable
$script:vdPresets = @(
    @{ label = '跟随所有桌面（切到哪跟到哪）'; value = 'follow' },
    @{ label = '只留在初始桌面';              value = 'fixed'  },
    @{ label = '不管理（Windows 默认行为）';  value = 'off'    }
)
foreach ($preset in $script:vdPresets) {
    $item = [System.Windows.Forms.ToolStripMenuItem]::new([string]$preset.label)
    $item.Tag = [string]$preset.value
    $item.add_Click({
        param($sender, $eventArgs)
        try {
            $state.vdMode = [string]$sender.Tag
            Update-VdMenuChecks
            # 立刻生效一次，不用等下一个 400ms 轮询
            Update-VirtualDesktopMode
            Save-Settings
        } catch {
            Note-TickError 'vd-mode' $_
        }
    })
    $script:vdItems[[string]$preset.value] = $item
    $vdMenu.DropDownItems.Add($item) | Out-Null
}
# 切桌面入场动画样式：挂在「多桌面显示」下面的二级菜单。
# 意义依附于 interop（没有 interop 就不会切桌面进场），Enabled 跟 vdMenu 保持一致。
$script:vdEnterAnimItems = @{}
$vdEnterMenu = [System.Windows.Forms.ToolStripMenuItem]::new('切换入场动画')
$vdEnterMenu.Enabled = $script:vdeskInteropAvailable
$script:vdEnterAnimPresets = @(
    @{ label = '弹跳出场（默认）';             value = 'bounce'   },
    @{ label = '跑场入场（窗内小跑，不出屏）'; value = 'run-in'   },
    @{ label = '空降落地（窗内落下，不出屏）'; value = 'drop'     },
    @{ label = '传送闪现';                     value = 'teleport' },
    @{ label = '简约淡入';                     value = 'simple'   },
    @{ label = '随机换花样';                   value = 'random'   },
    @{ label = '无过渡（直接出现）';           value = 'off'      }
)
foreach ($preset in $script:vdEnterAnimPresets) {
    $item = [System.Windows.Forms.ToolStripMenuItem]::new([string]$preset.label)
    $item.Tag = [string]$preset.value
    $item.add_Click({
        param($sender, $eventArgs)
        try {
            $state.vdEnterAnim = [string]$sender.Tag
            Update-VdEnterAnimMenuChecks
            Save-Settings
        } catch {
            Note-TickError 'vd-enter-anim' $_
        }
    })
    $script:vdEnterAnimItems[[string]$preset.value] = $item
    $vdEnterMenu.DropDownItems.Add($item) | Out-Null
}
[void]$vdMenu.DropDownItems.Add($vdEnterMenu)
$menu.Items.Add($vdMenu) | Out-Null

# pi coding agent 兼容开关：关掉后桌宠完全不理 pi（只跟 DSH），
# 适合「不想看到 pi 的任务混进来」的场景。持久化到 kun-pet-settings.json。
$miPi = [System.Windows.Forms.ToolStripMenuItem]::new('兼容 pi coding agent')
$miPi.Checked = [bool]$state.piEnabled
$miPi.add_Click({
    try {
        $state.piEnabled = -not $state.piEnabled
        $miPi.Checked = $state.piEnabled
        if ($script:piModuleLoaded) { Set-PiEnabled $state.piEnabled }
        if (-not $state.piEnabled) {
            # 关掉时立刻清空 pi 侧残留，避免气泡/提示停在 pi 的最后状态
            $state.piActive = $false
            $state.piModel = ''
            $state.piProvider = ''
            if ($state.lastAlertKey -and ([string]$state.lastAlertKey).Contains(':pi:')) {
                $state.lastAlertKey = $null
            }
        }
        Write-Log ('pi compatibility ' + $(if ($state.piEnabled) { 'enabled' } else { 'disabled' }))
        Save-Settings
    } catch {
        Note-TickError 'pi-toggle' $_
    }
})
$menu.Items.Add($miPi) | Out-Null

# DSH 插件自愈开关：开着时启动检测到插件通道没了会自动补装（并提示重启 DSH）。
# 默认关 —— 零插件模式：进展/提问提示全靠会话投影缓存，装不装插件都不影响。
# 打开后才会在插件掉线时自动重装（想要「桌宠上直接同意/拒绝」按钮的人用）。
$miHeal = [System.Windows.Forms.ToolStripMenuItem]::new('DSH 插件自愈（零插件模式可关）')
$miHeal.Checked = [bool]$state.pluginAutoHeal
$miHeal.add_Click({
    try {
        $state.pluginAutoHeal = -not $state.pluginAutoHeal
        $miHeal.Checked = $state.pluginAutoHeal
        Write-Log ('plugin self-heal ' + $(if ($state.pluginAutoHeal) { 'enabled' } else { 'disabled (zero-plugin mode)' }))
        Save-Settings
    } catch {
        Note-TickError 'heal-toggle' $_
    }
})
$menu.Items.Add($miHeal) | Out-Null

# ---------------- 检查更新（**异步**，不阻塞 UI） ----------------
# 流程：菜单点击 → 起一个后台 runspace 去联网比版本 → 用定时器等它完成
#       → 有新版本弹确认框（列出改动）→ 你同意才下载+替换 → 重启自己。
# 刻意**不做全自动**：更新会改写正在运行的程序，必须让你知情并确认。
#
# 为什么必须异步（实测踩到的坑）：
#   一开始这里是**同步**下载，结果网络不可达时要等 ~10 秒才抛异常。
#   而 animTimer 是 DispatcherTimer（回调跑在 UI 线程），
#   于是这 10 秒里 UI 完全冻结：气泡不重绘 —— 我特意加的「🔍 正在检查更新…」
#   根本没能显示出来，用户看到的是「小宠卡住不动，10 秒后突然报错」，
#   恰恰就是我想避免的「点了没反应」。
#   改成后台 runspace 后，UI 全程可响应，提示能立刻画出来。
$script:updateJob = $null
$script:updatePollTimer = $null
# 第二阶段（下载+替换）的后台任务：与版本检查同款的双 runspace 结构
$script:updateApplyJob = $null
$script:updateApplyTimer = $null

$miUpdate = [System.Windows.Forms.ToolStripMenuItem]::new('检查更新…')
$miUpdate.add_Click({
    try {
        if (-not $script:updateModuleLoaded) {
            Show-Notice '⚠ 更新模块未加载，无法检查更新' 8
            Write-Log 'update check: module not loaded'
            return
        }
        if ($null -ne $script:updateJob) {
            # 上一次还在跑：不重复发起（用户可能连点）
            Show-Notice '⏳ 正在检查中，请稍候…' 4
            return
        }
        $cur = Get-PetVersion
        $miUpdate.Enabled = $false
        $miUpdate.Text = '正在检查更新…'
        # 即时反馈：这条必须**先画出来**，所以要让它跑在 UI 线程上，
        # 真正联网的部分丢给后台 runspace（见下）。
        Show-Notice ("🔍 正在检查更新…`n当前版本 v$cur") 30

        $base = Get-UpdateSource
        $script:updateJob = @{
            cur = $cur; base = $base
            done = $false; ok = $false; error = ''
            remote = ''; notes = @(); raw = $null
        }
        # 后台 runspace：只做「取清单 + 解析」，不碰任何 UI 对象
        $ps = [powershell]::Create()
        [void]$ps.AddScript({
            param($baseUrl)
            $out = @{ ok = $false; error = ''; remote = ''; notes = @() }
            try {
                $resp = Invoke-WebRequest -Uri ($baseUrl + '/desktop/version.json') -TimeoutSec 20 -UseBasicParsing -ErrorAction Stop
                $bytes = $null
                if ($null -ne $resp.RawContentStream) {
                    $ms = New-Object System.IO.MemoryStream
                    $resp.RawContentStream.CopyTo($ms)
                    $bytes = $ms.ToArray()
                } elseif ($null -ne $resp.Content) {
                    $bytes = [System.Text.Encoding]::UTF8.GetBytes([string]$resp.Content)
                }
                if ($null -eq $bytes -or $bytes.Length -eq 0) {
                    $out.error = 'empty'
                    return $out
                }
                $text = [System.Text.Encoding]::UTF8.GetString($bytes)
                if ($text.Length -gt 0 -and $text[0] -eq [char]0xFEFF) { $text = $text.Substring(1) }
                $m = $null
                try { $m = $text | ConvertFrom-Json } catch { }
                if ($null -eq $m) { $out.error = 'badjson'; return $out }
                $v = ''
                try { if ($m.version) { $v = ([string]$m.version).Trim() } } catch { }
                if (-not $v) { $out.error = 'noversion'; return $out }
                $out.remote = $v
                $notes = @()
                try { if ($m.notes) { $notes = @($m.notes) } } catch { }
                $out.notes = $notes
                $out.ok = $true
                return $out
            } catch {
                $out.error = 'net'
                return $out
            }
        }).AddArgument($base)
        $script:updateJob.ps = $ps
        $script:updateJob.handle = $ps.BeginInvoke()

        # 轮询后台结果（跑在 UI 线程，但不做任何阻塞 I/O）
        $script:updatePollTimer = New-Object System.Windows.Threading.DispatcherTimer
        $script:updatePollTimer.Interval = [TimeSpan]::FromMilliseconds(200)
        $script:updatePollTimer.Add_Tick({
            try {
                $job = $script:updateJob
                if ($null -eq $job) { return }
                if (-not $job.handle.IsCompleted) { return }
                # 收工：停表、取结果
                $script:updatePollTimer.Stop()
                $result = $null
                try { $result = $job.ps.EndInvoke($job.handle) } catch { }
                try { $job.ps.Dispose() } catch { }
                $script:updateJob = $null
                $miUpdate.Enabled = $true
                $miUpdate.Text = '检查更新…'

                if ($null -eq $result -or $result.Count -eq 0) {
                    Show-Notice '⚠ 检查更新失败（后台任务没有返回结果）' 12
                    Write-Log 'update check: background job returned nothing'
                    return
                }
                $res = $result[0]
                $cur = [string]$job.cur
                if (-not $res.ok) {
                    switch ([string]$res.error) {
                        'badjson'    { Show-Notice '⚠ 更新源返回的版本清单不是合法 JSON' 10 }
                        'noversion'  { Show-Notice '⚠ 版本清单里没有 version 字段' 10 }
                        'empty'      { Show-Notice '⚠ 更新源返回了空内容' 10 }
                        default      { Show-Notice "⚠ 连不上更新源，请检查网络`n（源：$($job.base)）" 10 }
                    }
                    Write-Log ('update check: failed (' + [string]$res.error + ')')
                    return
                }
                $remote = [string]$res.remote

                # ---- 已是最新：走气泡提示（见上文为何不用弹窗）----
                if (-not (Test-UpdateNewer $cur $remote)) {
                    Show-Notice ("✅ 已是最新版本 v$cur`n无需更新") 8
                    Write-Log ("update check: up-to-date (local=$cur remote=$remote)")
                    return
                }

                # ---- 有新版本：不可逆操作，弹窗确认 ----
                $notes = ''
                try { if ($res.notes) { $notes = (@($res.notes) | ForEach-Object { '· ' + $_ }) -join "`n" } } catch { }
                $msg = "发现新版本！`n`n当前：v$cur`n最新：v$remote`n`n"
                if ($notes) { $msg += "本次更新内容：`n$notes`n`n" }
                $msg += "现在更新吗？`n（会替换桌宠程序文件，保留你的设置与形象；旧版本自动备份，可回滚）"
                $choice = 'No'
                try {
                    $choice = [System.Windows.MessageBox]::Show(
                        $window, $msg, 'Kun Like 桌宠 · 发现新版本',
                        [System.Windows.MessageBoxButton]::YesNo,
                        [System.Windows.MessageBoxImage]::Question)
                } catch {
                    $choice = [System.Windows.Forms.MessageBox]::Show($msg, '发现新版本', 'YesNo', 'Question')
                }
                if ([string]$choice -ne 'Yes') {
                    Show-Notice ("已跳过更新`n仍为 v$cur") 6
                    Write-Log ("update check: declined (local=$cur remote=$remote)")
                    return
                }

                # ---- 执行更新：下载与替换也丢后台 runspace ----
                # 修复：这里原来在 UI 线程同步跑 Invoke-PetUpdate（下载 11 个文件 +
                # 逐个校验 + 替换），期间桌宠整个冻住——气泡不重绘、点不动，
                # 与「宠物完全静止、操作不了」的观感一模一样。现在改成后台跑、
                # 定时器收结果，UI 全程可响应。
                # 注意：这里拿不到外层点击处理器里的 $base（那是它的局部变量），
                # 必须从已存的 job 里取。
                if ($null -ne $script:updateApplyJob) {
                    Show-Notice '⏳ 上一次更新还在进行，请稍候…' 4
                    return
                }
                Write-Log ("update: start (local=$cur remote=$remote)")
                Show-Notice ("⬇ 正在更新到 v$remote…`n请稍候") 90
                $script:updateApplyJob = @{ cur = $cur; remote = $remote }
                $applyPs = [powershell]::Create()
                [void]$applyPs.AddScript({
                    param($modPath, $base, $targetDir, $curVer, $backupRoot)
                    . $modPath
                    Set-UpdateSource $base
                    return (Invoke-PetUpdate $targetDir $curVer $backupRoot)
                })
                [void]$applyPs.AddArgument([string]$script:updateModulePath)
                [void]$applyPs.AddArgument([string]$job.base)
                [void]$applyPs.AddArgument([string]$script:logDir)
                [void]$applyPs.AddArgument([string]$cur)
                [void]$applyPs.AddArgument([string]$script:logDir)
                $script:updateApplyJob.ps = $applyPs
                $script:updateApplyJob.handle = $applyPs.BeginInvoke()

                $script:updateApplyTimer = New-Object System.Windows.Threading.DispatcherTimer
                $script:updateApplyTimer.Interval = [TimeSpan]::FromMilliseconds(300)
                $script:updateApplyTimer.Add_Tick({
                    try {
                        $apply = $script:updateApplyJob
                        if ($null -eq $apply -or $null -eq $apply.handle) {
                            try { $script:updateApplyTimer.Stop() } catch { }
                            return
                        }
                        if (-not $apply.handle.IsCompleted) { return }
                        $script:updateApplyTimer.Stop()
                        $result = $null
                        try { $result = $apply.ps.EndInvoke($apply.handle) } catch { }
                        try { $apply.ps.Dispose() } catch { }
                        $script:updateApplyJob = $null

                        $r = $null
                        if ($null -ne $result -and $result.Count -gt 0) { $r = $result[0] }
                        $remoteDone = [string]$apply.remote
                        if ($null -ne $r -and $r.ok -eq $true -and [string]$r.status -eq 'updated') {
                            $filesDone = @($r.files)
                            Write-Log ("update: ok, replaced " + ($filesDone -join ','))
                            $updHint = ''
                            try { if ($r.pluginRestartNeeded) { $updHint = "`nDSH 插件通道已修复，请重启一次 DSH 生效" } } catch { }
                            Show-Notice ("🎉 已更新到 v$remoteDone`n共 $($filesDone.Count) 个文件，即将重启" + $updHint) 30
                            Start-Sleep -Milliseconds 1200
                            Restart-Pet
                        } else {
                            $err = ''
                            try { $err = [string]$r.error } catch { }
                            if (-not $err -and $null -ne $r) { $err = "状态：$([string]$r.status)" }
                            elseif (-not $err) { $err = '后台任务没有返回结果' }
                            Show-Notice ("⚠ 更新失败，文件保持原样`n" + (Limit-Text $err 60)) 15
                            Write-Log ("update: failed - " + $err)
                        }
                    } catch {
                        Note-TickError 'update-apply' $_
                        try { $script:updateApplyTimer.Stop() } catch { }
                        $script:updateApplyJob = $null
                        Show-Notice '⚠ 更新过程出错，文件保持原样（详见日志）' 12
                    }
                })
                $script:updateApplyTimer.Start()
            } catch {
                Note-TickError 'update-poll' $_
                try { if ($script:updatePollTimer) { $script:updatePollTimer.Stop() } } catch { }
                $script:updateJob = $null
                $miUpdate.Enabled = $true
                $miUpdate.Text = '检查更新…'
                Show-Notice ('⚠ 检查更新出错：' + (Limit-Text $_.Exception.Message 50)) 12
            }
        })
        $script:updatePollTimer.Start()
    } catch {
        Note-TickError 'check-update' $_
        Show-Notice ('⚠ 检查更新出错：' + (Limit-Text $_.Exception.Message 50)) 12
        try { $miUpdate.Enabled = $true; $miUpdate.Text = '检查更新…' } catch { }
        $script:updateJob = $null
    }
})
$menu.Items.Add($miUpdate) | Out-Null

# ---------------- 重启桌宠（更新后应用新版本） ----------------
# 正在运行的进程已经把**旧代码**读进内存了，替换磁盘文件不会改变当前行为，
# 所以更新完必须重启。
#
# 做法：起一个新的 powershell 进程加载**磁盘上的新脚本**，然后退出自己。
# 不能直接调用启动器 VBS 依赖它去找路径吗？可以，但这里更直接：
# 新进程用与 VBS 相同的「显式 UTF-8 读取 + ScriptBlock」方式启动，
# 保证中文不乱码（这是本仓库踩过的坑）。
#
# 注意：先启动新进程再退出自己 —— 单实例互斥体在旧进程退出后才释放，
# 所以新进程启动后要等一会儿才拿到互斥体。为此新进程延迟 2 秒再抢。
function Restart-Pet {
    try {
        $scriptPath = Join-Path $script:logDir 'kun-pet-desktop.ps1'
        if (-not (Test-Path -LiteralPath $scriptPath)) {
            Write-Log 'restart skipped: script not found'
            return
        }
        $base = $script:logDir
        # 新进程：睡 2 秒（等旧进程释放互斥体）→ 再加载新脚本
        $inner = "Start-Sleep -Seconds 2; " +
                 "Set-Location -LiteralPath '$base'; " +
                 "`$cwd='$base'; " +
                 "`$c=[IO.File]::ReadAllText('$scriptPath',[Text.Encoding]::UTF8); " +
                 "& ([ScriptBlock]::Create(`$c))"
        # -WindowStyle Hidden 必须给：三个启动器（.vbs / .bat / 自启 .cmd）都是
        # 静默启动的（wscript sh.Run cmd,0 / start /min …），只有这里漏了，
        # 于是「更新完成 → 重启」之后屏幕上会多出一个控制台黑窗挂在那里，
        # 用户会以为程序出错。
        # 不用 -NoNewWindow：那会让新进程继承/挂到当前控制台，反而更容易闪一下。
        Start-Process -FilePath 'powershell.exe' `
            -ArgumentList '-NoProfile', '-STA', '-ExecutionPolicy', 'Bypass', '-Command', $inner `
            -WorkingDirectory $base -WindowStyle Hidden | Out-Null
        Write-Log 'restart: launched new instance'
        # 退出自己（Closed 处理器会保存设置、释放互斥体）
        try { $window.Close() } catch { }
    } catch {
        Note-TickError 'restart' $_
    }
}

$miThrough = [System.Windows.Forms.ToolStripMenuItem]::new('鼠标穿透')
$miThrough.Enabled = $script:clickThroughAvailable
$miThrough.add_Click({
    try {
        $state.clickThrough = -not $state.clickThrough
        $handle = ([System.Windows.Interop.WindowInteropHelper]::new($window)).Handle
        $GWL_EXSTYLE = -20
        $WS_EX_TRANSPARENT = 0x20
        $style = [KunPet.Win32]::GetWindowLong($handle, $GWL_EXSTYLE)
        $newStyle = if ($state.clickThrough) { $style -bor $WS_EX_TRANSPARENT } else { $style -band (-bnot $WS_EX_TRANSPARENT) }
        [KunPet.Win32]::SetWindowLong($handle, $GWL_EXSTYLE, $newStyle) | Out-Null
        $miThrough.Checked = $state.clickThrough
    } catch {
        Note-TickError 'click-through' $_
    }
})
$menu.Items.Add($miThrough) | Out-Null

# ---------------- 重置位置（小宠跑丢了怎么找回来） ----------------
# 旧实现只有一句 `$window.Left = $wa2.Right - 260`：写死 260×320 的窗口尺寸、只认主屏
# WorkArea、不搬虚拟桌面、不清拖拽/走路状态。于是真正的「跑丢」场景一个都救不回来：
#   · 副屏 / 竖屏 / 高 DPI：算出来的点可能还在屏幕外；
#   · 窗口是 SizeToContent，尺寸一变 260×320 就不对，右下角会露出去或离边缘老远；
#   · 小宠在别的虚拟桌面：位置是改对了，可你眼前这块屏上依然什么都没有；
#   · 走路（到处跑）开着：刚放好它立刻朝旧目标走过去，看着像「又跑了」。
#
# 现在的做法：
#   1) 目标工作区优先取**鼠标所在那块屏**（用户找宠物时眼睛/鼠标就在那块屏上），
#      单屏时退化成主屏；坐标走物理像素 + SetWindowPos，落位精确；
#   2) 落点交给模块里的纯函数 Get-ResetPos（center / bottom-right），可单测；
#   3) 落位后清掉拖拽/走路/入场动画残留，重新对齐尺寸基准，再持久化；
#   4) 如果小宠在别的虚拟桌面，顺手搬到当前桌面（fixed 模式连锚点一起改），
#      否则「重置」完还是看不见它。
function Get-ResetWorkAreaPx {
    # 目标工作区（物理像素，已扣掉任务栏）。拿不到就用主屏工作区兜底。
    try {
        $scr = $null
        try { $scr = [System.Windows.Forms.Screen]::FromPoint([System.Windows.Forms.Cursor]::Position) } catch { }
        if ($null -eq $scr) { try { $scr = [System.Windows.Forms.Screen]::PrimaryScreen } catch { } }
        if ($null -ne $scr) {
            $r = $scr.WorkingArea
            if ($r.Width -gt 0 -and $r.Height -gt 0) {
                return @{ Left = [double]$r.Left; Top = [double]$r.Top; Right = [double]$r.Right; Bottom = [double]$r.Bottom }
            }
        }
    } catch { }
    # 兜底：SystemParameters.WorkArea 是 DIP，按窗口 DPI 折回像素（与拖拽同一套换算）
    $wa = [System.Windows.SystemParameters]::WorkArea
    $dpi = 1.0
    try { $dpi = Get-WindowDpiScale $window } catch { }
    if ($dpi -le 0) { $dpi = 1.0 }
    return @{
        Left   = ([double]$wa.Left * $dpi)
        Top    = ([double]$wa.Top * $dpi)
        Right  = ([double]$wa.Right * $dpi)
        Bottom = ([double]$wa.Bottom * $dpi)
    }
}

function Reset-PetPosition([string]$mode = 'center') {
    try {
        if ($null -eq $window) { return }
        if ($mode -ne 'bottom-right') { $mode = 'center' }

        # 1) 先放开一切「正在动」的状态，否则落位会被它们立刻改回去
        $script:dragStart = $null
        $state.dragging = $false
        $state.menuOpen = $false
        $script:clickPending = $false
        try { $script:clickTimer.Stop() } catch { }
        Stop-VdEnterWindowAnim
        $state.wanderTargetX = $null
        $state.wanderTargetY = $null
        $state.wanderLastDir = 'idle'
        # 给一小段静止期：走路开着时它不会立刻朝旧目标冲出去
        $state.wanderRestUntil = (Get-Date).AddMilliseconds(900)

        $hwnd = [IntPtr]::Zero
        try { $hwnd = ([System.Windows.Interop.WindowInteropHelper]::new($window)).Handle } catch { }
        $dpi = 1.0
        try { $dpi = Get-WindowDpiScale $window } catch { }
        if ($dpi -le 0) { $dpi = 1.0 }

        # 2) 真实窗口尺寸（像素）：优先问 Win32，问不到才用 WPF 的 DIP × DPI
        $pxW = 0.0; $pxH = 0.0
        if ($hwnd -ne [IntPtr]::Zero -and [bool]$script:windowDragAvailable) {
            try {
                $rc = New-Object KunPet.DragRect
                if ([KunPet.WindowDrag]::GetWindowRect($hwnd, [ref]$rc)) {
                    $pxW = [double]($rc.Right - $rc.Left)
                    $pxH = [double]($rc.Bottom - $rc.Top)
                }
            } catch { }
        }
        if ($pxW -le 0 -or $pxH -le 0) {
            $pxW = [double]$window.ActualWidth * $dpi
            $pxH = [double]$window.ActualHeight * $dpi
        }
        if ($pxW -le 0) { $pxW = 240.0 }
        if ($pxH -le 0) { $pxH = 240.0 }

        # 3) 落点（像素）
        $wa = Get-ResetWorkAreaPx
        $p = Get-ResetPos $wa $pxW $pxH $mode 24.0
        $tx = [int][math]::Round([double]$p.x)
        $ty = [int][math]::Round([double]$p.y)

        # 4) 落位：SetWindowPos 一次到位（像素精确）；不可用时退回 WPF 的 DIP
        $placed = $false
        if ($hwnd -ne [IntPtr]::Zero -and [bool]$script:windowDragAvailable) {
            try { $placed = [KunPet.WindowDrag]::MoveTo($hwnd, $tx, $ty) } catch { $placed = $false }
        }
        $script:syncingSize = $true
        try {
            if ($placed) {
                # 从真实窗口矩形反推 DIP，保证 Left/Top 与画面一致（不然下次保存的位置是错的）
                $rc2 = New-Object KunPet.DragRect
                if ([KunPet.WindowDrag]::GetWindowRect($hwnd, [ref]$rc2)) {
                    $window.Left = (Convert-PxToDip ([double]$rc2.Left) $dpi)
                    $window.Top  = (Convert-PxToDip ([double]$rc2.Top) $dpi)
                }
            } else {
                $window.Left = ($tx / $dpi)
                $window.Top  = ($ty / $dpi)
            }
        } finally {
            $script:syncingSize = $false
        }

        # 5) 尺寸基准对齐：不对齐的话，下一次气泡变长会按旧尺寸重锚，把小宠又推开
        $script:winW = [double]$window.ActualWidth
        $script:winH = [double]$window.ActualHeight
        $script:pendingPosW = 0.0
        $script:pendingPosH = 0.0
        # 重新抢一次置顶：找它的时候最怕被别的置顶/全屏窗口压住
        try { $window.Topmost = $false; $window.Topmost = $true } catch { }

        # 6) 虚拟桌面：小宠可能正躺在别的桌面，不搬过来 = 重置了也看不见
        $vdMoved = $false
        if ([bool]$script:vdeskInteropAvailable -and $hwnd -ne [IntPtr]::Zero) {
            try {
                if (-not [KunPet.VDesk]::IsOnCurrent($hwnd)) {
                    $cur = [KunPet.VDesk]::CurrentDesktopId()
                    if ($cur -and [KunPet.VDesk]::MoveTo($hwnd, $cur)) {
                        $vdMoved = $true
                        $script:vdLastGood = $cur
                        # fixed 模式：锚点跟着改到当前桌面，否则下一轮轮询又把它拽回旧桌面
                        if ([string]$state.vdMode -eq 'fixed') { $script:vdFixedGuid = $cur }
                        Play-DesktopEnterAnimation
                    }
                }
            } catch { }
        }

        Save-Settings
        $label = '画面中心'
        if ($mode -eq 'bottom-right') { $label = '右下角' }
        Show-Notice ('已回到' + $label) 4
        Write-Log ('reset position: mode={0} px=({1},{2}) size={3}x{4} dpi={5} vdMoved={6}' -f
                   $mode, $tx, $ty, [math]::Round($pxW), [math]::Round($pxH), $dpi, $vdMoved)
    } catch {
        Note-TickError 'reset-pos' $_
    }
}

# 子菜单两项：回到画面中心 / 回到右下角。
# 不做「父项点一下就是某个动作」——带下拉的项被点时下拉会同时展开，一次点击两件事反而别扭。
$miReset = [System.Windows.Forms.ToolStripMenuItem]::new('重置位置')
$miResetCenter = [System.Windows.Forms.ToolStripMenuItem]::new('回到画面中心')
$miResetCenter.add_Click({ try { Reset-PetPosition 'center' } catch { Note-TickError 'reset-center' $_ } })
$miReset.DropDownItems.Add($miResetCenter) | Out-Null
$miResetCorner = [System.Windows.Forms.ToolStripMenuItem]::new('回到右下角')
$miResetCorner.add_Click({ try { Reset-PetPosition 'bottom-right' } catch { Note-TickError 'reset-corner' $_ } })
$miReset.DropDownItems.Add($miResetCorner) | Out-Null
$menu.Items.Add($miReset) | Out-Null

# 「修复卡住状态」：万一交互状态卡死（拖拽/菜单残留导致点不动、气泡不更新），
# 一键复位。宠物窗口本身点不动时，托盘菜单是独立入口，这里永远够得着；
# 轮询里的看门狗会自动修绝大多数情况，这项是给它兜底 + 给用户一个主动开关。
$miUnstick = [System.Windows.Forms.ToolStripMenuItem]::new('修复卡住状态（点不动时用）')
$miUnstick.add_Click({
    try {
        $script:dragStart = $null
        $state.dragging = $false
        $state.menuOpen = $false
        $script:clickPending = $false
        try { $script:clickTimer.Stop() } catch { }
        try { $menu.Close() } catch { }
        try { $window.Topmost = $false; $window.Topmost = $true } catch { }
        Show-Notice '已重置交互状态' 5
        Write-Log 'manual unfreeze: interaction state reset'
    } catch {
        Note-TickError 'unfreeze' $_
    }
})
$menu.Items.Add($miUnstick) | Out-Null

# 桌面快捷方式：随机挑一只已安装的宠物做成图标。再点一次会换一只 / 换一帧。
$miShortcut = [System.Windows.Forms.ToolStripMenuItem]::new('创建桌面快捷方式')
$miShortcut.add_Click({
    try {
        $maker = Join-Path $script:logDir 'make-shortcut.ps1'
        if (-not (Test-Path -LiteralPath $maker)) {
            Show-Notice '找不到快捷方式脚本' 8
            return
        }
        # 丢后台：原来 WaitForExit 同步等 make-shortcut.ps1 跑完（画图标 + 建 .lnk，
        # 期间桌宠整个冻住几秒）。现在 UI 线程只登记任务，结果回来再更新托盘与气泡。
        Show-Notice '正在创建桌面快捷方式…' 4
        $bgMaker = [string]$maker
        $bgDir = [string]$script:logDir
        Start-BgOp {
            param($makerPath, $petDir)
            $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $psExe
            $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $makerPath + '" -PetDir "' + $petDir + '"'
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
            $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
            $proc = New-Object System.Diagnostics.Process
            $proc.StartInfo = $psi
            [void]$proc.Start()
            $outTask = $proc.StandardOutput.ReadToEndAsync()
            $errTask = $proc.StandardError.ReadToEndAsync()
            $proc.WaitForExit()
            $stdout = ''
            $stderr = ''
            try { $stdout = [string]$outTask.Result } catch { }
            try { $stderr = [string]$errTask.Result } catch { }
            return @{ code = [int]$proc.ExitCode; stdout = $stdout; stderr = $stderr }
        } @($bgMaker, $bgDir) {
            param($result, $errText)
            if ($errText) {
                Write-Log ('desktop shortcut failed: ' + $errText)
                Show-Notice '桌面快捷方式没做成，详情在日志里' 8
                return
            }
            if ($result.code -eq 0) {
                Update-TrayIcon
                $label = '随机小宠物'
                $metaPath = Join-Path $script:logDir 'assets\kun-pet-icon.json'
                if (Test-Path -LiteralPath $metaPath) {
                    try {
                        $m = Get-Content -LiteralPath $metaPath -Raw -Encoding UTF8 | ConvertFrom-Json
                        if ($m.displayName) { $label = [string]$m.displayName }
                    } catch { }
                }
                Show-Notice ("桌面快捷方式已放好`n这次的图标是「{0}」" -f $label) 8
                Write-Log ('desktop shortcut ready: ' + (([string]$result.stdout -replace '\s+', ' ').Trim()))
            } else {
                Write-Log ('desktop shortcut failed: ' + [string]$result.stderr)
                Show-Notice '桌面快捷方式没做成，详情在日志里' 8
            }
        } 'shortcut'
    } catch {
        Note-TickError 'shortcut' $_
        Show-Notice '桌面快捷方式没做成' 8
    }
})
$menu.Items.Add($miShortcut) | Out-Null
$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null
$miExit = [System.Windows.Forms.ToolStripMenuItem]::new('退出')
$miExit.add_Click({
    Write-Log 'exit requested'
    $notify.Visible = $false
    $window.Close()
})
$menu.Items.Add($miExit) | Out-Null

$notify.ContextMenuStrip = $menu
$notify.Visible = $true

# 菜单一开就冻住走动和重动画：否则鼠标移到菜单上时小宠接着跑，
# 菜单既卡又对不着宠物。
# Opening/Closed 同时覆盖右键、托盘图标、Ctrl+, 三条入口。
$menu.add_Opening({
    try { $state.menuOpen = $true } catch { }
})
$menu.add_Closed({
    try {
        $state.menuOpen = $false
        # 关菜单后歇一小下，避免一松手就立刻冲走
        if ($state.wanderEnabled) {
            $state.wanderRestUntil = (Get-Date).AddMilliseconds(800)
        }
    } catch { }
})

function Show-PetMenu {
    try {
        $state.menuOpen = $true
        # 每次打开都按当前设置重刷勾选：手改 kun-pet-settings.json、或设置被别的入口改过时，
        # 菜单不会还给用户看旧状态（多桌面那几项尤其容易被外部改）。
        try { Update-VdMenuChecks } catch { }
        try { Update-VdEnterAnimMenuChecks } catch { }
        # 先关一次：上次菜单若处于半开状态（Closed 偶发不触发，menuOpen 就卡 true），
        # 直接 Show 会把那个僵尸状态带进来；关掉能让状态机重新走一遍 Opening/Closed
        try { if ($menu.Visible) { $menu.Close() } } catch { }
        $menu.Show([System.Windows.Forms.Cursor]::Position)
    } catch {
        $state.menuOpen = $false
        Note-TickError 'show-menu' $_
    }
}

# 宠物子菜单：内置 + 已发现素材
function Rebuild-PetMenu {
    $petMenu.DropDownItems.Clear()
    $builtin = [System.Windows.Forms.ToolStripMenuItem]::new('内置形象')
    $builtin.Tag = -1
    $builtin.Checked = ($state.petMode -ne 'sprite')
    $builtin.add_Click({
        param($sender, $eventArgs)
        # 走统一入口：会把 petId 记成 'builtin' 并落盘，下次启动才会保持「内置形象」
        Set-PetSelection -1 $true
    })
    $petMenu.DropDownItems.Add($builtin) | Out-Null
    for ($i = 0; $i -lt $script:pets.Count; $i++) {
        $pet = $script:pets[$i]
        $itemLabel = $pet.Name
        # WebP 需要系统编解码器（Windows「WebP 图像扩展」）；探测失败时在菜单里标注
        $probe = Load-PetSheet $i
        if (-not $probe) {
            $ext = [System.IO.Path]::GetExtension($pet.Sheet).ToLowerInvariant()
            if ($ext -eq '.webp') { $itemLabel = $pet.Name + '（需 WebP 扩展）' }
            else { $itemLabel = $pet.Name + '（素材不可用）' }
        }
        $item = [System.Windows.Forms.ToolStripMenuItem]::new($itemLabel)
        $item.Tag = $i
        $item.Checked = ($state.petMode -eq 'sprite' -and $state.petIndex -eq $i)
        $item.add_Click({
            param($sender, $eventArgs)
            Set-PetSelection ([int]$sender.Tag) $true
        })
        $petMenu.DropDownItems.Add($item) | Out-Null
    }
    if ($script:pets.Count -eq 0) {
        $hint = [System.Windows.Forms.ToolStripMenuItem]::new('（未发现 petdex 素材）')
        $hint.Enabled = $false
        $petMenu.DropDownItems.Add($hint) | Out-Null
    }
}

try {
    $script:pets = @(Find-Pets)
    Write-Log ("pets discovered: {0}" -f $script:pets.Count)
} catch {
    Write-Log ("pet discovery failed: " + $_.Exception.Message)
}

# 载入用户设置（大小/素材/暂停/位置），再按 petId 恢复上次的形象。
# 顺序很重要：必须先把设置读进来，否则菜单勾选和实际形象都会停在默认值。
Load-Settings
# 上次保存的素材可能已被卸载、改名或（WebP 缺编解码器时）加载不了。
# 这种情况下自动回退到任一可用素材，而不是直接掉回默认形象。
$savedPetId = [string]$state.petId
if ($savedPetId -and $savedPetId -ne 'none' -and $savedPetId -ne 'builtin') {
    $restored = -1
    for ($i = 0; $i -lt $script:pets.Count; $i++) {
        if ([string]$script:pets[$i].Id -eq $savedPetId) { $restored = $i; break }
    }
    if ($restored -ge 0 -and (Test-PetLoadable $restored)) {
        Set-PetSelection $restored $false
        Write-Log ("pet restored from settings: {0}" -f $savedPetId)
    } else {
        $fallback = -1
        for ($i = 0; $i -lt $script:pets.Count; $i++) {
            if ((Test-PetLoadable $i) -and [string]$script:pets[$i].Id -ne $savedPetId) { $fallback = $i; break }
        }
        if ($fallback -ge 0) {
            Set-PetSelection $fallback $true
            Write-Log ("saved pet '{0}' unavailable; using '{1}' now (saved preference kept so it can be restored later)" -f $savedPetId, $script:pets[$fallback].Id)
            # 回退不覆盖用户原来的偏好：素材回来（重新安装 / 补上 WebP 扩展）后仍会恢复
            $state.petId = $savedPetId
            Save-Settings
        } else {
            $state.petMode = 'vector'; $state.petIndex = -1
            Rebuild-PetMenu
            Write-Log ("saved pet '{0}' unavailable and no usable material found; using built-in figure (petId kept for later)" -f $savedPetId)
        }
    }
} elseif ($savedPetId -eq 'builtin') {
    $state.petMode = 'vector'; $state.petIndex = -1
    Rebuild-PetMenu
    Write-Log 'pet restored from settings: builtin figure'
} else {
    # 从未保存过（首次运行）：给一个可用素材当默认，免得用户以为桌宠没反应
    $firstUsable = -1
    for ($i = 0; $i -lt $script:pets.Count; $i++) {
        if (Test-PetLoadable $i) { $firstUsable = $i; break }
    }
    if ($firstUsable -ge 0) {
        Set-PetSelection $firstUsable $true
        Write-Log ("no saved pet; defaulting to first usable material: {0}" -f $script:pets[$firstUsable].Id)
    } else {
        $state.petMode = 'vector'; $state.petIndex = -1
        Rebuild-PetMenu
        Write-Log 'no saved pet and no usable material; using built-in figure'
    }
}
Apply-Scale
Apply-Gap
Update-GapMenuChecks
Update-MultiMenuChecks
# 气泡配色：勾选状态 + 实际贴色都要跟着设置走（菜单在 Load-Settings 之前建的）
Apply-BubbleTheme $false
if ($state.paused) { $miPause.Text = '继续' }
$miFloat.Checked = [bool]$state.floating
# pi 开关的勾选状态要跟着设置走（菜单是在 Load-Settings 之前建的）
$miPi.Checked = [bool]$state.piEnabled
if ($script:piModuleLoaded) { Set-PiEnabled $state.piEnabled }
Write-Log ('pi compatibility: ' + $(if ($state.piEnabled) { 'enabled' } else { 'disabled' }))
# 随机移动开关的勾选同样要跟着设置走
$miWander.Checked = [bool]$state.wanderEnabled
Update-SpeedMenuChecks
Write-Log ('wander: ' + $(if ($state.wanderEnabled) { 'enabled' } else { 'disabled' }) + $(if (-not $script:wanderModuleLoaded) { ' (module missing!)' } else { '' }))
# 多桌面显示模式的勾选（菜单同样在 Load-Settings 之前建的）
Update-VdMenuChecks
# 切桌面入场动画的勾选同理
Update-VdEnterAnimMenuChecks
Write-Log ('virtual desktop: mode=' + [string]$state.vdMode + ' · enterAnim=' + [string]$state.vdEnterAnim + ' · interop=' + $(if ($script:vdeskInteropAvailable) { 'ok' } else { 'MISSING' }))
# 版本与更新模块状态：排查「检查更新点了没反应」时先看这两行
Write-Log ('version: ' + (Get-PetVersion) + ' · update module: ' + $(if ($script:updateModuleLoaded) { 'loaded' } else { 'MISSING' }) + ' · source: ' + (Get-UpdateSource))
# 启动时若处于暂停：先按当前状态画一帧，避免气泡停在上一个会话的旧文字或 "..."
if ($state.paused) { Render-PausedFrame }

# ---------------- 轮询 ----------------
# 看门狗游标（卡住自愈用，见下面 Add_Tick 顶部的说明）
$script:dragStuckTicks = 0
$script:menuStuckTicks = 0
$script:dragStart = $null
$pollTimer = New-Object System.Windows.Threading.DispatcherTimer
$pollTimer.Interval = [TimeSpan]::FromMilliseconds($Config.PollMs)
$script:lastTrimAt = Get-Date
$pollTimer.Add_Tick({
    try {
        # ---- 周期性内存修剪（v2.4.13 性能）----
        # 空闲态每 10 分钟把不再使用的工作集页面交还系统（见 Invoke-MemoryTrim）。
        # 条件不满足时这里只有一个日期比较，开销为零。
        if ((((Get-Date) - $script:lastTrimAt).TotalMinutes -ge 10) -and
            (-not [bool]$state.dragging) -and (-not [bool]$state.menuOpen) -and (-not [bool]$state.waiting) -and
            ([string]$state.mode -eq 'idle' -or [string]$state.mode -eq 'disconnected')) {
            $script:lastTrimAt = Get-Date
            Invoke-MemoryTrim
        }

        # ---- 卡住自愈（看门狗）：必须放在「拖拽/菜单跳过轮询」之前 ----
        # 两个真实发生过的卡死形态（用户反馈「宠物完全静止、操作不了」）：
        #   1) 拖拽状态残留：按下后 MouseUp 没送达（鼠标捕获被弹窗/菜单模态循环
        #      抢走、捕获失败被静默吞掉）→ dragging 永远为 true，轮询被跳过、
        #      气泡冻结；dragStart 残留更会让窗口在鼠标悬停时「粘」着光标跑。
        #   2) 菜单状态残留：WinForms 菜单 + WPF 无焦点窗口混用，Opening 触发后
        #      Closed 偶发不触发 → menuOpen 卡 true，气泡/轮询全部停更。
        # 两者都靠「实际输入状态」做权威裁决：左键根本没按下、菜单根本不可见，
        # 却还声称在拖拽/菜单开着 —— 连续几轮如此就强制复位并记日志。
        try {
            $lbPressed = ([System.Windows.Input.Mouse]::LeftButton -eq [System.Windows.Input.MouseButtonState]::Pressed)
            if ($lbPressed) {
                $script:dragStuckTicks = 0
            } elseif ([bool]$state.dragging -or $null -ne $script:dragStart) {
                $script:dragStuckTicks++
                if ($script:dragStuckTicks -ge 2) {
                    $script:dragStuckTicks = 0
                    Write-Log ('watchdog: cleared stuck drag state (dragging={0}, dragStart={1})' -f [bool]$state.dragging, ($null -ne $script:dragStart))
                    $script:dragStart = $null
                    $state.dragging = $false
                    try { $window.ReleaseMouseCapture() } catch { }
                }
            } else {
                $script:dragStuckTicks = 0
            }
            if ([bool]$state.menuOpen) {
                $menuReallyOpen = $true
                try { $menuReallyOpen = [bool]$menu.Visible } catch { $menuReallyOpen = $true }
                if ($menuReallyOpen) {
                    $script:menuStuckTicks = 0
                } else {
                    $script:menuStuckTicks++
                    if ($script:menuStuckTicks -ge 2) {
                        $script:menuStuckTicks = 0
                        Write-Log 'watchdog: cleared stuck menuOpen (menu not visible)'
                        $state.menuOpen = $false
                    }
                }
            } else {
                $script:menuStuckTicks = 0
            }
        } catch { }

        # ---- 后台任务收尾：把跑完的后台 runspace 结果交回 UI 线程执行回调 ----
        # 也要放在「跳过轮询」的 return 之前：菜单开着/拖拽时后台任务照样要能收尾。
        if ($script:bgOps.Count -gt 0) {
            try {
                $finished = @()
                foreach ($op in @($script:bgOps)) {
                    try { if ($op.handle.IsCompleted) { $finished += $op } } catch { }
                }
                foreach ($op in $finished) {
                    try { [void]$script:bgOps.Remove($op) } catch { }
                    $result = $null
                    $errText = ''
                    try {
                        $out = $op.ps.EndInvoke($op.handle)
                        if ($null -ne $out -and $out.Count -gt 0) { $result = $out[0] }
                    } catch {
                        $errText = $_.Exception.Message
                    } finally {
                        try { $op.ps.Dispose() } catch { }
                    }
                    try { & $op.onDone $result $errText } catch { Note-TickError ([string]$op.where) $_ }
                }
            } catch { Note-TickError 'bg-drain' $_ }
        }

        # 拖拽时跳过：轮询会读会话文件 / 打 HTTP，占住 UI 线程，
        # 跟 MouseMove 抢调度，窗口就会一顿一顿。拖一下通常不到 2 秒，漏一两轮没关系。
        $tickPlan = Get-PetTickPlan @{ dragging = [bool]$state.dragging; paused = [bool]$state.paused; menuOpen = [bool]$state.menuOpen; walking = (Test-PetIsWalking) }
        if (-not $tickPlan.poll) { return }
        # 注意：这里**不再**因为暂停而 return。暂停只冻结小宠的动画，
        # 任务气泡/进度/等待提示必须照常刷新（否则一暂停就什么都看不到了）。
        # 优先读会话投影缓存（始终可用），再退到插件端点，最后是活跃度兜底。
        # 插件端点每次都读：它额外提供「待审批」列表（可在桌宠上直接同意/拒绝）
        $snap = Get-StateFromHarness
        $dshSnap = Get-StateFromDsh
        # pi coding agent（并行数据源，可选）：扩展状态文件优先、会话尾随兜底。
        # 它拿不到就返回 $null，DSH 侧逻辑一行都不受影响。
        $piSnap = Get-StateFromPi
        # 插件通道变化只记一行日志：这是「审批时气泡没提示」最关键的排查线索
        $channelNow = $null
        if ($null -ne $dshSnap -and $dshSnap.ContainsKey('approvalChannel') -and $dshSnap.approvalChannel) {
            $channelNow = [string]$dshSnap.approvalChannel
        }
        if ($channelNow -ne $state.dshChannel) {
            $state.dshChannel = $channelNow
            if ($channelNow) {
                Write-Log ('plugin channel: ' + $channelNow)
            } else {
                Write-Log 'plugin channel: unavailable (/kun-pet/state 无响应，也没有新鲜的 kun-pet-state.json)'
            }
        }
        # pi 源通道变化同样只记一行（排查「pi 状态没上来」）
        $piChannelNow = $null
        if ($null -ne $piSnap) {
            $piChannelNow = 'sessions'
            try {
                if ($piSnap.ContainsKey('approvalChannel') -and $piSnap.approvalChannel -eq 'pi') { $piChannelNow = 'ext' }
            } catch { }
        }
        if ($piChannelNow -ne $state.piChannel) {
            $state.piChannel = $piChannelNow
            if ($piChannelNow) { Write-Log ('pi channel: ' + $piChannelNow) }
            elseif ($state.piEnabled) { Write-Log 'pi channel: unavailable (no sessions / no extension state file)' }
        }
        if ($null -eq $snap) {
            $snap = $dshSnap
        } elseif ($null -ne $dshSnap) {
            # 会话缓存里没有「权限审批」（只有提问），所以审批状态一律以插件端点为准：
            # 即使缓存认为“在干活”，只要有待审批就切成等待，否则桌宠不会提示你点同意/拒绝
            $mergeWait = $false
            try { $mergeWait = [bool]$dshSnap.waiting } catch { }
            if ($mergeWait) {
                $snap.mode = 'waiting'
                $snap.waiting = $true
                foreach ($k in @('waitingKind', 'waitingCount', 'waitingSeconds', 'message')) {
                    if ($dshSnap.ContainsKey($k) -and $null -ne $dshSnap[$k]) { $snap[$k] = $dshSnap[$k] }
                }
                if ($dshSnap.ContainsKey('pendingApprovals')) {
                    $snap['pendingApprovals'] = @($dshSnap['pendingApprovals'])
                    if (@($dshSnap['pendingApprovals']).Count -gt 0) { $snap['waitingKind'] = 'approval' }
                }
            }
        }

        # ---- pi 与 DSH 的多源仲裁 ----
        # 规则（高 → 低），关键在于「等待」永远优先，谁在等都要立刻喊人；
        # 其次错误，再次「刚收尾」，最后才是进展，避免一个源收工把另一个源的进展顶掉。
        $state.piActive = ($null -ne $piSnap)
        $state.piModel = ''
        $state.piProvider = ''
        if ($null -ne $piSnap) {
            try { if ($piSnap.piModel) { $state.piModel = [string]$piSnap.piModel } } catch { }
            try { if ($piSnap.piProvider) { $state.piProvider = [string]$piSnap.piProvider } } catch { }
        }

        if ($null -eq $snap -and $null -ne $piSnap) {
            # 只有 pi 在跑
            $snap = $piSnap
            $state.agentSource = 'pi'
        } elseif ($null -ne $snap -and $null -ne $piSnap) {
            # 两边都有：按优先级合并。
            # 【不原地改快照】$snap 往往直接引用某个源的**节流缓存对象**（Get-StateFromHarness
            # 1 秒节流 / pi 源 2 秒节流都原样返回缓存）。过去直接往 $snap 上写
            # progressLines/message/toolCount，等于把合并结果写进了缓存 —— 下一帧再合并一次
            # 就变成 [DSH] [DSH] …，气泡每 500ms 变宽一次，正是 pi+DSH 同时在跑时「一闪一闪」。
            # 现在合并产物全部写进一个新哈希表，任何源的缓存都保持只读。
            # 合并快照标记 combinedSource='dsh+pi'（而不是复用 source 字段）：
            # Update-Alerts 用 source 判定「能不能喊人」，把 'dsh+pi' 写进 source 会让
            # 两边同时在跑时的完成/等待提醒被当成兜底来源而静音。
            $dshWaiting = $false; $piWaiting = $false
            try { $dshWaiting = [bool]$snap.waiting } catch { }
            try { $piWaiting = [bool]$piSnap.waiting } catch { }
            $dshRunning = ($snap.mode -eq 'working' -or $snap.mode -eq 'review')
            $piRunning = ($piSnap.mode -eq 'working' -or $piSnap.mode -eq 'review')
            $combined = $null

            if ($dshWaiting -or $piWaiting) {
                # 任一侧在等你，就以那一侧为准（两侧都在等时优先 DSH，气泡仍会显示等待）
                if ($piWaiting -and -not $dshWaiting) {
                    $snap = $piSnap
                    $state.agentSource = 'pi'
                } else {
                    $state.agentSource = 'dsh+pi'
                }
            } elseif ($piSnap.mode -eq 'failed' -and $snap.mode -ne 'failed') {
                $snap = $piSnap
                $state.agentSource = 'pi'
            } elseif ($dshRunning -and $piRunning) {
                # 两边都在跑：并列显示，各自带前缀（复用「多任务展示」三种模式）
                $state.agentSource = 'dsh+pi'
                $merged = @()
                foreach ($l in @($snap.progressLines)) {
                    if ($l) { $merged += ('[DSH] ' + ([string]$l -replace '^·\s*', '')) }
                }
                foreach ($l in @($piSnap.progressLines)) {
                    # pi 会话尾随自己已经加了「· [pi] 」前缀（多窗口区分用），别再加一层
                    if ($l -and ([string]$l -notmatch '(^| )\[pi\]')) { $merged += ('[pi] ' + ([string]$l -replace '^·\s*', '')) }
                    elseif ($l) { $merged += ([string]$l -replace '^·\s*', '') }
                }
                if ($merged.Count -eq 0) {
                    $merged += ('[DSH] ' + [string]$snap.message)
                    $merged += ('[pi] ' + [string]$piSnap.message)
                }
                # 任务数用两侧真实计数相加，而不是假设 DSH 只有 1 个
                $dshAgents = 0
                try { $dshAgents = [int]$snap.runningAgents } catch { $dshAgents = 1 }
                if ($dshAgents -le 0) { $dshAgents = 1 }
                $totalAgents = $dshAgents + [int]$piSnap.runningAgents
                if ($totalAgents -le 0) { $totalAgents = 2 }
                $toolSum = 0
                try { $toolSum = [int]$snap.toolCount + [int]$piSnap.toolCount } catch { $toolSum = [int]$snap.toolCount }
                $lastToolValue = $null
                try { if ($snap.lastTool) { $lastToolValue = [string]$snap.lastTool } } catch { }
                if (-not $lastToolValue) { try { if ($piSnap.lastTool) { $lastToolValue = [string]$piSnap.lastTool } } catch { } }
                $combined = @{
                    mode          = [string]$snap.mode
                    seq           = [int]$snap.seq
                    source        = 'harness'
                    combinedSource = 'dsh+pi'
                    message       = ('{0} 个任务进行中（DSH + pi）' -f $totalAgents)
                    progressLines = @($merged)
                    # 计数与工具名取两边的合并值，让「第 N 次工具调用」不至于偏小
                    toolCount     = $toolSum
                    lastTool      = $lastToolValue
                }
                $snap = $combined
            } elseif ($piRunning -and -not $dshRunning) {
                # DSH 闲着、pi 在跑 → 用 pi（否则 pi 的进展永远显示不出来）
                $snap = $piSnap
                $state.agentSource = 'pi'
            } elseif ($dshRunning) {
                $state.agentSource = 'dsh'
            } else {
                # 都不在跑：谁「刚收尾」就用谁，否则保持 DSH 空闲态
                $piRecent = ($piSnap.completedAt -gt 0 -and (Get-EpochMs - [double]$piSnap.completedAt) -lt 20000)
                $dshRecent = ($snap.completedAt -gt 0 -and (Get-EpochMs - [double]$snap.completedAt) -lt 20000)
                if ($piRecent -and -not $dshRecent) {
                    $snap = $piSnap
                    $state.agentSource = 'pi'
                } else {
                    $state.agentSource = 'dsh+pi'
                }
            }
        } else {
            $state.agentSource = 'dsh'
        }

        # 【v2.4.6 修闪·重写】真实源偶尔空一轮（节流窗口 / 后台 HTTP 在途）不代表 DSH 没了。
        # v2.4.5 的实现有两个 bug，正是它们造成「进行中… ↔ 正在处理：…」每 500ms 翻转：
        #   a) 粘住时合成只有 mode/source/seq 的瘦快照 —— 缺 progressLines/detail/taskText，
        #      Update-Alerts 把 taskLines 改写成「进行中…」，下一轮真扫描又写回详情行；
        #   b) 空快照时先把 lastRealSourceAt 刷新成当前时刻，再算 sinceReal —— 永远 ≈ 0，
        #      粘性窗口永不过期，真实源真消失后 mode 也永久粘住旧值（脏文字残留）。
        # 正确做法：只在**拿到真实快照**时刷新 lastRealSourceAt；粘住时**原样复用上一帧
        # 的完整快照**（progressLines 等字段齐全，taskLines 内容不变，气泡不闪）。
        if ($null -ne $snap) {
            $script:lastRealSourceAt = Get-Date
            $script:lastRealSnap = $snap
        } else {
            $sinceReal = ((Get-Date) - $script:lastRealSourceAt).TotalSeconds
            if ($sinceReal -lt 6 -and $null -ne $script:lastRealSnap) {
                # 6 秒内：原样复用上一帧完整快照（无新信息但显示稳定）
                $snap = $script:lastRealSnap
            } else {
                $snap = Get-StateFromSessions
                if ($null -eq $snap) { $snap = @{ mode = 'disconnected'; source = 'none' } }
            }
        }
        $state.lastSource = $snap.source
        Update-ApprovalPanel $dshSnap
        # 记下气泡要用的等待信息（权限 / 提问都记）：动画定时器据此渲染醒目气泡
        $state.waiting = $false
        $state.waitingKind = $null
        $state.waitingSeconds = 0
        $state.questionText = ''
        $state.questionHeader = ''
        $state.questionDetail = ''
        $state.questionOptions = @()
        $state.questionMulti = $false
        $state.questionKind = ''
        $state.questionApprove = ''
        $state.questionKey = ''
        if ($snap.ContainsKey('waiting')) { $state.waiting = [bool]$snap.waiting }
        if ($snap.ContainsKey('waitingKind') -and $snap.waitingKind) { $state.waitingKind = [string]$snap.waitingKind }
        if ($snap.ContainsKey('waitingSeconds')) { $state.waitingSeconds = [int]$snap.waitingSeconds }
        if ($snap.ContainsKey('questionText') -and $snap.questionText) { $state.questionText = [string]$snap.questionText }
        if ($snap.ContainsKey('questionHeader') -and $snap.questionHeader) { $state.questionHeader = [string]$snap.questionHeader }
        if ($snap.ContainsKey('questionDetail') -and $snap.questionDetail) { $state.questionDetail = [string]$snap.questionDetail }
        if ($snap.ContainsKey('questionOptions')) { $state.questionOptions = @($snap.questionOptions) }
        if ($snap.ContainsKey('questionMulti')) { $state.questionMulti = [bool]$snap.questionMulti }
        if ($snap.ContainsKey('questionKind') -and $snap.questionKind) { $state.questionKind = [string]$snap.questionKind }
        if ($snap.ContainsKey('questionApprove') -and $snap.questionApprove) { $state.questionApprove = [string]$snap.questionApprove }
        if ($snap.ContainsKey('questionKey') -and $snap.questionKey) { $state.questionKey = [string]$snap.questionKey }
        # 每次都调用 Set-Mode：其内部对“模式未变”会立即返回，
        # 因此既能保证模式变化时立刻切换动画，又不会重复触发。
        # （不能只在 seq 变化时调用：等待确认等模式变化时轮次/步骤可能没变）
        if ($snap.ContainsKey('seq')) { $state.seq = $snap.seq }
        Set-Mode $snap.mode
        # 主动提醒（等待确认 / 任务结束）——暂停时同样要喊人
        Update-Alerts $snap
    } catch { Note-TickError 'poll' $_ }
})
$pollTimer.Start()

# ---------------- 随机移动：驱动窗口 ----------------
# 纯几何计算在 kun-pet-wander.ps1；这里负责「什么时候能动、每帧挪多少」。
#
# 为什么必须做这些「不动」的判断（否则会很难用）：
#   1) 拖拽中：用户正抓着它，程序再去改 Left/Top 会跟鼠标打架、手感炸裂
#   2) 暂停：暂停的语义是「冻结小宠」，这时候还满屏跑就自相矛盾
#   3) 需要你介入（等审批 / 等回答）：审批面板上有 ✓/✗ 按钮，
#      宠物一边飘一边等你点，按钮会跑掉，可能点错
#   4) 右键/托盘菜单开着：鼠标会离开窗口，必须靠 menuOpen 刹住
#   6) 鼠标穿透关闭时……不重要；穿透开着时本来就点不到，照常跑
$script:wanderSpeed = 3.0          # 每帧像素（40ms/帧 → 约 75px/s，比走路慢一点，不吓人）
$script:wanderRestMinMs = 1200     # 到达后最少歇多久
$script:wanderRestMaxMs = 5000     # 最多歇多久
function Test-PetIsWalking {
    if (-not [bool]$state.wanderEnabled) { return $false }
    $dir = [string]$state.wanderLastDir
    return ($dir -eq 'running-left' -or $dir -eq 'running-right')
}

function Update-Wander {
    try {
        if (-not $script:wanderModuleLoaded) { return }
        # 所有「什么时候不许动」的判断都集中在模块的 Test-WanderAllowed 里。
        # 这样自测能直接验证那份逻辑本身，而不是验证一份可能走样的复制品。
        $allowed = Test-WanderAllowed @{
            enabled       = [bool]$state.wanderEnabled
            paused        = [bool]$state.paused
            dragging      = [bool]$state.dragging
            menuOpen      = [bool]$state.menuOpen
            waiting       = [bool]$state.waiting
            approvalCount = @($state.approvalItems).Count
            winLeft       = [double]$window.Left
            winTop        = [double]$window.Top
        }
        if (-not $allowed) { return }

        $w = [double]$window.ActualWidth
        $h = [double]$window.ActualHeight
        if ($w -le 0 -or $h -le 0) { return }
        # 在宠物当前所在的那块屏的工作区里溜达（不是主屏 WorkArea，也不是跨屏并集），
        # 并且每帧都按「整窗完整可见」夹紧。目标点每轮也重新投影到当前工作区，
        # 这样行走途中改分辨率/任务栏换边，它也不会一直顶着旧目标撞边。
        $areas = @(Get-PetWorkAreasDip (Get-WindowDpiScale $window))
        if ($areas.Count -eq 0) { return }
        $curX = [double]$window.Left
        $curY = [double]$window.Top
        $fit = Get-PetContainedPos $areas $w $h $curX $curY
        if ($null -eq $fit -or $null -eq $fit.area) { return }
        $wa = $fit.area
        if ([math]::Abs([double]$fit.x - $curX) -gt 0.01 -or [math]::Abs([double]$fit.y - $curY) -gt 0.01) {
            $script:syncingSize = $true
            try { $window.Left = [double]$fit.x; $window.Top = [double]$fit.y }
            finally { $script:syncingSize = $false }
            $curX = [double]$fit.x; $curY = [double]$fit.y
        }

        $now = Get-Date
        # 歇够了才挑新目标
        if ($now -lt $state.wanderRestUntil) { return }

        if ($null -eq $state.wanderTargetX -or $null -eq $state.wanderTargetY) {
            $t = Get-WanderTarget $wa $w $h $curX $curY 140
            $state.wanderTargetX = [double]$t.x
            $state.wanderTargetY = [double]$t.y
        } else {
            $t = Get-WanderClamped $wa $w $h ([double]$state.wanderTargetX) ([double]$state.wanderTargetY)
            $state.wanderTargetX = [double]$t.x
            $state.wanderTargetY = [double]$t.y
        }

        $step = Get-WanderStep $curX $curY `
                               ([double]$state.wanderTargetX) ([double]$state.wanderTargetY) $script:wanderSpeed
        $point = Get-WanderClamped $wa $w $h ([double]$step.x) ([double]$step.y)
        # 取整：素材形态下亚像素位移会让整张像素贴图每帧重采样（就是那个「频闪」），
        # 所以走动也用整数坐标，画面是稳的。
        $minXi = [math]::Ceiling([double]$wa.Left); $minYi = [math]::Ceiling([double]$wa.Top)
        $maxXi = [math]::Floor([double]$wa.Right - $w); $maxYi = [math]::Floor([double]$wa.Bottom - $h)
        if ($maxXi -lt $minXi) { $maxXi = $minXi }
        if ($maxYi -lt $minYi) { $maxYi = $minYi }
        $nx = [math]::Min([math]::Max([math]::Round([double]$point.x), $minXi), $maxXi)
        $ny = [math]::Min([math]::Max([math]::Round([double]$point.y), $minYi), $maxYi)
        if ([double]$window.Left -ne $nx) { $window.Left = $nx }
        if ([double]$window.Top -ne $ny) { $window.Top = $ny }

        if ($step.arrived) {
            # 到点了：清目标 + 随机歇一会儿，避免像无头苍蝇一样一刻不停
            $state.wanderTargetX = $null
            $state.wanderTargetY = $null
            $restMs = Get-Random -Minimum $script:wanderRestMinMs -Maximum ($script:wanderRestMaxMs + 1)
            $state.wanderRestUntil = (Get-Date).AddMilliseconds($restMs)
            $state.wanderLastDir = 'idle'
        } elseif ($step.dir) {
            # 记住这一帧的朝向：动画定时器据此播放 running-left / running-right
            $state.wanderLastDir = [string]$step.dir
        }
    } catch {
        Note-TickError 'wander' $_
    }
}

# ---------------- 动画 ----------------
$script:phase = 0.0
$script:chromeTickN = 0
$animTimer = New-Object System.Windows.Threading.DispatcherTimer
$animTimer.Interval = [TimeSpan]::FromMilliseconds($Config.AnimFpsMs)
$animTimer.Add_Tick({
    try {
        $pausedNow = [bool]$state.paused
        # 【v2.4.13 性能】自适应频率：暂停 / 完全静止时画面上没有任何逐帧动画
        # （帧不推进、浮动不动、相位冻结），tick 只剩气泡/提示这类文字刷新，
        # 250ms 一轮绰绰有余 —— 40ms 全速跑是纯浪费。恢复动画（继续/换速度）
        # 后下一轮立刻回到 40ms，最多 250ms 的过渡延迟，肉眼不可见。
        # 两个降速档里 $script:phase 都不参与画面（paused 分支整段跳过；
        # still 分支相位冻结），所以切换间隔不需要补偿相位步进。
        $slowNow = $pausedNow -or ([string]$state.animSpeed -eq 'still')
        $wantMs = if ($slowNow) { 250.0 } else { [double]$Config.AnimFpsMs }
        if ([double]$animTimer.Interval.TotalMilliseconds -ne $wantMs) {
            $animTimer.Interval = [TimeSpan]::FromMilliseconds($wantMs)
        }
        $tickPlan = Get-PetTickPlan @{ dragging = [bool]$state.dragging; paused = $pausedNow; menuOpen = [bool]$state.menuOpen; walking = (Test-PetIsWalking) }
        # 显示动作用局部变量，不回写 $state.action：
        # 拖拽/反应是临时覆盖，回写会导致松手后动作卡住不回待机
        $action = $state.action
        if ($state.reaction -and (Get-Date) -lt $state.reactionEnd) {
            $action = [string]$state.reaction
        } elseif ($state.reaction) {
            # 反应到期：清掉临时覆盖，回到模式对应的动作
            $state.reaction = $null
            if ($ModeToActionMap.ContainsKey($state.mode)) {
                $state.action = $ModeToActionMap[$state.mode]
            } else {
                $state.action = 'idle'
            }
            $action = $state.action
        }
        if ($state.dragging) { $action = $state.dragDir }

        # 随机移动：先挪窗口（内部会自己判断能不能动），再决定播哪个动作。
        # 放在这里（而不是轮询定时器）是因为它要跟动画同步：40ms 一步走着才顺，
        # 500ms 一步会变成一跳一跳的。
        # 切桌面入场过渡期间暂停 wander，等过渡结束再继续走
        if ($tickPlan.wander -and -not (Test-VdEnterBusy)) { Update-Wander }
        if (-not $state.dragging -and -not ($state.reaction -and (Get-Date) -lt $state.reactionEnd)) {
            $dir = [string]$state.wanderLastDir
            if ([bool]$state.wanderEnabled -and ($dir -eq 'running-left' -or $dir -eq 'running-right')) {
                # 正在走动 → 播朝那个方向跑的动作，让「在移动」一眼可见
                $action = $dir
            }
        }

        # 暂停 = 只冻结小宠本身：不推进帧、不做浮动/缩放、不重画形象。
        # 下面的气泡/进度/等待提示一律照常刷新（这是暂停时唯一还在动的东西）。
        if (-not $pausedNow) {
        # 浮动相位随速度缩放：慢速时呼吸/浮动也放慢；still 时相位不动（完全静止）
        if ($state.animSpeed -eq 'still') {
            # 相位不推进
        } else {
            $script:phase += 0.09 * [double]$state.animSpeed
        }

        # 帧推进
        $anim = $ActionAnimMap[$action]
        if (-not $anim) { $anim = $ActionAnimMap['idle'] }
        $now = Get-Date
        # 【v2.4.5】动作速度：$state.animSpeed = 0.5（慢）/ 1（正常）/ 2（快）/ 'still'（完全静止）。
        # still 时不推进帧也不浮动 —— 帧冻结但气泡照常（用户要求「最慢就是不动」）。
        if ($state.animSpeed -eq 'still') {
            # 完全静止：不推进帧。frameAt 持续刷新，恢复速度后从当前帧平滑继续。
            $state.frameAt = $now
        } elseif (($now - $state.frameAt).TotalMilliseconds -ge ([double]$anim.fps / [double]$state.animSpeed)) {
            $state.frame = $state.frame + 1
            $state.frameAt = $now
        }
        # 16 向视线：约每 700ms 顺时针一格。
        # 【v2.4.13】只在快速档推进：减速档（暂停/完全静止）里视线跟着冻结 ——
        # 「完全静止」本来就该连眼神都不动，而且慢速档下按 tick 计数会越转越慢。
        if (-not $slowNow) {
            $state.lookTick = $state.lookTick + 1
            if ($state.lookTick -ge 18) {
                $state.lookTick = 0
                $state.lookIndex = ($state.lookIndex + 1) % 16
            }
        }

        $amp = [double]$anim.amp
        $wobble = [double]$anim.wobble
        $floatX = 0.0
        $floatY = 0.0
        # 拖着走的时候不要再做窗口内浮动：分层窗每帧重绘会跟 SetWindowPos 抢，更卡
        if ($state.floating -and -not $state.dragging -and $state.animSpeed -ne 'still') {
            $floatY = [math]::Sin($script:phase) * $amp
            if ($wobble -gt 0) { $floatX = [math]::Sin($script:phase * 2.4) * $wobble }
        }
        $alerting = ((Get-Date) -lt $state.alertFlashUntil)
        if ($state.petMode -eq 'sprite') {
            # 像素素材：位移取整 + 不做逐帧缩放。
            # 亚像素位移/连续缩放会让整张贴图每帧重新重采样（像素边缘来回抖），
            # 也就是「频闪」；整数位移 + 固定缩放后每帧栅格完全一致，画面是稳的。
            if ($alerting) { $floatY = $floatY - [math]::Round(6.0 * [math]::Abs([math]::Sin($script:phase * 3.0))) }
            $snapX = [math]::Round($floatX)
            $snapY = [math]::Round($floatY)
            if ([double]$floatTransform.X -ne $snapX) { $floatTransform.X = $snapX }
            if ([double]$floatTransform.Y -ne $snapY) { $floatTransform.Y = $snapY }
            if ([double]$petScale.ScaleX -ne 1.0) { $petScale.ScaleX = 1.0; $petScale.ScaleY = 1.0 }
        } else {
            # 矢量形象是纯路径，缩放不会重采样位图，保留呼吸/脉冲效果
            $scaleNow = 1.0 + [math]::Sin($script:phase) * 0.02
            if ($alerting) { $scaleNow = $scaleNow + 0.07 + [math]::Sin($script:phase * 2.0) * 0.05 }
            $petScale.ScaleX = $scaleNow
            $petScale.ScaleY = $scaleNow
            $floatTransform.X = $floatX
            $floatTransform.Y = $floatY
        }

        if ($state.petMode -eq 'sprite') {
            Show-PetFrame $action
        } else {
            Update-VectorLook $action
        }
        }   # ← 暂停分支结束：以下气泡/进度/提示在暂停时也照常刷新

        # 拖拽中冻结气泡/底部提示：SizeToContent 一改字就改窗口尺寸，
        # SizeChanged 再去改 Left/Top，跟鼠标抢位置，拖着就会卡。
        if (-not $tickPlan.updateChrome) { return }

        # ---- 文字刷新节流（v2.4.13 性能）----
        # 气泡/进度/底部提示这一段有几十条语句 + 每帧重新拼字符串，快速档 25Hz
        # 全速跑是空闲 CPU 的大头之一；而文字本来就不追求逐帧时效（时长提示
        # 特意用分钟粒度防闪），160ms 的延迟肉眼不可见。快速档每 4 轮跑一次；
        # 减速档（250ms）本来就慢，每轮都跑。
        if (-not $slowNow) {
            $script:chromeTickN = ($script:chromeTickN + 1) -band 3
            if ($script:chromeTickN -ne 0) { return }
        }

        # ---- 等待用户介入：气泡给「不一样的、看得懂」的提示 ----
        # 权限审批（桌宠上可直接 ✓/✗）与 Agent 提问（带选项）分开措辞，配色也不同，
        # 桌面上扫一眼就知道任务停在哪、要你选什么。
        $waitItems = @($state.approvalItems)
        $waitedLabel = ''
        if ([int]$state.waitingSeconds -gt 0) { $waitedLabel = '（已等 {0} 秒）' -f [int]$state.waitingSeconds }
        $bubbleValue = ''
        $waitProgress = ''
        $waitKindLabel = ''
        if ($waitItems.Count -gt 0) {
            $waitKindLabel = 'approval'
            $it = $waitItems[0]
            $bubbleValue = '⏳ 需要你确认权限' + $waitedLabel
            $waitLines = @('工具：' + [string]$it.toolName)
            $reason = ''
            try { if ($it.reason) { $reason = [string]$it.reason } } catch { }
            if ($reason) { $waitLines += ('原因：' + (Limit-Text $reason 36)) }
            if ([string]$state.approvalChannel -eq 'file') {
                # 只有状态快照文件通道：气泡照样提示，但决策要回 Harness 做
                $waitLines += '切回 Harness 窗口点「同意 / 拒绝」'
            } elseif (-not [bool]$state.approvalAnswerable) {
                # 插件已经把这次请求交给 Harness 的确认框了：桌宠只提示，不再给按钮
                $waitLines += 'Harness 已弹出确认框，去窗口里点'
            } else {
                $waitLines += '桌宠上点「✓同意 / ✗拒绝」'
            }
            if ($waitItems.Count -gt 1) { $waitLines += ('另有 {0} 个待确认' -f ($waitItems.Count - 1)) }
            $waitProgress = ($waitLines -join "`n")
        } elseif ($state.waiting -or $state.mode -eq 'waiting') {
            $waitKindLabel = 'question'
            $opts = @($state.questionOptions)
            $qt = [string]$state.questionText
            $waitLines = @()
            if ([string]$state.questionKind -eq 'plan-review') {
                # Agent 提交了方案等你批准（ask_user_question 的 plan-review intent）
                $bubbleValue = '📋 需要你确认方案' + $waitedLabel
                if ($qt) { $waitLines += (Limit-Text $qt 46) }
                if ([string]$state.questionDetail) { $waitLines += (Limit-Text ([string]$state.questionDetail) 40) }
                if ([string]$state.questionApprove) { $waitLines += ('同意请点：' + [string]$state.questionApprove) }
                $waitLines += '切回 Harness 看方案全文'
            } else {
                $multiLabel = ''
                if ($state.questionMulti) { $multiLabel = '（可多选）' }
                $bubbleValue = '❓ 需要你选一下' + $multiLabel + $waitedLabel
                if ($qt) { $waitLines += ('问题：' + (Limit-Text $qt 44)) }
                elseif ($state.progressText) { $waitLines += (Limit-Text ([string]$state.progressText) 44) }
                if ([string]$state.questionDetail) { $waitLines += ('说明：' + (Limit-Text ([string]$state.questionDetail) 36)) }
                for ($oi = 0; $oi -lt [math]::Min(4, $opts.Count); $oi++) {
                    # 【v2.4.6】选项元素可能是对象而非字符串（不同插件版本的 ask_user_question
                    # 载荷有差异），直接字符串化会把类型名/碎片拼进气泡（用户截图里
                    # 的「· 1】】」脏文字）。取 label 类字段；取不到就丢弃，绝不让碎片上屏。
                    $ov = $opts[$oi]
                    $olabel = $null
                    if ($ov -is [string]) { $olabel = $ov }
                    else {
                        foreach ($f in @('label', 'text', 'title', 'value', 'name')) {
                            try { if ($ov.$f) { $olabel = [string]$ov.$f; break } } catch { }
                        }
                    }
                    if ($olabel) { $waitLines += ('{0}) {1}' -f ($oi + 1), (Limit-Text $olabel 40)) }
                }
                if ($opts.Count -gt 4) { $waitLines += ('… 共 {0} 个选项' -f $opts.Count) }
                if ($opts.Count -eq 0) { $waitLines += '切回 Harness 窗口作答' }
            }
            $waitProgress = ($waitLines -join "`n")
        }

        if (-not $bubbleValue) {
            $bubbleValue = '怎么还不来找我~有事找我'
            if ($BubbleMap.ContainsKey($action)) { $bubbleValue = $BubbleMap[$action] }
            if ($action -eq 'idle' -and $state.mode -eq 'disconnected') { $bubbleValue = $BubbleMap['disconnected'] }
        }
        # 临时提示（检查更新的结果等）**优先级最高**：它是有时效的操作反馈，
        # 必须盖过「等待介入」「进行中」这些常态文案，否则用户点了菜单却看不到回应。
        # 判断逻辑在 kun-pet-ui.ps1 里（纯函数，可自测，测试直接调它）。
        $rb = Resolve-BubbleText $bubbleValue $state.noticeText $state.noticeUntil (Get-Date)
        $bubbleValue = $rb.bubble
        if ([string]$state.noticeText -ne [string]$rb.noticeText) { $state.noticeText = $rb.noticeText }
        if ($bubbleTextEl.Text -ne $bubbleValue) { $bubbleTextEl.Text = $bubbleValue }

        # 气泡可见性：有话可说才显示。没任务、没提示、没反应时，过完宽限期就
        # 整体收起（含小尾巴），「怎么还不来找我~」不再常驻桌面；
        # 一有新内容（任务开始 / 等你确认 / 临时提示 / 你点了它）立即重新展开。
        # 判定逻辑在 kun-pet-ui.ps1（纯函数，tests/test-notice.ps1 直接测它）。
        $worthShowing = (
            ($waitKindLabel -ne '') -or
            (([string]$rb.noticeText) -ne '') -or
            (([string]$state.progressText) -ne '') -or
            ($null -ne $state.reaction -and (Get-Date) -lt $state.reactionEnd) -or
            ([string]$state.mode -eq 'failed')
        )
        $bvis = Resolve-BubbleVisibility $worthShowing $script:bubbleIdleSince (Get-Date)
        $script:bubbleIdleSince = $bvis.idleSince
        $bubbleVis = if ($bvis.visible) { 'Visible' } else { 'Collapsed' }
        if ([string]$bubbleWrapEl.Visibility -ne $bubbleVis) { $bubbleWrapEl.Visibility = $bubbleVis }

        # 等待提示换配色：提问=琥珀，审批=绿（与面板上的 ✓/✗ 呼应）
        if ($script:bubbleTint -ne $waitKindLabel) {
            $script:bubbleTint = $waitKindLabel
            if ($waitKindLabel -eq 'approval') {
                $bubbleEl.Background = $script:brushWaitApproval
                $bubbleEl.BorderBrush = $script:brushWaitApprovalBorder
                $bubbleTailEl.Fill = $script:brushWaitApproval
                $bubbleTailEl.Stroke = $script:brushWaitApprovalBorder
            } elseif ($waitKindLabel -eq 'question') {
                $bubbleEl.Background = $script:brushWaitQuestion
                $bubbleEl.BorderBrush = $script:brushWaitQuestionBorder
                $bubbleTailEl.Fill = $script:brushWaitQuestion
                $bubbleTailEl.Stroke = $script:brushWaitQuestionBorder
            } else {
                $bubbleEl.Background = $script:brushBubble
                $bubbleEl.BorderBrush = $script:brushBubbleBorder
                $bubbleTailEl.Fill = $script:brushBubble
                $bubbleTailEl.Stroke = $script:brushBubbleBorder
            }
        }

        # 进展详情直接显示在气泡内（贴近形象，一眼可见）；
        # 轮换模式下每帧检查是否该切到下一个任务
        Apply-ProgressDisplay
        $progressValue = [string]$state.progressText
        if ($waitProgress) { $progressValue = $waitProgress }
        $targetProgressVis = 'Collapsed'
        if ($progressValue) { $targetProgressVis = 'Visible' }
        if ([string]$progressTextEl.Visibility -ne $targetProgressVis) { $progressTextEl.Visibility = $targetProgressVis }
        if ($progressValue -and $progressTextEl.Text -ne $progressValue) { $progressTextEl.Text = $progressValue }

        # 尺寸随缩放（气泡尾巴与文字同步，保证贴合不脱节）；只在真的变了才写，
        # 避免每帧无谓地触发一次布局
        $tailScale = [math]::Max(0.85, [math]::Min([double]$state.scale, 1.6))
        $tailW = [math]::Round(16 * $tailScale, 1)
        $tailH = [math]::Round(10 * $tailScale, 1)
        if ([double]$bubbleTailEl.Width -ne $tailW) { $bubbleTailEl.Width = $tailW }
        if ([double]$bubbleTailEl.Height -ne $tailH) { $bubbleTailEl.Height = $tailH }

        $elapsedSec = [int]((Get-Date) - $state.modeStart).TotalSeconds
        $sourceLabel = switch ($state.lastSource) {
            'harness'  { 'Harness 实时' }
            'dsh'      { 'DSH 插件接口' }
            'dsh-file' { 'DSH 插件快照文件' }
            'pi'       { 'pi coding agent' }
            'sessions' { '会话活跃度（兜底）' }
            default    { '未连接' }
        }
        # 两个源同时在用（气泡里并列显示 [DSH]/[pi]）时，底部标注出来，
        # 否则只看到 "Harness 实时" 会以为 pi 那部分没生效。
        if ($state.agentSource -eq 'dsh+pi' -and $state.piActive) {
            $sourceLabel = $sourceLabel + ' + pi'
        }
        # pi 模型名（DSH 路径拿不到）：只在启用了 pi 且确实读到模型时才显示
        $piLabel = ''
        if ($state.piEnabled -and $state.piModel) {
            $piLabel = ' · pi ' + (Limit-Text ([string]$state.piModel) 26)
        }
        $pauseLabel = ''
        if ($state.paused) { $pauseLabel = ' · 已暂停' }
        # 版本号放在底部：用户能一眼看到自己跑的是哪一版（排查/确认更新是否生效都靠它）
        $verLabel = ' · v' + (Get-PetVersion)
        # 进展显示在气泡里；底部只保留来源/版本/模型/时长等辅助信息（仅变化时写，减少布局）
        # 【v2.4.5 修闪】时长改分钟粒度：秒级变化让 SizeToContent 每秒重排一次，
        # 底部提示看起来在一闪一闪。分钟粒度下一分钟才变一次文字。
        $elapsedLabel = if ($elapsedSec -lt 60) { '刚刚' } else { '已 {0} 分' -f [int][math]::Floor($elapsedSec / 60) }
        $hintValue = '{0}{1}{2}{3} · {4}' -f $sourceLabel, $verLabel, $piLabel, $pauseLabel, $elapsedLabel
        if ($hintTextEl.Text -ne $hintValue) { $hintTextEl.Text = $hintValue }
    } catch { Note-TickError 'anim' $_ }
})
$animTimer.Start()

# ---------------- 交互：拖动 / 单击挥手 / 双击跳一下 ----------------
$script:dragStart = $null
$script:clickPending = $false
$script:clickTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:clickTimer.Interval = [TimeSpan]::FromMilliseconds(260)
$script:clickTimer.Add_Tick({
    $script:clickTimer.Stop()
    if ($script:clickPending) {
        $script:clickPending = $false
        # 暂停时小宠是冻结的：不再挥手/出声，只有气泡与提示在更新
        if (-not $state.paused) {
            Set-Action 'waving' 1600
            Play-Tones -freqs @(660, 880) -durMs 90 -gapMs 90
        }
    }
})

# 审批面板按钮：同意 = allowed-once，拒绝 = rejected（一次性决策）
$btnApproveEl.Add_Click({ Send-ApprovalDecision 'allowed-once' })
$btnRejectEl.Add_Click({ Send-ApprovalDecision 'rejected' })

$window.Add_MouseLeftButtonDown({
    param($sender, $eventArgs)
    try {
        # 【v2.4.4 可拖性】按下即接管：先做一次状态自检，把任何残留的交互状态
        # 当场清掉 —— 看门狗要等 1.5 秒才复位，用户这一下点击不该等它。
        # 覆盖三种残留：拖拽状态、菜单状态、鼠标捕获。清完再走正常拖拽链路，
        # 无论之前处于什么卡住形态，「这一下按住就能拖」。
        try {
            $lbNowPressed = ([System.Windows.Input.Mouse]::LeftButton -eq [System.Windows.Input.MouseButtonState]::Pressed)
            if ($lbNowPressed) {
                if ([bool]$state.dragging -or ($null -ne $script:dragStart -and -not [bool]$script:dragStart.moved)) {
                    # 上一次拖拽状态残留（MouseUp 被吞）：清掉重来
                    $script:dragStart = $null
                    $state.dragging = $false
                    Write-Log 'mousedown: cleared stale drag state'
                }
                $menuReallyOpen = $true
                try { $menuReallyOpen = [bool]$menu.Visible } catch { $menuReallyOpen = $true }
                if ([bool]$state.menuOpen -and -not $menuReallyOpen) {
                    $state.menuOpen = $false
                    Write-Log 'mousedown: cleared stale menuOpen'
                }
            }
        } catch { }
        # 不用 DragMove()：它是模态循环，拖动期间收不到 MouseMove，方向动画无法更新
        $relPoint = [System.Windows.Input.Mouse]::GetPosition($window)
        $screenPoint = $window.PointToScreen($relPoint)
        $hwnd = [IntPtr]::Zero
        $leftPx = 0; $topPx = 0; $winWpx = 0; $winHpx = 0
        $cursorX = [int]$screenPoint.X; $cursorY = [int]$screenPoint.Y
        $boundsPx = $null
        $useWin32 = $false
        if ($script:windowDragAvailable) {
            try {
                $hwnd = [System.Windows.Interop.WindowInteropHelper]::new($window).Handle
                if ($hwnd -ne [IntPtr]::Zero) {
                    $rc = New-Object KunPet.DragRect
                    if ([KunPet.WindowDrag]::GetWindowRect($hwnd, [ref]$rc)) {
                        $leftPx = [int]$rc.Left
                        $topPx = [int]$rc.Top
                        $winWpx = [int]($rc.Right - $rc.Left)
                        $winHpx = [int]($rc.Bottom - $rc.Top)
                    }
                    $pt = New-Object KunPet.DragPoint
                    if ([KunPet.WindowDrag]::GetCursorPos([ref]$pt)) {
                        $cursorX = [int]$pt.X
                        $cursorY = [int]$pt.Y
                    }
                    # 只认光标所在的这一块屏，并扣掉任务栏：拖拽时整窗必须留在工作区。
                    $scr = [System.Windows.Forms.Screen]::FromPoint([System.Drawing.Point]::new($cursorX, $cursorY))
                    $vs = $scr.WorkingArea
                    $boundsPx = @{
                        Left = [double]$vs.X; Top = [double]$vs.Y
                        Right = [double]$vs.Right; Bottom = [double]$vs.Bottom
                    }
                    $useWin32 = $true
                }
            } catch { $useWin32 = $false }
        }
        $script:dragStart = @{
            # PointToScreen / GetCursorPos 是物理像素；$window.Left/Top 是 DIP。
            screenX = $cursorX
            screenY = $cursorY
            left    = [double]$window.Left
            top     = [double]$window.Top
            leftPx  = $leftPx
            topPx   = $topPx
            winWpx  = $winWpx
            winHpx  = $winHpx
            hwnd    = $hwnd
            bounds  = $boundsPx
            win32   = $useWin32
            lastX   = $leftPx
            lastY   = $topPx
            moved   = $false
        }
        # 按下还不算拖：单击挥手不该把 dragging 拉起来，否则走动/气泡会被瞬间冻结，像卡停。
        $state.dragging = $false
        $state.dragDir = 'running-right'
        try { $window.CaptureMouse() | Out-Null } catch { }
    } catch {
        $state.dragging = $false
        Note-TickError 'drag-down' $_
    }
})
$window.Add_MouseMove({
    try {
        if ($null -ne $script:dragStart) {
            if ([bool]$script:dragStart.win32) {
                $pt = New-Object KunPet.DragPoint
                if (-not [KunPet.WindowDrag]::GetCursorPos([ref]$pt)) { return }
                $scrNow = [System.Windows.Forms.Screen]::FromPoint([System.Drawing.Point]::new($pt.X, $pt.Y))
                $waNow = $scrNow.WorkingArea
                $boundsNow = @{
                    Left = [double]$waNow.Left; Top = [double]$waNow.Top
                    Right = [double]$waNow.Right; Bottom = [double]$waNow.Bottom
                }
                $p = Get-DragWindowPos `
                    ([double]$script:dragStart.leftPx) ([double]$script:dragStart.topPx) `
                    ([double]($pt.X - $script:dragStart.screenX)) `
                    ([double]($pt.Y - $script:dragStart.screenY)) `
                    1.0 $boundsNow `
                    ([double]$script:dragStart.winWpx) ([double]$script:dragStart.winHpx) 0.0
                if ($p.moved) {
                    $script:dragStart.moved = $true
                    $state.dragging = $true
                    # 用户抓起小宠：立刻停掉入场动画，别跟鼠标抢内容层
                    Stop-VdEnterWindowAnim
                }
                if (-not $state.dragging) { return }
                if ([string]$state.dragDir -ne [string]$p.dir) { $state.dragDir = [string]$p.dir }
                $nx = [int][math]::Round($p.left)
                $ny = [int][math]::Round($p.top)
                if ($nx -ne [int]$script:dragStart.lastX -or $ny -ne [int]$script:dragStart.lastY) {
                    $script:dragStart.lastX = $nx
                    $script:dragStart.lastY = $ny
                    [void][KunPet.WindowDrag]::MoveTo($script:dragStart.hwnd, $nx, $ny)
                }
            } else {
                # 回退：WPF Left/Top。PointToScreen 是像素，必须先换成 DIP。
                $relPoint = [System.Windows.Input.Mouse]::GetPosition($window)
                $screenPoint = $window.PointToScreen($relPoint)
                $dpi = Get-WindowDpiScale $window
                $areasAt = @(Get-PetWorkAreasDipAtPx $screenPoint.X $screenPoint.Y $dpi)
                $vs = if ($areasAt.Count -gt 0) { $areasAt[0] } else { Get-VirtualScreenBounds }
                $p = Get-DragWindowPos `
                    ([double]$script:dragStart.left) ([double]$script:dragStart.top) `
                    ($screenPoint.X - $script:dragStart.screenX) `
                    ($screenPoint.Y - $script:dragStart.screenY) `
                    $dpi $vs ([double]$window.ActualWidth) ([double]$window.ActualHeight) 0.0
                if ($p.moved) {
                    $script:dragStart.moved = $true
                    $state.dragging = $true
                    # 用户抓起小宠：立刻停掉入场动画，别跟鼠标抢内容层
                    Stop-VdEnterWindowAnim
                }
                if (-not $state.dragging) { return }
                $state.dragDir = [string]$p.dir
                if ([double]$window.Left -ne [double]$p.left) { $window.Left = [double]$p.left }
                if ([double]$window.Top -ne [double]$p.top) { $window.Top = [double]$p.top }
            }
        }
    } catch { Note-TickError 'drag-move' $_ }
})
$window.Add_MouseLeftButtonUp({
    try {
        if ($null -ne $script:dragStart) {
            $moved = [bool]$script:dragStart.moved
            $hwnd = $script:dragStart.hwnd
            $useWin32 = [bool]$script:dragStart.win32
            $script:dragStart = $null
            $state.dragging = $false
            try { $window.ReleaseMouseCapture() } catch { }
            if ($useWin32 -and $hwnd -ne [IntPtr]::Zero) {
                try {
                    $rc = New-Object KunPet.DragRect
                    if ([KunPet.WindowDrag]::GetWindowRect($hwnd, [ref]$rc)) {
                        $dpi = Get-WindowDpiScale $window
                        $nl = Convert-PxToDip ([double]$rc.Left) $dpi
                        $nt = Convert-PxToDip ([double]$rc.Top) $dpi
                        if ([double]$window.Left -ne $nl) { $window.Left = $nl }
                        if ([double]$window.Top -ne $nt) { $window.Top = $nt }
                    }
                } catch { }
            }
            if ($moved) { [void](Protect-PetWindowPosition); Save-Settings }
            if (-not $moved) {
                if ($script:clickPending) {
                    # 双击 = 跳一下
                    $script:clickPending = $false
                    $script:clickTimer.Stop()
                    Set-Action 'jumping' 1800
                    Play-Tones -freqs @(784, 1046) -durMs 110 -gapMs 100
                } else {
                    $script:clickPending = $true
                    $script:clickTimer.Start()
                }
            }
        }
    } catch { Note-TickError 'click' $_ }
})

# 拖拽状态的事件兜底：鼠标捕获被弹窗/菜单/系统键抢走时，MouseUp 永远不会再来。
# 不清掉的话 dragging 残留 = 轮询停更、气泡冻结；dragStart 残留还会让窗口在
# 鼠标悬停时「粘」着光标跑（表现就是点不动、抓不住）。看门狗之外再加两道即时清理。
$window.Add_LostMouseCapture({
    try {
        if ($null -ne $script:dragStart -or [bool]$state.dragging) {
            $script:dragStart = $null
            $state.dragging = $false
        }
    } catch { }
})
$window.Add_Deactivated({
    try {
        if ($null -ne $script:dragStart -or [bool]$state.dragging) {
            $script:dragStart = $null
            $state.dragging = $false
        }
    } catch { }
})

# 滚轮缩放：悬停在小宠上滚动即可改大小（与图片查看器一致的手感）
$window.Add_MouseWheel({
    param($sender, $eventArgs)
    try {
        $step = 0.1
        $delta = [double]$eventArgs.Delta
        if ($delta -gt 0) { Set-Scale ([double]$state.scale + $step) $true }
        elseif ($delta -lt 0) { Set-Scale ([double]$state.scale - $step) $true }
        $eventArgs.Handled = $true
    } catch {
        Note-TickError 'wheel-scale' $_
    }
})

# Ctrl+, 打开菜单（与 Codex 桌宠一致）
$window.Add_KeyDown({
    param($sender, $eventArgs)
    try {
        if ($eventArgs.Key -eq [System.Windows.Input.Key]::OemComma -and
            ([System.Windows.Input.Keyboard]::Modifiers -band [System.Windows.Input.ModifierKeys]::Control)) {
            Show-PetMenu
            $eventArgs.Handled = $true
        }
    } catch { }
})
# 右键 = 菜单
$window.Add_MouseRightButtonUp({
    param($sender, $eventArgs)
    try {
        Show-PetMenu
        if ($eventArgs) { $eventArgs.Handled = $true }
    } catch {
        Note-TickError 'menu-right' $_
    }
})

$window.Add_Closed({
    $pollTimer.Stop(); $animTimer.Stop(); $script:clickTimer.Stop()
    try { $script:vdTimer.Stop() } catch { }
    try { $script:boundsGuardTimer.Stop() } catch { }
    Save-Settings
    try { $notify.Visible = $false } catch { }
    try { if ($mutex) { $mutex.ReleaseMutex() } } catch { }
    Write-Log 'kun-pet-desktop stopped'
})

# ---------------- 虚拟桌面跟随（多桌面）----------------
$script:vdTimer = New-Object System.Windows.Threading.DispatcherTimer
# 180ms 一轮：切桌面是人的动作，这个间隔足够快（配合 220ms 的入场淡入，
# 观感上是「切过去 → 小宠淡入探头」，而不是先空一下再「啪」出现）。
# 间隔再大（比如 1s）会明显「切过去先空一下，宠物才冒出来」。
# 检查本身很轻（GetForegroundWindow + 一次 COM 调用，微秒级），不需要更保守。
$script:vdTimer.Interval = [TimeSpan]::FromMilliseconds(180)
$script:vdTimer.Add_Tick({ try { Update-VirtualDesktopMode } catch { } })

# 桌面边界护栏：独立于拖拽/走路/气泡刷新，150ms 巡检一次真实窗口矩形。
# 正常在界内时只做 GetWindowRect + 整数比较，不写窗口属性；只有真正越界才挪回来。
# 改分辨率、拔副屏、任务栏移动、外部程序挪窗，以及任何遗漏的尺寸副作用都由它兜底。
$script:boundsGuardTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:boundsGuardTimer.Interval = [TimeSpan]::FromMilliseconds(150)
$script:boundsGuardTimer.Add_Tick({ try { [void](Protect-PetWindowPosition) } catch { } })

# 启动后首次渲染完成：装载期的临时分配此时都可以交还了（见 Invoke-MemoryTrim）。
# 加一次性标记兜底 —— 即使 ContentRendered 因某种原因再次触发也不会反复 GC。
$script:trimOnBootDone = $false
$window.Add_ContentRendered({
    try { [void](Protect-PetWindowPosition) } catch { }
    if ($script:trimOnBootDone) { return }
    $script:trimOnBootDone = $true
    try { Invoke-MemoryTrim } catch { }
})

# 窗口句柄要等窗口真正创建（ShowDialog 内部）才有，所以放在 Loaded 里拿。
$window.Add_Loaded({
    try {
        $script:vdHwnd = ([System.Windows.Interop.WindowInteropHelper]::new($window)).Handle
        # 首次真正有 HWND 就立刻校正一次；随后由 150ms 护栏持续守着。
        [void](Protect-PetWindowPosition)
        $script:boundsGuardTimer.Start()
        if ($script:vdeskInteropAvailable -and $script:vdHwnd -ne [IntPtr]::Zero) {
            # 先跑一次：记下「初始桌面」，fixed 模式立刻就有锚点
            Update-VirtualDesktopMode
            $script:vdTimer.Start()
            Write-Log ('virtual desktop follower started (mode=' + [string]$state.vdMode + ')')
        } else {
            Write-Log 'virtual desktop follower unavailable; multi-desktop features off'
        }
    } catch {
        Write-Log ('virtual desktop init failed: ' + $_.Exception.Message)
    }
})

# 不做「鼠标停在小宠身上就刹停走动」：那是割裂感的来源 —— 想点/拖它时
# 得先等它自己恢复。走动只受 拖拽 / 暂停 / 菜单 / 等待介入 这几条约束。

# 气泡文字长短会让窗口尺寸变化（SizeToContent 从左上角扩展），
# 小宠会跟着上下跳、左右移。这里把「底边 + 水平中心」钉住：
# 气泡向上/向外生长，小宠待在原地不动。
$script:winW = 0.0
$script:winH = 0.0
$script:syncingSize = $false
$script:pendingPosW = 0.0
$script:pendingPosH = 0.0
$window.Add_SizeChanged({
    try {
        if ($script:syncingSize) { return }
        $w = [double]$window.ActualWidth
        $h = [double]$window.ActualHeight
        if ($w -le 0 -or $h -le 0) { return }
        # 拖着或自己走路时别重锚改 Left/Top（会像卡停），但尺寸基准仍要跟上当前布局；
        # 护栏会紧接着把窗口挪回界内。入场动画现在只动内容层，不阻止尺寸重排。
        if ($state.dragging -or (Test-PetIsWalking)) {
            $script:winW = $w
            $script:winH = $h
            return
        }
        $areas = @(Get-PetWorkAreasDip (Get-WindowDpiScale $window))

        # 统一把候选左上角夹进候选所在屏的工作区，保证新尺寸下整窗仍在桌面内。
        # WPF 的 SystemParameters.WorkArea 只代表主屏，这里必须用每块屏各自的工作区。
        $keepContained = {
            param([double]$candLeft, [double]$candTop)
            if ($areas.Count -eq 0) { return @{ x = $candLeft; y = $candTop } }
            $g = Get-PetContainedPos $areas $w $h $candLeft $candTop
            if ($null -eq $g -or $null -eq $g.area) { return @{ x = $candLeft; y = $candTop } }
            # 先取整保持像素贴图稳定；取整若越过边界，再夹一次（可能带小数，但绝不越界）。
            $rx = [math]::Round([double]$g.x)
            $ry = [math]::Round([double]$g.y)
            $g2 = Get-PetContainedPos $areas $w $h $rx $ry
            if ($null -ne $g2 -and $null -ne $g2.area) { return @{ x = [double]$g2.x; y = [double]$g2.y } }
            return @{ x = [double]$g.x; y = [double]$g.y }
        }
        # 首次布局：按上次保存的尺寸还原「底边 + 水平中心」，
        # 这样重启后小宠还停在你放的位置，不会因为气泡行数不同而挪窝
        if ($script:pendingPosH -gt 0) {
            $adjW = ($script:pendingPosW - $w) / 2.0
            $adjH = $script:pendingPosH - $h
            $script:pendingPosW = 0.0
            $script:pendingPosH = 0.0
            $nl = [double]$window.Left + $adjW
            $nt = [double]$window.Top + $adjH
            $c = & $keepContained $nl $nt
            $script:syncingSize = $true
            try { $window.Left = [double]$c.x; $window.Top = [double]$c.y }
            finally { $script:syncingSize = $false }
            $script:winW = $w
            $script:winH = $h
            return
        }
        if ($script:winW -gt 0 -and $script:winH -gt 0) {
            $dw = $w - $script:winW
            $dh = $h - $script:winH
            if ([math]::Abs($dw) -gt 0.4 -or [math]::Abs($dh) -gt 0.4) {
                $nl = [math]::Round([double]$window.Left - $dw / 2.0)
                $nt = [math]::Round([double]$window.Top - $dh)
                $c = & $keepContained $nl $nt
                $script:syncingSize = $true
                try { $window.Left = [double]$c.x; $window.Top = [double]$c.y }
                finally { $script:syncingSize = $false }
            }
        }
        $script:winW = $w
        $script:winH = $h
    } catch { Note-TickError 'win-size' $_ }
})

Write-Log 'UI ready, entering message loop'

# 安装、升级、以及之后每次启动：桌面上要有「启动桌宠」。
# 没有快捷方式，或还是旧的空白图标时，后台补一张宠物图标。
# 已经是 KunPet 图标的不动，避免每次启动都换一只。
#
# 顺手自愈启动器的行尾（.vbs/.bat/.cmd 必须是 CRLF）。
# 为什么要自愈：更新是从 GitHub raw 逐文件取原始字节，raw 不做行尾转换
# （.gitattributes 的 eol=crlf 只在 git checkout 时生效），所以**老版本的更新器**
# 会把启动器写成 LF。修复只对「用新版更新器」的场景有效，而用户从旧版升上来的
# 那一次一定是旧更新器执行的 —— 不在这里补一次，那个用户就永远停在 LF 上。
# 幂等：已经是 CRLF 的文件一个字节都不写。
# 注意 .bat/.vbs 是 cmd/wscript 直接执行的，脚本本身不会崩，但 LF 的 .bat 在
# goto/label 等结构上会出错，且会让仓库的 CI 检查（启动器必须 CRLF）失真。
try {
    foreach ($ln in @('启动桌宠.vbs', '启动桌宠.bat', 'start-pet.vbs')) {
        $lp = Join-Path $script:logDir $ln
        if (-not (Test-Path -LiteralPath $lp)) { continue }
        $lb = [IO.File]::ReadAllBytes($lp)
        $loneLf = $false
        for ($li = 0; $li -lt $lb.Length; $li++) {
            if ($lb[$li] -eq 10 -and ($li -eq 0 -or $lb[$li - 1] -ne 13)) { $loneLf = $true; break }
        }
        if ($loneLf) {
            $fixed = New-Object System.Collections.Generic.List[byte]
            for ($li = 0; $li -lt $lb.Length; $li++) {
                $by = $lb[$li]
                if ($by -eq 10 -and ($li -eq 0 -or $lb[$li - 1] -ne 13)) { $fixed.Add([byte]13) }
                $fixed.Add($by)
            }
            [IO.File]::WriteAllBytes($lp, $fixed.ToArray())
            Write-Log ('launcher line endings repaired: ' + $ln)
        }
    }
} catch {
    Write-Log ('launcher line ending repair failed: ' + $_.Exception.Message)
}

try {
    if (Get-Command -Name 'Ensure-PetDesktopShortcut' -ErrorAction SilentlyContinue) {
        Ensure-PetDesktopShortcut -PetDir $script:logDir
        Write-Log 'desktop shortcut ensure scheduled'
    } else {
        $maker = Join-Path $script:logDir 'make-shortcut.ps1'
        if (Test-Path -LiteralPath $maker) {
            $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
            Start-Process -FilePath $psExe -ArgumentList @(
                '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $maker,
                '-PetDir', $script:logDir, '-Ensure'
            ) -WindowStyle Hidden | Out-Null
            Write-Log 'desktop shortcut ensure scheduled'
        }
    }
} catch {
    Write-Log ('desktop shortcut check failed: ' + $_.Exception.Message)
}

# 启动自检：DSH 插件通道若不可用，后台尝试自动补齐（不阻塞 UI、限频一次/6 小时）。
# 为什么放在启动而不是只在「检查更新」里：老版本更新到 2.4.9 时，跑更新流程的是
# 磁盘上的旧代码（不含自愈逻辑），新代码要等重启后才执行 —— 所以真正能把已损坏
# 用户救回来的钩子在「新版本的启动」这一步。这里 spawn 一个独立进程跑，
# 失败了最多是「这次没修成」，桌宠主通道（读会话缓存）照常工作，绝不影响使用。
try {
    # 零插件模式默认跳过：用户明确不装 DSH 插件，桌宠靠会话投影缓存已经能读
    # 进展与提问提示；自动补装只会把刚卸掉的插件又装回去。想用插件通道的人
    # 在右键菜单里打开「DSH 插件自愈」即可。
    $healAllowed = [bool]$state.pluginAutoHeal
    if (-not $healAllowed) {
        # 同步给更新模块（含它派出的后台 runspace）：检查更新时也别装插件
        try { $env:KUNPET_NO_PLUGIN = '1' } catch { }
        Write-Log 'plugin self-heal: skipped (zero-plugin mode; enable via tray menu)'
    } else {
        try { Remove-Item Env:\KUNPET_NO_PLUGIN -ErrorAction SilentlyContinue } catch { }
    }
    if ($healAllowed -and $script:updateModuleLoaded -and (Get-Command -Name 'Ensure-PetDshPlugin' -ErrorAction SilentlyContinue)) {
        $healMarker = Join-Path $env:USERPROFILE '.dsh\.kun-pet-plugin-heal'
        $healDue = $true
        if (Test-Path -LiteralPath $healMarker) {
            try {
                $ageH = ((Get-Date) - (Get-Item -LiteralPath $healMarker).LastWriteTime).TotalHours
                if ($ageH -lt 6) { $healDue = $false }
            } catch { }
        }
        if ($healDue -and -not (Test-PetPluginLive)) {
            try { [IO.File]::WriteAllText($healMarker, (Get-Date).ToString('o')) } catch { }
            $healMod = [string]$script:updateModulePath
            $healLog = [string]$script:logDir
            $healDir = Join-Path $env:LOCALAPPDATA 'KunPet'
            if (-not (Test-Path -LiteralPath $healDir)) { New-Item -ItemType Directory -Force -Path $healDir | Out-Null }
            $healScriptPath = Join-Path $healDir 'heal-plugin.ps1'
            $healBody = @(
                "`$ErrorActionPreference = 'SilentlyContinue'",
                "`$mod = '" + $healMod + "'",
                "`$c = [IO.File]::ReadAllText(`$mod, [Text.Encoding]::UTF8)",
                ". ([ScriptBlock]::Create(`$c))",
                "`$r = Ensure-PetDshPlugin",
                "if (`$r -and `$r.changed) {",
                "  `$log = Join-Path '" + $healLog + "' 'kun-pet-desktop.log'",
                "  Add-Content -LiteralPath `$log -Value ('[' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + '] plugin self-heal: installed -> restart DSH to apply (' + `$r.profileDir + ')')",
                "}"
            ) -join "`n"
            [IO.File]::WriteAllText($healScriptPath, $healBody, (New-Object Text.UTF8Encoding($true)))
            $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
            Start-Process -FilePath $psExe -ArgumentList @(
                '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $healScriptPath
            ) -WindowStyle Hidden | Out-Null
            Write-Log 'plugin self-heal scheduled'
        }
    }
} catch {
    Write-Log ('plugin self-heal schedule failed: ' + $_.Exception.Message)
}

$null = $window.ShowDialog()
