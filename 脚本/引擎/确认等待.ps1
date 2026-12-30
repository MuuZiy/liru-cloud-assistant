# 8. 「考勤确认」弹窗：自动长按校验；自动未通过时退回人工提醒
# =====================================================================
function Read-ConfirmState {
    # 错误和空响应都不是弹窗证据。只允许短暂的只读复核，断开的连接不可再用。
    param($Ws, $Original)
    for ($read = 0; $read -lt 2; $read++) {
        if (Test-StopRequested) { return $null }
        if ($Ws.State -ne 'Open') { throw '本机调试连接已断开' }
        $st = $null
        try { $st = Get-PlayerState -Ws $Ws -TimeoutMs 3500 } catch {
            if ($read) { throw '页面状态读取超时或出错' }
        }
        if ($st -and $st.dialog -is [bool] -and $st.paused -is [bool]) {
            if ($st.otherPlaying -or -not $st.hasVideo -or -not $st.documentTime -or $st.documentTime -ne $Original.documentTime -or
                $st.href -cne $Original.href -or $st.activityId -ne $Original.activityId) {
                throw '视频页面已切换或播放器消失'
            }
            return $st
        }
        if (-not $read) {
            Start-Sleep -Milliseconds 500
            if (Test-StopRequested) { return $null }
        }
    }
    throw '连续两次没有读到页面状态'
}

function Select-VideoWindowHandle {
    # 只接受 Edge 的完整标题或 Edge 添加的标签计数/应用后缀。拒绝“第1讲”和“第10讲”之类的前缀碰撞。
    param($Page, $Candidates)
    if ([string]::IsNullOrWhiteSpace([string]$Page.title)) { return $null }
    $title = [string]$Page.title -replace '[\u200b\u200e\u200f]',''
    if ([string]::IsNullOrWhiteSpace($title)) { return $null }
    $pattern = '^' + [regex]::Escape($title) + '(?: (?:和另外 \d+ 个页面|and \d+ more pages?))?(?: (?:-|—) .*Microsoft Edge.*)?$'
    $hits = @($Candidates | Where-Object {
        $_.ProcessName -eq 'msedge' -and $_.ClassName -eq 'Chrome_WidgetWin_1' -and
        $_.Visible -eq $true -and $_.ToolWindow -eq $false -and $_.Cloaked -eq $false -and
        ($_.Title -replace '[\u200b\u200e\u200f]','') -cmatch $pattern
    })
    if ($hits.Count -eq 1) { return [IntPtr]$hits[0].Hwnd }
    return $null
}

function Get-RestorableWindowOwner {
    # 不记录其他应用的标题。层次只相对普通窗口恢复，不能把课堂插进置顶窗口组。
    param([IntPtr]$Hwnd, [switch]$ForOrder)
    if ($Hwnd -eq [IntPtr]::Zero -or -not [LiruWin32Raise]::IsWindow($Hwnd) -or
        -not [LiruWin32Raise]::IsWindowVisible($Hwnd) -or [LiruWin32Raise]::IsIconic($Hwnd)) { return 0 }
    # WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE
    if ($ForOrder -and ([LiruWin32Raise]::GetWindowLong($Hwnd, -20) -band 0x08000088)) { return 0 }
    $cloaked = 0
    if ([LiruWin32Raise]::DwmGetWindowAttribute($Hwnd, 14, [ref]$cloaked, 4) -ne 0 -or $cloaked) { return 0 }
    $owner = [uint32]0
    [void][LiruWin32Raise]::GetWindowThreadProcessId($Hwnd, [ref]$owner)
    return $owner
}

function Get-WindowAbove {
    # GW_HWNDPREV 从课堂向上找最近的普通窗口，跳过隐藏窗口。窗口销毁或顺序变化时有硬上限。
    param([IntPtr]$Hwnd)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $cursor = $Hwnd
    for ($i = 0; $i -lt 64 -and $clock.ElapsedMilliseconds -lt 100; $i++) {
        $cursor = [LiruWin32Raise]::GetWindow($cursor, 3)
        if ($cursor -eq [IntPtr]::Zero -or $cursor -eq $Hwnd) { break }
        $owner = Get-RestorableWindowOwner -Hwnd $cursor -ForOrder
        if ($owner) { return @{ Hwnd=$cursor; OwnerId=$owner } }
    }
    return $null
}

function Invoke-NativeWindowRaise {
    # 不挂接其他程序的输入线程，不永久置顶。请求失败时仍以网页可见性为准。
    param([IntPtr]$Hwnd, [int]$OwnerId, [IntPtr]$Foreground, [switch]$NoActivate)
    if ($Hwnd -eq [IntPtr]::Zero -or -not $OwnerId -or (Test-StopRequested)) { return $false }
    try {
        $owner = [uint32]0
        [void][LiruWin32Raise]::GetWindowThreadProcessId($Hwnd, [ref]$owner)
        if ($owner -ne $OwnerId -or [LiruWin32Raise]::IsIconic($Hwnd) -or
            [LiruWin32Raise]::GetForegroundWindow() -ne $Foreground) { return $false }
        # ASYNCWINDOWPOS | NOOWNERZORDER | NOACTIVATE | NOMOVE | NOSIZE
        $raised = [LiruWin32Raise]::SetWindowPos($Hwnd, [IntPtr]::Zero, 0, 0, 0, 0, 0x4213)
        if ($NoActivate) { return $raised }
        if ((Test-StopRequested) -or [LiruWin32Raise]::GetForegroundWindow() -ne $Foreground) { return $false }
        return [LiruWin32Raise]::SetForegroundWindow($Hwnd)
    } catch { return $false }
}

function Initialize-LiruWin32Raise {
    if ('LiruWin32Raise' -as [type]) { return }
    Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes,WindowsBase -ErrorAction Stop
    $refs = @([System.Windows.Automation.AutomationElement].Assembly.Location,
        [System.Windows.Automation.ControlType].Assembly.Location, [System.Windows.Point].Assembly.Location)
    Add-Type -ReferencedAssemblies $refs -TypeDefinition @"
using System;
using System.Text;
using System.Threading;
using System.Windows.Automation;
using System.Collections.Generic;
using System.Runtime.InteropServices;
public static class LiruWin32Raise {
    public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);
    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumWindowsProc cb, IntPtr lp);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowText(IntPtr hWnd, StringBuilder sb, int max);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassName(IntPtr hWnd, StringBuilder sb, int max);
    [DllImport("user32.dll")] public static extern bool IsWindow(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern IntPtr GetWindow(IntPtr hWnd, uint cmd);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowLong(IntPtr hWnd, int idx);
    [DllImport("dwmapi.dll")] public static extern int DwmGetWindowAttribute(IntPtr hWnd, int attr, out int value, int size);
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr hWnd, IntPtr after, int x, int y, int cx, int cy, uint flags);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);

    public sealed class Tab {
        public int Index;
        public string Name, Id;
        public bool Selected;
        public SelectionItemPattern Pattern;
    }
    // UIA 跨进程读取可能卡住。只在后台线程读，超时放弃，不在超时后补做选择。
    static int busy;
    // 切回标签前在同一线程重新读当前选择，绝不在超时后才发起切换。
    static int selecting;
    public static bool SelectTab(IntPtr hwnd, Tab previous, Tab video, IntPtr foreground, string stopFile) {
        if (Interlocked.CompareExchange(ref selecting,1,0)!=0) return false;
        var clock = System.Diagnostics.Stopwatch.StartNew();
        bool ok = false;
        Thread select = new Thread(delegate() {
            try {
                if (!video.Pattern.Current.IsSelected || previous.Pattern.Current.IsSelected ||
                    System.IO.File.Exists(stopFile) || GetForegroundWindow()!=foreground || clock.ElapsedMilliseconds>=700) return;
                previous.Pattern.Select();
                // Edge 可能先确认命令，稍后才更新选中状态。只读复查，不重复选择。
                for (int i=0; i<15 && clock.ElapsedMilliseconds<820; i++) {
                    var fg = GetForegroundWindow();
                    if (fg!=hwnd && fg!=foreground) return;
                    if (previous.Pattern.Current.IsSelected && !video.Pattern.Current.IsSelected) {
                        fg = GetForegroundWindow();
                        ok = fg==hwnd || fg==foreground;
                        return;
                    }
                    if (i<14) Thread.Sleep(30);
                }
            } catch { } finally { Interlocked.Exchange(ref selecting,0); }
        });
        select.IsBackground = true;
        select.Start();
        return select.Join(850) && ok;
    }

    static bool IsWindowControl(AutomationElement root, AutomationElement element) {
        var p = TreeWalker.RawViewWalker.GetParent(element);
        for (int depth=0; p!=null && depth<32; depth++) {
            if (p.Equals(root)) return true;
            if (p.Current.ControlType == ControlType.Document) return false;
            p = TreeWalker.RawViewWalker.GetParent(p);
        }
        return false;
    }

    // 部分 Edge 版本的 FindAll(TabItem) 返回空，原始视图中的原生标签栏仍有完整子项。
    // 只走已核实的标签栏。超出界限就放弃整个快照，不能拿不完整列表判断唯一性。
    static void ReadStrip(AutomationElement parent, List<AutomationElement> items, int depth, ref int budget) {
        var walker = TreeWalker.RawViewWalker;
        for (var child=walker.GetFirstChild(parent); child!=null; child=walker.GetNextSibling(child)) {
            if (--budget<0 || depth>16) throw new InvalidOperationException();
            var type = child.Current.ControlType;
            if (type == ControlType.TabItem) items.Add(child);
            else if (type != ControlType.Document) ReadStrip(child, items, depth+1, ref budget);
        }
    }

    static List<AutomationElement> BrowserTabs(AutomationElement root) {
        var items = new List<AutomationElement>();
        var strip = root.FindFirst(TreeScope.Descendants,
            new PropertyCondition(AutomationElement.ClassNameProperty,"EdgeTabStripRegionView"));
        if (strip != null && strip.Current.ControlType == ControlType.Tab && IsWindowControl(root,strip)) {
            int budget=512;
            ReadStrip(strip,items,0,ref budget);
            if (items.Count!=0) return items;
        }
        // 类名变化时，通过原生 Tab 的唯一选区核实标签栏，排除网页里的 ARIA 选项卡。
        var containers = root.FindAll(TreeScope.Descendants,
            new PropertyCondition(AutomationElement.ControlTypeProperty, ControlType.Tab));
        int remaining=512;
        foreach (AutomationElement container in containers) {
            object pattern;
            if (!IsWindowControl(root,container) ||
                !container.TryGetCurrentPattern(SelectionPattern.Pattern,out pattern)) continue;
            var selected = ((SelectionPattern)pattern).Current.GetSelection();
            if (selected.Length!=1 || selected[0].Current.ControlType!=ControlType.TabItem) continue;
            var group = new List<AutomationElement>();
            ReadStrip(container,group,0,ref remaining);
            if (!group.Contains(selected[0])) continue;
            if (items.Count!=0) throw new InvalidOperationException();
            items=group;
        }
        if (items.Count!=0) return items;
        var tabs = root.FindAll(TreeScope.Descendants,
            new PropertyCondition(AutomationElement.ControlTypeProperty, ControlType.TabItem));
        foreach (AutomationElement t in tabs) {
            if (IsWindowControl(root,t)) items.Add(t);
        }
        return items;
    }

    public static Tab[] ReadTabs(IntPtr hwnd) {
        if (Interlocked.CompareExchange(ref busy, 1, 0) != 0) return null;
        Tab[] result = null;
        Thread reader = new Thread(delegate() {
            try {
                var root = AutomationElement.FromHandle(hwnd);
                var list = new List<Tab>();
                foreach (var t in BrowserTabs(root)) {
                    object obj;
                    if (!t.TryGetCurrentPattern(SelectionItemPattern.Pattern, out obj)) return;
                    var pattern = (SelectionItemPattern)obj;
                    list.Add(new Tab {Index=list.Count, Id=String.Join(".",t.GetRuntimeId()),
                        Name=t.Current.Name, Selected=pattern.Current.IsSelected, Pattern=pattern});
                }
                result = list.ToArray();
            } catch { } finally { Interlocked.Exchange(ref busy,0); }
        });
        reader.IsBackground = true;
        reader.Start();
        return reader.Join(850) ? result : null;
    }
}
"@ -ErrorAction Stop
}

function Get-VideoWindowCandidates {
    # 只读枚举顶层 Chrome 窗口。Cloaked（其他虚拟桌面/系统隐藏）窗口 IsWindowVisible 也可能为 true，必须排除。
    param()
    Initialize-LiruWin32Raise
    $list = New-Object 'System.Collections.Generic.List[object]'
    $cb = [LiruWin32Raise+EnumWindowsProc]{
        param($hWnd, $lp)
        try {
            $sbC = New-Object System.Text.StringBuilder 128
            [void][LiruWin32Raise]::GetClassName($hWnd, $sbC, 128)
            if ($sbC.ToString() -ne 'Chrome_WidgetWin_1') { return $true }
            $owner = [uint32]0
            [void][LiruWin32Raise]::GetWindowThreadProcessId($hWnd, [ref]$owner)
            $proc = [Diagnostics.Process]::GetProcessById($owner)
            try { if ($proc.ProcessName -ne 'msedge') { return $true } } finally { $proc.Dispose() }
            if (-not [LiruWin32Raise]::IsWindowVisible($hWnd)) { return $true }
            $sbT = New-Object System.Text.StringBuilder 512
            [void][LiruWin32Raise]::GetWindowText($hWnd, $sbT, 512)
            $t = $sbT.ToString()
            if ([string]::IsNullOrWhiteSpace($t)) { return $true }
            $ex = [LiruWin32Raise]::GetWindowLong($hWnd, -20)
            $cloaked = 0
            if (($ex -band 0x80) -or [LiruWin32Raise]::DwmGetWindowAttribute($hWnd, 14, [ref]$cloaked, 4) -ne 0 -or $cloaked) { return $true }
            $list.Add([pscustomobject]@{
                Hwnd = $hWnd
                ProcessName = 'msedge'
                OwnerId = $owner
                ClassName = 'Chrome_WidgetWin_1'
                Title = $t
                Visible = [LiruWin32Raise]::IsWindowVisible($hWnd)
                ToolWindow = [bool]($ex -band 0x80)
                Cloaked = ($cloaked -ne 0)
            })
        } catch { }
        return $true
    }
    [void][LiruWin32Raise]::EnumWindows($cb, [IntPtr]::Zero)
    return @($list.ToArray())
}

function Get-WindowTabItems {
    param([IntPtr]$Hwnd)
    if ($Hwnd -eq [IntPtr]::Zero) { return $null }
    try {
        $tabs = [LiruWin32Raise]::ReadTabs($Hwnd)
        # 只剥离 Edge 在标签末尾追加的完整状态字段。标题仍精确匹配，且另核对运行时 ID。
        $memory = '(?:内存使用量|Memory usage)\s*[-–—:：]\s*\d+(?:[.,]\d+)*\s*(?:KB|MB|GB)'
        $audio = '(?:此标签页|此选项卡|该标签页|该选项卡)?(?:正在播放音频|正在播放声音|已静音)|This tab is (?:playing audio|muted)'
        foreach ($tab in $tabs) {
            $tab.Name = $tab.Name -replace "(?:\s+[-–—]\s+(?:$memory|$audio))+$",''
        }
        return $tabs
    } catch { return $null }
}

function Read-WindowTabs {
    # Edge 切换标签时，标签栏可能短暂为空、没有选中项或同时报告两个选中项。只读复查一次。
    param([IntPtr]$Hwnd, $Previous = $null, [switch]$Binding)
    if (Test-StopRequested) { return $null }
    $tabs = @(Get-WindowTabItems -Hwnd $Hwnd)
    $selected = @($tabs | Where-Object { $_.Selected })
    if ($selected.Count -eq 1) {
        # 刚调起时原页可能还显示选中。还原前若只读到课堂、漏了原页，也可短暂复查。
        # 已明确选到别处，立即交给调用方拒绝，不等用户再切回来。
        $stale = $Binding -and $selected[0].Id -ceq $Previous.Id
        $partial = $Previous -and $selected[0].Id -ceq $Previous.VideoId -and
            $tabs.Count -lt $Previous.Order.Count -and $Previous.Id -cnotin $tabs.Id
        if (-not $stale -and -not $partial) { return $tabs }
    }
    if (Test-StopRequested) { return $null }
    Start-Sleep -Milliseconds 60
    if (Test-StopRequested) { return $null }
    return (Get-WindowTabItems -Hwnd $Hwnd)
}

function Get-VerifiedTabSet {
    # 仅保存 UIA 运行时 ID 和次序。无关标签可以增删，仍在的旧标签不能互换顺序。
    param($Tabs, $PrevTab = $null)
    if (-not $Tabs -or ($PrevTab -and -not $PrevTab.Order)) { return $null }
    $order = [Collections.Generic.Dictionary[string,int]]::new([StringComparer]::Ordinal)
    $active = $null
    $last = -1
    foreach ($tab in $Tabs) {
        $id = [string]$tab.Id
        if ([string]::IsNullOrWhiteSpace($id) -or $order.ContainsKey($id) -or
            $tab.Index -ne $order.Count -or $tab.Selected -isnot [bool]) { return $null }
        $order.Add($id, $order.Count)
        if ($tab.Selected) {
            if ($active) { return $null }
            $active = $tab
        }
        if ($PrevTab -and $PrevTab.Order.ContainsKey($id)) {
            $pos = $PrevTab.Order[$id]
            if ($pos -le $last) { return $null }
            $last = $pos
        }
    }
    if (-not $active -or [string]::IsNullOrWhiteSpace($active.Name)) { return $null }
    if ($PrevTab) {
        if (-not $order.ContainsKey($PrevTab.Id) -or $Tabs[$order[$PrevTab.Id]].Name -cne $PrevTab.Name) { return $null }
        if ($PrevTab.VideoId -and (-not $order.ContainsKey($PrevTab.VideoId) -or
            $Tabs[$order[$PrevTab.VideoId]].Name -cne $PrevTab.VideoName)) { return $null }
    }
    return @{Active=$active; Order=$order}
}

function Find-ClassroomTabWindow {
    # 在窗口激活前保存标签身份。任何同名歧义都放弃原生操作。
    param([string]$Title, $WindowTabs)
    if ([string]::IsNullOrWhiteSpace($Title)) { return $null }
    $found = $null
    foreach ($w in $WindowTabs) {
        $set = Get-VerifiedTabSet -Tabs $w.Tabs
        if (-not $set) { return $null }
        $matched = @($w.Tabs | Where-Object { $_.Name -ceq $Title })
        if (-not $matched.Count) {
            # 后台标签的标题可能还停在上一讲。仅有一个 Edge 窗口且能核实原选中页时，
            # 先保存原页和所有旧 ID 的顺序，调起后再核实课堂。不能从相邻位置猜课堂。
            if ($WindowTabs.Count -ne 1 -or $w.Tabs.Count -lt 2 -or -not $w.Candidate -or
                (Select-VideoWindowHandle -Page @{title=$set.Active.Name} -Candidates @($w.Candidate)) -ne $w.Hwnd) { continue }
        }
        if ($found -or $matched.Count -gt 1) { return $null }
        $videoId = if ($matched.Count) { $matched[0].Id } else { $null }
        $prev = @{Index=$set.Active.Index; Name=$set.Active.Name; Id=$set.Active.Id;
                  VideoName=$Title; VideoId=$videoId; Order=$set.Order}
        $found = @{Hwnd=[IntPtr]$w.Hwnd; PrevTab=$prev}
    }
    return $found
}

function Read-RaisedClassroomTabs {
    # 调用方已核对原生窗口完整标题、句柄和进程。原标签必须保持原 ID 和完整标题。
    # 只在调起时允许补认旧课堂 ID，长按结束后不能猜测新身份。
    param($Info, $Ws, [switch]$Binding, [ref]$Issue)
    $prev = $Info.PrevTab
    if (-not $Binding -and -not $prev.VideoId) {
        $Issue.Value = '调起时未确认课堂标签'
        return $null
    }
    $tabs = @(Read-WindowTabs -Hwnd $Info.Hwnd -Previous $prev -Binding:$Binding)
    $set = Get-VerifiedTabSet -Tabs $tabs
    if (-not $set) { $Issue.Value = '标签栏或选中状态不明确'; return $null }
    $active = $set.Active
    if (-not $prev.Order.ContainsKey($active.Id) -or
        ($Binding -and $active.Id -ceq $prev.Id) -or
        ($prev.VideoId -and $active.Id -cne $prev.VideoId)) {
        $Issue.Value = '选中的标签已变化'
        return $null
    }
    if ($active.Name -cne $prev.VideoName) {
        # 播放状态会改变标签栏的辅助名称。只对已选中的旧 ID 用已绑定课堂的完整标题和可见性复核，
        # 不截取标题前缀，不改原标签。这里修正的仅是本次读取的副本，不写入浏览器。
        $Issue.Value = '课堂标签标题未核实'
        if (Test-StopRequested) { return $null }
        $title = ConvertTo-Json -InputObject $prev.VideoName -Compress
        try {
            $same = Invoke-Js -Ws $Ws -Expression "(document.visibilityState === 'visible' && document.title === $title)" -TimeoutMs 1500
        } catch { return $null }
        if ($same -isnot [bool] -or -not $same -or (Test-StopRequested)) { return $null }
        # 跨进程核对期间用户仍可能移窗或换页。再次核对原来的目标和位置。
        $now = Get-CdpWindowSnapshot -Ws $Ws -TimeoutMs 1500
        if (-not $now -or $now.TargetId -cne $Info.TargetId -or $now.WindowId -ne $Info.WindowId -or
            $now.Placement -cne $Info.Placement -or (Test-StopRequested)) { return $null }
        $active.Name = $prev.VideoName
    }
    if (@($tabs | Where-Object { $_.Name -ceq $prev.VideoName }).Count -ne 1 -or
        -not (Get-VerifiedTabSet -Tabs $tabs -PrevTab $prev)) {
        $Issue.Value = '标签重复、原页或顺序已变化'
        return $null
    }
    return @{ Active=$active; Tabs=$tabs }
}

function Get-TabRestoreAction {
    param($PrevTab, $Tabs)
    if (-not $PrevTab.VideoId -or $PrevTab.Id -ceq $PrevTab.VideoId) { return $null }
    $set = Get-VerifiedTabSet -Tabs $Tabs -PrevTab $PrevTab
    if (-not $set -or $set.Active.Id -cne $PrevTab.VideoId) { return $null }
    return $set.Order[$PrevTab.Id]
}

function Invoke-SelectWindowTab {
    param([IntPtr]$Hwnd, $PrevTab, $Tabs, [IntPtr]$Foreground = $Hwnd)
    try {
        $idx = Get-TabRestoreAction -PrevTab $PrevTab -Tabs $tabs
        if ($null -eq $idx -or [LiruWin32Raise]::GetForegroundWindow() -ne $Foreground -or (Test-StopRequested)) { return $false }
        $active = @($tabs | Where-Object { $_.Selected })
        return [LiruWin32Raise]::SelectTab($Hwnd, $tabs[$idx], $active[0], $Foreground, [string]$StopFlag)
    } catch { return $false }
}

function Get-CdpWindowSnapshot {
    # 只读获取课堂标签所在窗口的 CDP windowId 与 windowState（由适配器绑定到本课堂标签，不会拿到别的窗口）。
    param($Ws, [int]$TimeoutMs = 4000)
    try {
        $ti = Send-CdpCommand -Ws $Ws -Method 'Target.getTargetInfo' -TimeoutMs $TimeoutMs
        $tid = $ti.result.targetInfo.targetId
        if ([string]::IsNullOrEmpty($tid) -or (Test-StopRequested)) { return $null }
        $w = Send-CdpCommand -Ws $Ws -Method 'Browser.getWindowForTarget' -Params @{ targetId = $tid } -TimeoutMs $TimeoutMs
        $b = $w.result.bounds
        if (-not $b -or $b.windowState -notin 'normal','maximized','minimized','fullscreen') { return $null }
        # 位置只用于比较。跨屏、贴靠、缩放、进入全屏等变化都不应被覆盖。
        return @{ TargetId=$tid; WindowId=$w.result.windowId; WindowState=$b.windowState
                  Placement=(@($b.windowState,$b.left,$b.top,$b.width,$b.height) -join '|') }
    } catch {
        return $null
    }
}

function Set-CdpWindowState {
    # 通过接管适配器白名单命令按精确 windowId 修改窗口状态（只用于 normal 还原 / minimized 还原原状）。
    param($Ws, $WindowId, [string]$State)
    if (-not $WindowId -or [int64]$WindowId -le 0) { return $false }
    try {
        $null = Send-CdpCommand -Ws $Ws -Method 'Browser.setWindowBounds' `
            -Params @{ windowId = $WindowId; bounds = @{ windowState = $State } } -TimeoutMs 4000
        return $true
    } catch {
        return $false
    }
}

function Get-VideoWindowBeforeInfo {
    # 第一次抬窗前只记录一次：课堂窗口原本是否最小化、CDP windowId、弹窗前的前台窗口句柄。
    param($Ws)
    $snap = Get-CdpWindowSnapshot -Ws $Ws
    $prevFg = [IntPtr]::Zero
    try {
        Initialize-LiruWin32Raise
        $prevFg = [LiruWin32Raise]::GetForegroundWindow()
    } catch { }
    $winId = $null
    $wasMin = $false
    if ($snap) {
        $winId = $snap.WindowId
        $wasMin = ($snap.WindowState -eq 'minimized')
    }
    $fgOwner = [uint32]0
    try { [void][LiruWin32Raise]::GetWindowThreadProcessId($prevFg,[ref]$fgOwner) } catch {}
    return @{
        PrevOwner=$fgOwner; PrevFgHwnd=$prevFg; TargetId=$snap.TargetId; WindowId=$winId; WasMinimized=$wasMin; Placement=$snap.Placement
        Hwnd=[IntPtr]::Zero; TabScanned=$false; PrevTab=$null; Before=@{}; RaisedFg=[IntPtr]::Zero; Interrupted=$false
    }
}

function Invoke-VideoWindowRaise {
    # 先记下用户正在看的标签。无法关联唯一 Edge 窗口时只向已绑定的课堂标签发命令。
    param($Ws, $Snapshot = $null)
    if ($null -eq $Snapshot) { $Snapshot = Get-VideoWindowBeforeInfo -Ws $Ws }
    if (-not $Snapshot.WindowId -or $Snapshot.Interrupted -or (Test-StopRequested)) { return $Snapshot }
    try {
        $title = [string](Invoke-Js -Ws $Ws -Expression 'document.title' -TimeoutMs 2000)
        if (Test-StopRequested) { return $Snapshot }
        $first = -not $Snapshot.TabScanned
        if ($first) {
            $Snapshot.TabScanned = $true
            $Snapshot.Title = $title
            $windows = @()
            $scan = [Diagnostics.Stopwatch]::StartNew()
            # 缺少 UIA 时仍可按已绑定的标签调起，禁用原生窗口猜测。
            $eligible = @()
            try {
                $eligible = @(Get-VideoWindowCandidates | Where-Object {
                    $_.ProcessName -eq 'msedge' -and $_.Visible -and -not $_.ToolWindow -and -not $_.Cloaked
                })
            } catch {}
            foreach ($c in $eligible) {
                if (Test-StopRequested) { return $Snapshot }
                if ($scan.ElapsedMilliseconds -ge 1600) { $windows = @(); break }
                # 切换标签可能改变 Edge 标题和前后顺序，必须在首次调窗之前保存。
                $above = $null
                if (-not $Snapshot.WasMinimized -and $c.Hwnd -ne $Snapshot.PrevFgHwnd) {
                    $above = Get-WindowAbove -Hwnd $c.Hwnd
                }
                $Snapshot.Before[$c.Hwnd] = @{ OwnerId=$c.OwnerId; Above=$above }
                if (Test-StopRequested) { return $Snapshot }
                $tabs = @(Read-WindowTabs -Hwnd $c.Hwnd)
                if (Test-StopRequested) { return $Snapshot }
                $windows += @{ Hwnd=$c.Hwnd; Tabs=$tabs; Candidate=$c }
            }
            $found = Find-ClassroomTabWindow -Title $title -WindowTabs $windows
            if ($found) {
                $Snapshot.Hwnd = $found.Hwnd
                $Snapshot.PrevTab = $found.PrevTab
            }
        }
        $cur = Get-CdpWindowSnapshot -Ws $Ws
        if (-not $cur -or $cur.TargetId -cne $Snapshot.TargetId -or $cur.WindowId -ne $Snapshot.WindowId -or $cur.Placement -cne $Snapshot.Placement -or
            $title -cne $Snapshot.Title -or
            (Test-StopRequested)) { return $Snapshot }
        $fg = [LiruWin32Raise]::GetForegroundWindow()
        if ($fg -ne $Snapshot.PrevFgHwnd -and $fg -ne $Snapshot.Hwnd) { return $Snapshot }
        if ($Snapshot.RaisedFg -ne [IntPtr]::Zero -and $fg -ne $Snapshot.RaisedFg) { return $Snapshot }
        if ($Snapshot.PrevTab) {
            $expected = if ($Snapshot.RaisedFg -eq [IntPtr]::Zero) { $Snapshot.PrevTab.Id } else { $Snapshot.PrevTab.VideoId }
            $current = Get-VerifiedTabSet -Tabs @(Read-WindowTabs -Hwnd $Snapshot.Hwnd) -PrevTab $Snapshot.PrevTab
            if (-not $current -or $current.Active.Id -cne $expected -or
                [LiruWin32Raise]::GetForegroundWindow() -ne $fg -or (Test-StopRequested)) { return $Snapshot }
        }
        # 已选中的课堂只被别的应用盖住时，先尝试露出窗口，键盘焦点留在原应用。
        # 后续依然由页面报告是否可见，失败才沿用原来的调起路径，合计仍最多三次。
        if ($first -and -not $Snapshot.WasMinimized -and
            $fg -ne [IntPtr]::Zero -and $fg -ne $Snapshot.Hwnd -and $Snapshot.PrevTab -and
            $Snapshot.PrevTab.Id -ceq $Snapshot.PrevTab.VideoId -and
            (Select-VideoWindowHandle -Page @{title=$title} -Candidates $eligible) -eq $Snapshot.Hwnd) {
            $before = $Snapshot.Before[$Snapshot.Hwnd]
            if ($before.Above -and (Invoke-NativeWindowRaise -Hwnd $Snapshot.Hwnd -OwnerId $before.OwnerId -Foreground $fg -NoActivate)) {
                $Snapshot.OwnerId = $before.OwnerId
                $Snapshot.RaisedFg = $fg
                return $Snapshot
            }
        }
        if ($cur.WindowState -eq 'minimized') {
            if (-not $Snapshot.WasMinimized -or $Snapshot.RaisedFg -ne [IntPtr]::Zero) { return $Snapshot }
            if (-not (Set-CdpWindowState -Ws $Ws -WindowId $cur.WindowId -State 'normal')) { return $Snapshot }
            if (Test-StopRequested) { return $Snapshot }
            $shown = Get-CdpWindowSnapshot -Ws $Ws
            if (-not $shown -or $shown.TargetId -cne $Snapshot.TargetId -or $shown.WindowId -ne $Snapshot.WindowId -or $shown.WindowState -eq 'minimized') { return $Snapshot }
            $Snapshot.Placement = $shown.Placement
        }
        $currentFg = [LiruWin32Raise]::GetForegroundWindow()
        if ((Test-StopRequested) -or ($currentFg -ne $fg -and $currentFg -ne $Snapshot.Hwnd -and
            -not ($Snapshot.WasMinimized -and $Snapshot.Before.Count -eq 1 -and $Snapshot.Before.ContainsKey($currentFg)))) { return $Snapshot }
        $null = Send-CdpCommand -Ws $Ws -Method 'Page.bringToFront' -TimeoutMs 3000
        if (Test-StopRequested) { return $Snapshot }
        # 已有调起前的标签快照时，先保留它与进程的关联。标题同步慢不应丢掉还原依据。
        if ($Snapshot.PrevTab) {
            $Snapshot.OwnerId = $Snapshot.Before[$Snapshot.Hwnd].OwnerId
            $Snapshot.RaisedFg = [LiruWin32Raise]::GetForegroundWindow()
        }
        # 标题与调起回包异步。已同步时立即继续，只读重查时不再发激活或切页请求。
        foreach ($delay in 0,60,120,180) {
            if ($delay) { Start-Sleep -Milliseconds $delay }
            if (Test-StopRequested) { return $Snapshot }
            $cands = @(Get-VideoWindowCandidates)
            $hwnd = Select-VideoWindowHandle -Page @{title=$title} -Candidates $cands
            # 标题未同步时也要观察前台。课堂已激活后又失去焦点，不再把原应用误当成尚未交出焦点。
            $fg = [LiruWin32Raise]::GetForegroundWindow()
            if (($Snapshot.PrevTab -and $Snapshot.RaisedFg -eq $Snapshot.Hwnd -and $fg -ne $Snapshot.Hwnd) -or
                $fg -notin @($currentFg,$Snapshot.Hwnd,$hwnd)) {
                $Snapshot.Interrupted = $true
                return $Snapshot
            }
            if ($Snapshot.PrevTab -and $fg -eq $Snapshot.Hwnd) { $Snapshot.RaisedFg = $fg }
            if ($hwnd) { break }
        }
        if (-not $hwnd -or ($Snapshot.Hwnd -ne [IntPtr]::Zero -and $Snapshot.Hwnd -ne $hwnd)) { return $Snapshot }
        $before = $Snapshot.Before[$hwnd]
        if (-not $before -or $before.OwnerId -ne ($cands | Where-Object { $_.Hwnd -eq $hwnd }).OwnerId) { return $Snapshot }
        if ($Snapshot.Hwnd -eq [IntPtr]::Zero -and $cands.Count -ne 1) { return $Snapshot }
        $Snapshot.Hwnd = $hwnd
        $Snapshot.OwnerId = $before.OwnerId
        if ($Snapshot.PrevTab -and -not $Snapshot.PrevTab.VideoId) {
            # 只在本次调起时补全课堂身份。不能等到长按结束，再把用户新选中的同名页当成课堂。
            $issue = ''
            $set = Read-RaisedClassroomTabs -Info $Snapshot -Ws $Ws -Binding -Issue ([ref]$issue)
            if (-not $set -or [LiruWin32Raise]::GetForegroundWindow() -ne $fg -or (Test-StopRequested)) { return $Snapshot }
            $Snapshot.PrevTab.VideoId = $set.Active.Id
        }
        if ($fg -eq $Snapshot.PrevFgHwnd -and $fg -ne $hwnd) {
            $null = Invoke-NativeWindowRaise -Hwnd $hwnd -OwnerId $Snapshot.OwnerId -Foreground $fg
            # 前台转交可能晚于请求返回。只在原应用仍在前台时短暂观察，不再发激活请求。
            foreach ($delay in 40,80) {
                if ((Test-StopRequested) -or [LiruWin32Raise]::GetForegroundWindow() -ne $fg) { break }
                Start-Sleep -Milliseconds $delay
            }
        }
        $Snapshot.RaisedFg = [LiruWin32Raise]::GetForegroundWindow()
    } catch { }
    return $Snapshot
}

function Test-VideoWindowActive {
    param($Info, $Ws, [ref]$CurrentTabs, [ref]$TabIssue)
    $now = Get-CdpWindowSnapshot -Ws $Ws
    if (-not $now -or $now.TargetId -cne $Info.TargetId -or $now.WindowId -ne $Info.WindowId -or $now.WindowState -eq 'minimized' -or
        $now.Placement -cne $Info.Placement -or (Test-StopRequested)) { return $false }
    $cands = @(Get-VideoWindowCandidates)
    $match = Select-VideoWindowHandle -Page @{title=$Info.Title} -Candidates $cands
    if ($match -ne $Info.Hwnd -or ($cands | Where-Object { $_.Hwnd -eq $match }).OwnerId -ne $Info.OwnerId) { return $false }
    if ($Info.PrevTab) {
        $issue = ''
        $set = Read-RaisedClassroomTabs -Info $Info -Ws $Ws -Issue ([ref]$issue)
        if (-not $set) {
            if ($null -ne $TabIssue) { $TabIssue.Value = $issue }
            return $false
        }
        if ($null -ne $CurrentTabs) { $CurrentTabs.Value = $set.Tabs }
    }
    return $true
}

function Restore-VideoWindowOrder {
    # 切回前台应用只能保证它在顶层。把课堂单独插回原来相邻的普通窗口之后。
    param($Info)
    $hwnd = $Info.Hwnd
    $above = $Info.Before[$hwnd].Above
    if (-not $above -or -not $above.OwnerId -or (Test-StopRequested)) { return }
    if ((Get-RestorableWindowOwner -Hwnd $hwnd -ForOrder) -ne $Info.OwnerId -or
        (Get-RestorableWindowOwner -Hwnd $above.Hwnd -ForOrder) -ne $above.OwnerId) { return }
    $current = Get-WindowAbove -Hwnd $hwnd
    if ($current -and ($current.Hwnd -eq $above.Hwnd -or $current.Hwnd -ne $Info.PrevFgHwnd)) { return }
    if ((Test-StopRequested) -or [LiruWin32Raise]::GetForegroundWindow() -notin @($hwnd, $Info.PrevFgHwnd)) { return }
    # 异步、不激活、不改尺寸/坐标、不动所有者。即使系统拒绝切换焦点，也可以只退回原层次。
    if ([LiruWin32Raise]::SetWindowPos($hwnd, $above.Hwnd, 0, 0, 0, 0, 0x4213)) {
        Write-Log '已请求恢复课堂窗口原来的前后顺序' '信息'
    }
}

function Restore-VideoWindowAfterConfirm {
    param($Info, $Ws = $null)
    if (-not $Info -or -not $Ws -or (Test-StopRequested)) { return }
    try {
        Initialize-LiruWin32Raise
        $prev = [IntPtr]$Info.PrevFgHwnd
        $hwnd = [IntPtr]$Info.Hwnd
        $fg = [LiruWin32Raise]::GetForegroundWindow()
        # 只允许仍在前台的课堂，或调起后一直未交出焦点的原应用。手动切回原应用也视为接管。
        $keptFocus = $fg -eq $prev -and $fg -ne $hwnd -and $fg -ne [IntPtr]::Zero -and
            $Info.RaisedFg -eq $prev -and $Info.PrevOwner -and (Get-RestorableWindowOwner -Hwnd $prev) -eq $Info.PrevOwner
        $tabs = $null
        $tabIssue = ''
        if ($Info.Interrupted -or $hwnd -eq [IntPtr]::Zero -or ($fg -ne $hwnd -and -not $keptFocus) -or
            ($Info.RaisedFg -and $Info.RaisedFg -ne [IntPtr]::Zero -and $Info.RaisedFg -ne $fg) -or
            -not (Test-VideoWindowActive -Info $Info -Ws $Ws -CurrentTabs ([ref]$tabs) -TabIssue ([ref]$tabIssue)) -or
            [LiruWin32Raise]::GetForegroundWindow() -ne $fg -or (Test-StopRequested)) {
            if ($tabIssue) {
                Write-Log ("未切回原标签：{0}" -f $tabIssue) '信息'
            } else {
                Write-Log '未能核实课堂窗口或前台已变化，保留当前窗口状态' '信息'
            }
            return
        }
        # 用户改过标签次序或切去别处时，不能再切页、缩窗或抢回原来的焦点。
        if ($Info.PrevTab -and $Info.PrevTab.Id -cne $Info.PrevTab.VideoId) {
            if (-not (Invoke-SelectWindowTab -Hwnd $hwnd -PrevTab $Info.PrevTab -Tabs $tabs -Foreground $fg)) {
                Write-Log '未能确认切回原标签页的结果，请检查 Edge 当前标签' '信息'
                return
            }
            # 原生选中标签有时会同时激活 Edge。若确实发生，后面按原窗口身份归还焦点。
            if ($keptFocus -and [LiruWin32Raise]::GetForegroundWindow() -eq $hwnd) {
                $fg = $hwnd
                $keptFocus = $false
            }
            Write-Log '已切回弹窗前正在看的标签页' '信息'
        } elseif (-not $Info.PrevTab) {
            Write-Log '调起前未能唯一识别原标签页，未自动切回' '信息'
        }
        if ([LiruWin32Raise]::GetForegroundWindow() -ne $fg -or (Test-StopRequested)) { return }
        if ($Info.WasMinimized) {
            if (Set-CdpWindowState -Ws $Ws -WindowId $Info.WindowId -State 'minimized') {
                Write-Log '课堂窗口已恢复最小化' '信息'
            }
        }
        if ($prev -eq $hwnd -or -not $Info.PrevOwner -or (Get-RestorableWindowOwner -Hwnd $prev) -ne $Info.PrevOwner -or
            [LiruWin32Raise]::GetForegroundWindow() -ne $fg -or (Test-StopRequested)) { return }
        if (-not $keptFocus -and [LiruWin32Raise]::SetForegroundWindow($prev)) {
            Write-Log '已把窗口焦点还给弹窗前的窗口' '信息'
        }
        if (-not $Info.WasMinimized -and $Info.Before) { Restore-VideoWindowOrder -Info $Info }
    } catch {
        Write-Log '恢复窗口时发生异常，已停止后续窗口操作' '信息'
    }
}

function Invoke-LongPressConfirm {
    # 只处理本次已核实、可见的原按钮。任何输入错误都先松开，再由外层只读复核。
    # 用 Stopwatch 单调计时；按住期间弹窗一旦消失立即松开。
    # 隐藏或按钮位移时先松开，重新调起只由外层执行，沿用最初的窗口快照和次数上限。
    param($Ws, $Original, $State, [int]$MaxHoldSeconds, $Handoff)
    if (Test-StopRequested) { return }
    $x = $State.holdX
    $y = $State.holdY
    if (-not $State.visible -or -not $State.dialog -or $null -eq $x -or $null -eq $y) { return }
    $common = @{ x=$x; y=$y; button='left'; clickCount=1 }
    $pressed = $false
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $maxTicks = [Math]::Max(4, [int][Math]::Ceiling($MaxHoldSeconds / 0.18) + 4)
    try {
        $null = Send-CdpCommand -Ws $Ws -Method 'Input.dispatchMouseEvent' -Params ($common + @{ type='mouseMoved'; buttons=0 }) -TimeoutMs 4000
        Start-Sleep -Milliseconds 60
        if ((Test-StopRequested) -or $timer.Elapsed.TotalSeconds -ge $MaxHoldSeconds) { return }
        $pressed = $true
        $null = Send-CdpCommand -Ws $Ws -Method 'Input.dispatchMouseEvent' -Params ($common + @{ type='mousePressed'; buttons=1 }) -TimeoutMs 4000
        $checkAt = 0.8
        $tick = 0
        while ($tick -lt $maxTicks -and $timer.Elapsed.TotalSeconds -lt $MaxHoldSeconds) {
            if (Test-StopRequested) { break }
            Start-Sleep -Milliseconds (Get-Random -Minimum 180 -Maximum 260)
            if ((Test-StopRequested) -or $timer.Elapsed.TotalSeconds -ge $MaxHoldSeconds) { break }
            $tick++
            if ($timer.Elapsed.TotalSeconds -ge $checkAt) {
                $st = Read-ConfirmState -Ws $Ws -Original $Original
                if (-not $st) { break }
                if (-not $st.dialog) { return 'closed' }
                if (-not $st.visible -or $null -eq $st.holdX -or $null -eq $st.holdY -or
                    [Math]::Abs($st.holdX - $x) -gt 8 -or [Math]::Abs($st.holdY - $y) -gt 8) { break }
                $risk = Get-SiteRisk -Ws $Ws -Handoff $Handoff -RequireObservation
                if ($risk) { throw ([string]$risk.reason) }
                if (Test-StopRequested) { break }
                $checkAt = $timer.Elapsed.TotalSeconds + 0.8
            }
            if ((Test-StopRequested) -or $timer.Elapsed.TotalSeconds -ge $MaxHoldSeconds) { break }
            $jx = $x + (($tick % 3) - 1)
            $jy = $y + ((($tick + 1) % 3) - 1)
            $null = Send-CdpCommand -Ws $Ws -Method 'Input.dispatchMouseEvent' -TimeoutMs 4000 `
                -Params @{ x=$jx; y=$jy; button='left'; buttons=1; type='mouseMoved' }
        }
    } catch {
        # 输入超时可能伴随弹窗关闭。绝不补发按下，交给外层核实当前页。
        if ($_.Exception.Message -notmatch '超时' -or $_.Exception.Message -like '页面状态*') { throw }
        return 'input-timeout'
    } finally {
        if ($pressed) {
            try {
                $null = Send-CdpCommand -Ws $Ws -Method 'Input.dispatchMouseEvent' -TimeoutMs 3000 `
                    -Params ($common + @{ type='mouseReleased'; buttons=0 })
            } catch { throw '无法确认鼠标已松开，请查看 Edge' }
        }
    }
}

function Wait-UserConfirm {
    # 唯一的人工确认等待实现：单 Stopwatch 计时 + 硬轮数上限双保险，每秒查停止标志。
    # 传入 $MaxSeconds（剩余秒数）时严格按剩余时间封顶，绝不因多次转人工而重置 15 分钟上限。
    param($Ws, $Original, [int]$PollSeconds, [int]$MaxMinutes, $Handoff, [double]$MaxSeconds = 0)
    if ($PSBoundParameters.ContainsKey('MaxSeconds')) { $limitSec = $MaxSeconds } else { $limitSec = [double]$MaxMinutes * 60 }
    if ($limitSec -le 0) { return 'timeout' }
    if ($PollSeconds -lt 1) { $PollSeconds = 1 }
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $maxOuter = [int][Math]::Ceiling($limitSec / $PollSeconds) + 2
    for ($outer = 0; $outer -lt $maxOuter -and $timer.Elapsed.TotalSeconds -lt $limitSec; $outer++) {
        if (Test-StopRequested) { return 'stopped' }
        $st = Read-ConfirmState -Ws $Ws -Original $Original
        if (-not $st) { return 'stopped' }
        if (-not $st.dialog) { return 'clear' }
        $risk = Get-SiteRisk -Ws $Ws -Handoff $Handoff -RequireObservation
        if ($risk) { throw ([string]$risk.reason) }
        $steps = [Math]::Max(1, [int][Math]::Ceiling($PollSeconds))
        for ($i = 0; $i -lt $steps; $i++) {
            if (Test-StopRequested) { return 'stopped' }
            $remainMs = [int][Math]::Ceiling(($limitSec - $timer.Elapsed.TotalSeconds) * 1000)
            if ($remainMs -le 0) { break }
            Start-Sleep -Milliseconds ([Math]::Min(1000, $remainMs))
            if (Test-StopRequested) { return 'stopped' }
            if ($timer.Elapsed.TotalSeconds -ge $limitSec) { return 'timeout' }
        }
    }
    return 'timeout'
}

function Invoke-AutoConfirm {
    # 弹窗处理总状态机：全程单一 Stopwatch $clock 封顶 $maxWait 分钟（默认 15 分钟），绝不无限轮询。
    # - 弹窗不可见（最小化/被盖住/关屏）：先尝试抬窗 3 次；抬不起来就不反复抢焦点，安静等窗口露出。
    #   用户打开屏幕后，下一轮读取发现弹窗 visible 立即自动长按补按，本人零点击。
    # - 自动按掉弹窗：把窗口还原成弹窗前的样子（原本最小化则缩回；原本开着则把焦点还给弹窗前窗口）。
    # - 按钮不明确或尝试用尽时，只等弹窗关闭，沿用剩余时间。
    param($Ws, [int]$Index, [string]$Title, $Cfg, [int]$PollSeconds, $Original, $Handoff)
    $attempts = [int]$Cfg.confirm_max_attempts
    if ($attempts -lt 1) { $attempts = 3 }
    $maxHold = [int]$Cfg.confirm_hold_seconds
    if ($maxHold -lt 5) { $maxHold = 25 }
    $maxWait = [int]$Cfg.wait_confirm_max_minutes
    if ($maxWait -lt 1) { $maxWait = 15 }
    if ($PollSeconds -lt 1) { $PollSeconds = 3 }
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $maxSec = [double]($maxWait * 60)
    $maxLoops = [int][Math]::Ceiling($maxSec / 0.5) + 20
    $a = 0
    $raiseTries = 0
    $notifiedHidden = $false
    $winSnapshot = $null
    for ($loop = 0; $loop -lt $maxLoops -and $clock.Elapsed.TotalSeconds -lt $maxSec; $loop++) {
        if (Test-StopRequested) { return 'stopped' }
        if ($Ws.State -ne 'Open') { throw '本机调试连接已断开' }
        $risk = Get-SiteRisk -Ws $Ws -Handoff $Handoff -RequireObservation
        if ($risk) { throw ([string]$risk.reason) }
        $st = Read-ConfirmState -Ws $Ws -Original $Original
        if (-not $st -or (Test-StopRequested)) { return 'stopped' }
        if (-not $st.dialog) {
            # 过渡动画/异步回执可能使按钮短暂消失。消失不代表网站已记账，隔 600ms 再确认一次。
            $leftMs = [int][Math]::Floor(($maxSec - $clock.Elapsed.TotalSeconds) * 1000)
            if ($leftMs -le 0) { break }
            Start-Sleep -Milliseconds ([Math]::Min(600, $leftMs))
            if (Test-StopRequested) { return 'stopped' }
            $st = Read-ConfirmState -Ws $Ws -Original $Original
            if (-not $st -or (Test-StopRequested)) { return 'stopped' }
            if (-not $st.dialog) {
                if ($winSnapshot -and $a -gt 0 -and -not (Test-StopRequested)) { Restore-VideoWindowAfterConfirm -Info $winSnapshot -Ws $Ws }
                return 'clear'
            }
        }
        if ($clock.Elapsed.TotalSeconds -ge $maxSec) { return 'timeout' }
        if (-not $st.visible) {
            if ($raiseTries -lt 3) {
                $raiseTries++
                if ($null -eq $winSnapshot) { $winSnapshot = Get-VideoWindowBeforeInfo -Ws $Ws }
                if ($raiseTries -eq 1) {
                    Write-Log '考勤弹窗已出现，但课堂窗口当前不可见（可能被其他窗口遮挡或屏幕已关闭），正在把窗口抬到前台…' '提醒'
                }
                $winSnapshot = Invoke-VideoWindowRaise -Ws $Ws -Snapshot $winSnapshot
                # 窗口已经露出就提前结束等待。仍被遮挡时两次调起之间仍至少间隔 1.5 秒。
                foreach ($delay in 150,350,500,500) {
                    if (Test-StopRequested) { return 'stopped' }
                    $leftMs = [int][Math]::Floor(($maxSec - $clock.Elapsed.TotalSeconds) * 1000)
                    if ($leftMs -le 0) { return 'timeout' }
                    Start-Sleep -Milliseconds ([Math]::Min($delay,$leftMs))
                    if (Test-StopRequested) { return 'stopped' }
                    if ($clock.Elapsed.TotalSeconds -ge $maxSec) { return 'timeout' }
                    $observed = Read-ConfirmState -Ws $Ws -Original $Original
                    if (-not $observed -or $observed.visible -or -not $observed.dialog) { break }
                }
                continue
            }
            if (-not $notifiedHidden) {
                Write-Log ("考勤弹窗已出现，但课堂窗口仍不可见（可能被其他窗口遮挡或屏幕已关闭）；窗口露出后脚本会立即自动补按，也可在 Edge 按页面提示确认，最多等待 {0} 分钟" -f $maxWait) '警告'
                Show-Reminder -Title '弹窗需要你本人确认' -Text ("第 {0} 讲《{1}》：窗口被遮挡或屏幕关闭。打开屏幕让弹窗露出后，脚本会自动帮你按。" -f $Index, $Title)
                $notifiedHidden = $true
            }
            $sleepSec = [int][Math]::Min($PollSeconds, [Math]::Max(1, [int][Math]::Ceiling($maxSec - $clock.Elapsed.TotalSeconds)))
            for ($s = 0; $s -lt $sleepSec; $s++) {
                if (Test-StopRequested) { return 'stopped' }
                Start-Sleep -Seconds 1
                if ($clock.Elapsed.TotalSeconds -ge $maxSec) { return 'timeout' }
            }
            continue
        }
        if ($null -eq $st.holdX -or $null -eq $st.holdY) {
            Write-Log ("考勤弹窗仍在，但未找到唯一可安全点击的确认按钮，请在 Edge 按页面提示确认，最多等待 {0} 分钟" -f $maxWait) '警告'
            Show-Reminder -Title '弹窗需要你本人确认' -Text ("第 {0} 讲《{1}》，未找到可安全点击的确认按钮，请在 Edge 按页面提示确认。" -f $Index, $Title)
            return (Wait-UserConfirm -Ws $Ws -Original $Original -PollSeconds $PollSeconds -MaxMinutes $maxWait `
                -MaxSeconds ($maxSec - $clock.Elapsed.TotalSeconds) -Handoff $Handoff)
        }
        if ($a -ge $attempts) {
            Write-Log ("自动长按多次未关闭弹窗，请在 Edge 按页面提示确认，最多等待 {0} 分钟" -f $maxWait) '警告'
            Show-Reminder -Title '弹窗需要你本人确认' -Text ("第 {0} 讲《{1}》，自动长按未关闭弹窗，请在 Edge 按页面提示确认。" -f $Index, $Title)
            return (Wait-UserConfirm -Ws $Ws -Original $Original -PollSeconds $PollSeconds -MaxMinutes $maxWait `
                -MaxSeconds ($maxSec - $clock.Elapsed.TotalSeconds) -Handoff $Handoff)
        }
        if (Test-StopRequested) { return 'stopped' }
        $a++
        Write-Log ("第 {0} 讲《{1}》弹出【考勤确认】，自动长按「按住确认」进行校验（第 {2}/{3} 次，每次最多按住 {4} 秒）" -f $Index, $Title, $a, $attempts, $maxHold) '提醒'
        $holdSec = [int][Math]::Max(1, [Math]::Floor([Math]::Min($maxHold, $maxSec - $clock.Elapsed.TotalSeconds)))
        $outcome = Invoke-LongPressConfirm -Ws $Ws -Original $Original -State $st -MaxHoldSeconds $holdSec -Handoff $Handoff
        if ($outcome -eq 'input-timeout') {
            $attempts = $a
            Write-Log '页面输入响应超时，正在重新核对课堂状态' '提醒'
        }
        if (Test-StopRequested) { return 'stopped' }
        # 按住期间已经观察到关闭，外层还会再读两次，保留其中的 600ms 稳定性检查。
        if ($outcome -eq 'closed') { continue }
        $leftMs = [int][Math]::Floor(($maxSec - $clock.Elapsed.TotalSeconds) * 1000)
        if ($leftMs -gt 0) { Start-Sleep -Milliseconds ([Math]::Min(600, $leftMs)) }
    }
    return 'timeout'
}

# =====================================================================
