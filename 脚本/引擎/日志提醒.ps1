# =====================================================================
# 1. 日志与提醒
# =====================================================================
function Write-Log {
    param(
        [Parameter(Mandatory=$true)][string]$Message,
        [ValidateSet('信息','提醒','警告','错误','成功')][string]$Level = '信息'
    )
    # 日志限流：同一句话 60 秒内最多记一条，之后的重复只在正文里追加累计次数。
    # 合并连续的读取失败提醒，避免日志重复增长。
    $now = Get-Date
    $orig = $Message
    if ($orig -eq $script:LastMsg) {
        $script:RepeatN++
        $quiet = $false
        if ($script:LastMsgAt) {
            $quiet = ((New-TimeSpan -Start $script:LastMsgAt -End $now).TotalSeconds -lt 60)
        }
        if ($quiet) { return }
        $Message = '{0}（同一句提示已重复 {1} 次）' -f $orig, ($script:RepeatN + 1)
    } else {
        $script:RepeatN = 0
    }
    $script:LastMsg = $orig
    $script:LastMsgAt = $now

    $line = '{0} [{1}] {2}' -f $now.ToString('yyyy-MM-dd HH:mm:ss'), $Level, $Message
    $color = switch ($Level) {
        '提醒' { 'Yellow' }
        '警告' { 'DarkYellow' }
        '错误' { 'Red' }
        '成功' { 'Green' }
        default { 'Gray' }
    }
    Write-Host $line -ForegroundColor $color
    try { Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8 } catch { }
}

function Initialize-Notification {
    # 气泡提醒：不会抢焦点，避免打断使用者按住「按住通过」按钮
    try {
        Add-Type -AssemblyName System.Windows.Forms | Out-Null
        Add-Type -AssemblyName System.Drawing | Out-Null
        $script:NotifyIcon = New-Object System.Windows.Forms.NotifyIcon
        $script:NotifyIcon.Icon = [System.Drawing.SystemIcons]::Information
        $script:NotifyIcon.Visible = $true
        $script:NotifyIcon.Text = '砺儒云课堂脚本'
    } catch {
        $script:NotifyIcon = $null
    }
}

function Show-Reminder {
    param([string]$Title, [string]$Text)
    try { [System.Media.SystemSounds]::Exclamation.Play() } catch { }
    if ($script:NotifyIcon) {
        try {
            $script:NotifyIcon.BalloonTipTitle = $Title
            $script:NotifyIcon.BalloonTipText  = $Text
            $script:NotifyIcon.ShowBalloonTip(10000)
        } catch { }
    }
    Write-Host ''
    Write-Host ('*' * 62) -ForegroundColor Yellow
    Write-Host ('  ' + $Title) -ForegroundColor Yellow
    Write-Host ('  ' + $Text) -ForegroundColor Yellow
    Write-Host ('*' * 62) -ForegroundColor Yellow
    Write-Host ''
}

function Close-Notification {
    if ($script:NotifyIcon) {
        try { $script:NotifyIcon.Visible = $false; $script:NotifyIcon.Dispose() } catch { }
        $script:NotifyIcon = $null
    }
}
