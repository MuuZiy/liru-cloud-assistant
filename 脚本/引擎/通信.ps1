# =====================================================================
# 4. CDP（Chrome DevTools Protocol）最小客户端
# =====================================================================
function Get-CdpTarget {
    param([int]$Port, [string]$CourseDir = $ScriptDir)
    # 只认本工具的适配器，不能把端口上的其他服务或浏览器误当成目标。
    $attachState = Get-EdgeAttachState -Port $Port
    if (-not $attachState.connected) { throw ([string]$attachState.message) }
    # 用 .NET 直接请求，绕过系统代理设置
    $url = "http://127.0.0.1:$Port/json/list"
    $req = [System.Net.HttpWebRequest]::Create($url)
    $req.Proxy = $null
    $req.Timeout = 4000
    $req.ReadWriteTimeout = 4000
    $resp = $req.GetResponse()
    $reader = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
    try { $json = $reader.ReadToEnd() }
    finally { $reader.Dispose(); $resp.Dispose() }
    $parsed = ConvertFrom-Json -InputObject $json
    $pages = @($parsed | Where-Object {
        if ($_.type -ne 'page') { return $false }
        if ($SelfTest) { return $true }
        try {
            $u = [Uri]([string]$_.url)
            return $u.Scheme -in @('http', 'https') -and $u.Host -eq 'moodle.scnu.edu.cn' -and $u.Port -in @(80,443) -and -not $u.UserInfo
        } catch { return $false }
    })
    if ($pages.Count -eq 0) { return $null }
    # 引擎连接前页面可能已变化。多个课堂页不按标题、插件或旧清单猜一个。
    if ($pages.Count -gt 1) { throw '检测到多个课堂标签，请只保留要使用的课堂标签。' }
    return $pages[0]
}

function Connect-Cdp {
    param([int]$Port)
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $target = $null
    for ($attempt = 0; $attempt -lt 80 -and $sw.Elapsed.TotalSeconds -lt 40 -and -not $target; $attempt++) {
        if (Test-StopRequested) { return $null }
        try { $target = Get-CdpTarget -Port $Port } catch {
            if ($_.Exception.Message -like '*多个课堂标签*') { throw }
        }
        if (-not $target) {
            for ($s = 0; $s -lt 9 -and $sw.Elapsed.TotalSeconds -lt 40; $s++) {
                if (Test-StopRequested) { return $null }
                Start-Sleep -Milliseconds 100
            }
        }
    }
    if (Test-StopRequested) { return $null }
    if (-not $target) { throw "无法获取浏览器调试目标（端口 $Port）" }
    $ws = New-Object System.Net.WebSockets.ClientWebSocket
    $ws.Options.Proxy = $null
    try {
        $connectTask = $ws.ConnectAsync([Uri]$target.webSocketDebuggerUrl, [System.Threading.CancellationToken]::None)
        for ($tick=0; $tick -lt 60 -and -not $connectTask.IsCompleted; $tick++) {
            if (Test-StopRequested) { $ws.Abort(); $ws.Dispose(); return $null }
            $null = $connectTask.Wait(250)
        }
        if (-not $connectTask.IsCompleted) { throw "连接调试端口超时（15 秒）" }
        $null = $connectTask.GetAwaiter().GetResult()
        if (Test-StopRequested) { $ws.Dispose(); return $null }
    } catch {
        try { $ws.Abort(); $ws.Dispose() } catch { }
        throw
    }
    Write-Log ("已附着到浏览器窗口：{0}" -f $target.title) '成功'
    return $ws
}

function Get-CdpContext {
    param($Ws)
    # 缓冲区和请求序号跟随连接。每个连接只分配一套，重连不会复用旧连接的状态。
    if (-not $Ws.PSObject.Properties['LiruTransport']) {
        $context = @{ NextId = 0; Buffer = [byte[]]::new(262144); Chars = [char[]]::new(262145) }
        Add-Member -InputObject $Ws -NotePropertyName LiruTransport -NotePropertyValue $context
    }
    return $Ws.LiruTransport
}

function Receive-CdpMessage {
    # 关键：ReceiveAsync 不能“超时后还留着 pending 的 receive”再重新调用，
    # 否则同一个 WebSocket 会抛 InvalidOperationException。这里用带取消的 Receive，
    # 超时就 Abort 掉连接，让上层走重连，绝不复用半死的 socket。
    param($Ws, [int]$TimeoutMs = 30000)
    if ($TimeoutMs -lt 100) { $TimeoutMs = 100 }
    # 大多数消息是几百字节；262KB 足够课程扫描，超长消息仍会走 EndOfMessage=false 的循环拼接。
    $context = Get-CdpContext -Ws $Ws
    $buffer = $context.Buffer
    $chars = $context.Chars
    $sb = New-Object System.Text.StringBuilder
    # 解码器不能跨消息复用，防止半个中文字符串到下一条回包。
    $decoder = [System.Text.Encoding]::UTF8.GetDecoder()
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        $seg = New-Object 'System.ArraySegment[byte]' -ArgumentList (, $buffer)
        $cts = New-Object System.Threading.CancellationTokenSource
        try {
            $remaining = $TimeoutMs - [int]$watch.ElapsedMilliseconds
            if ($remaining -le 0) { throw "调试连接读取超时（${TimeoutMs}ms）" }
            $cts.CancelAfter($remaining)
            $task = $Ws.ReceiveAsync($seg, $cts.Token)
            try { $task.Wait() } catch { throw "调试连接读取超时（${TimeoutMs}ms）" }
            if ($task.IsFaulted) { throw $task.Exception.GetBaseException() }
            if ($task.IsCanceled) { throw "调试连接读取超时（${TimeoutMs}ms）" }
            $res = $task.Result
            if ($res.MessageType -eq [System.Net.WebSockets.WebSocketMessageType]::Close) {
                throw '浏览器调试连接已被关闭（Edge 窗口是否被关掉了？）'
            }
            $count = $decoder.GetChars($buffer, 0, $res.Count, $chars, 0, [bool]$res.EndOfMessage)
            [void]$sb.Append($chars, 0, $count)
            if ($res.EndOfMessage) { break }
        } catch {
            try { $Ws.Abort() } catch { }
            throw
        } finally {
            $cts.Dispose()
        }
    }
    return $sb.ToString()
}

function Send-CdpCommand {
    param($Ws, [string]$Method, $Params, [int]$TimeoutMs = 30000)
    $context = Get-CdpContext -Ws $Ws
    $id = ++$context.NextId
    # 适配器还要查标签并回传错误。给短命令预留回包时间，避免两端同时超时，
    # ReceiveAsync 先取消把仍可用的本机 WebSocket 一并销毁。长扫描预算不变。
    $upstreamMs = $TimeoutMs
    if ($TimeoutMs -ge 1000 -and $TimeoutMs -le 10000) {
        $upstreamMs -= [Math]::Min(800, [int]($TimeoutMs / 4))
    }
    $payload = @{ id = $id; method = $Method; liruTimeoutMs = $upstreamMs }
    if ($Params) { $payload['params'] = $Params }
    $json = $payload | ConvertTo-Json -Depth 8 -Compress
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    $seg = New-Object 'System.ArraySegment[byte]' -ArgumentList (, $bytes)
    $deadline = [DateTime]::UtcNow.AddMilliseconds($TimeoutMs)
    $sendCancel = New-Object System.Threading.CancellationTokenSource
    try {
        $sendCancel.CancelAfter($TimeoutMs)
        $null = $Ws.SendAsync($seg, [System.Net.WebSockets.WebSocketMessageType]::Text, $true, $sendCancel.Token).GetAwaiter().GetResult()
    } catch {
        try { $Ws.Abort() } catch { }
        throw
    } finally { $sendCancel.Dispose() }
    while ([DateTime]::UtcNow -lt $deadline) {
        $remain = [int]($deadline - [DateTime]::UtcNow).TotalMilliseconds
        if ($remain -lt 100) { break }
        $msg = Receive-CdpMessage -Ws $Ws -TimeoutMs $remain
        if ([string]::IsNullOrEmpty($msg)) { continue }
        $obj = $null
        try { $obj = ConvertFrom-Json -InputObject $msg } catch { continue }
        if ($obj.id -eq $id) {
            if ($obj.error) { throw ('调试命令失败：{0} ({1})' -f $Method, $obj.error.message) }
            return $obj
        }
    }
    throw "调试命令超时：$Method"
}

function Invoke-Js {
    param($Ws, [string]$Expression, [int]$TimeoutMs = 30000, [switch]$UserGesture)
    $params = @{
        expression    = $Expression
        returnByValue = $true
        awaitPromise  = $true
    }
    # userGesture=true 让页面把这次执行视作用户手势：video.play() 不会被自动播放策略拒绝
    if ($UserGesture) { $params['userGesture'] = $true }
    $r = Send-CdpCommand -Ws $Ws -Method 'Runtime.evaluate' -Params $params -TimeoutMs $TimeoutMs
    if ($r.result -and $r.result.exceptionDetails) {
        $desc = $r.result.exceptionDetails.text
        throw "页面脚本执行出错：$desc"
    }
    if ($r.result -and $r.result.result) {
        $names = @($r.result.result.PSObject.Properties.Name)
        if ($names -contains 'value') { return $r.result.result.value }
    }
    return $null
}
