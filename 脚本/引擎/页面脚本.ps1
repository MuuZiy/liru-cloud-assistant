# 只在启动时读取页面脚本。保持与原 here-string 相同的尾换行和字面替换语义。
function Read-PageScript([string]$Directory, [string]$Name, [string[]]$Placeholders = @()) {
    $path = Join-Path $Directory $Name
    if (-not [IO.File]::Exists($path)) { throw "找不到页面脚本：$path" }
    $utf8 = [Text.UTF8Encoding]::new($false, $true)
    $text = $utf8.GetString([IO.File]::ReadAllBytes($path)).TrimStart([char]0xFEFF)
    $text = $text -replace '(\r\n|\n|\r)\z', ''
    if ([string]::IsNullOrWhiteSpace($text)) { throw "页面脚本为空：$Name" }

    $actual = @([regex]::Matches($text, '__[A-Z][A-Z0-9_]*__') | ForEach-Object { $_.Value })
    foreach ($token in $Placeholders) {
        if (@($actual -ceq $token).Count -ne 1) { throw "$Name 中 $token 必须出现一次" }
    }
    foreach ($token in $actual) {
        if ($Placeholders -cnotcontains $token) { throw "$Name 含多余占位符 $token" }
    }
    return $text
}

function Import-PageScripts([string]$Directory, [string]$Judge) {
    $getState = Read-PageScript $Directory 'player-state.js' @('__JUDGE__')
    $courseScan = Read-PageScript $Directory 'course-scan.js' @()
    $activityProbe = Read-PageScript $Directory 'activity-probe.js' @('__ITEMS__')
    $batchCompletion = Read-PageScript $Directory 'batch-completion.js' @('__ITEMS__', '__JUDGE__')

    # String.Replace 为字面替换（不受 $1、$&、反斜杠影响），只替换 JUDGE，__ITEMS__ 留给调用方回填
    if ([string]::IsNullOrWhiteSpace($Judge)) { throw '缺少完成条件判断脚本' }
    return @{
        GetState        = $getState.Replace('__JUDGE__', $Judge)
        CourseScan      = $courseScan
        ActivityProbe   = $activityProbe
        BatchCompletion = $batchCompletion.Replace('__JUDGE__', $Judge)
    }
}
