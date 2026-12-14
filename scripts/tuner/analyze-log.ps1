<#
.SYNOPSIS
    Analyzes VODKA play*.log files and outputs FPS, frametime, DLSS-FG, and memory health metrics.
#>
param(
    [string]$LogPath = '',
    [switch]$Markdown
)

$ErrorActionPreference = 'Stop'

# Auto-detect latest play*.log if not provided
if (-not $LogPath) {
    $searchDirs = @()
    $cfgCandidates = @(
        (Join-Path $PSScriptRoot 'launcher-config.json'),
        (Join-Path (Split-Path -Parent $PSScriptRoot) 'launcher-config.json'),
        (Join-Path $env:APPDATA 'app.skuza.vodka\launcher-config.json')
    )
    foreach ($launcherCfgPath in ($cfgCandidates | Where-Object { Test-Path $_ })) {
        try {
            $cfg = Get-Content -Raw -Encoding UTF8 $launcherCfgPath | ConvertFrom-Json
            if ($cfg.paths.larpExe) {
                $searchDirs += (Join-Path (Split-Path -Parent $cfg.paths.larpExe) 'logs')
            }
        } catch {}
    }
    $searchDirs += (Join-Path $PSScriptRoot 'logs')
    $searchDirs += (Join-Path (Split-Path -Parent $PSScriptRoot) 'logs')

    $latest = $searchDirs | Where-Object { Test-Path $_ } | ForEach-Object {
        Get-ChildItem -Path $_ -Filter 'play*.log' -File -ErrorAction SilentlyContinue
    } | Sort-Object LastWriteTime -Descending | Select-Object -First 1

    if (-not $latest) {
        throw "No play*.log found. Pass -LogPath <path-to-log>."
    }
    $LogPath = $latest.FullName
}

if (-not (Test-Path $LogPath)) {
    throw "Log file not found: $LogPath"
}

$lines = Get-Content -Path $LogPath | ForEach-Object { $_ -replace '\x1b\[[0-9;]*[a-zA-Z]', '' }

# Timestamps for duration
$firstTs = $null
$lastTs = $null
foreach ($l in $lines) {
    if ($l -match '^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})') {
        if (-not $firstTs) { $firstTs = [datetime]::Parse($matches[1]) }
        $lastTs = [datetime]::Parse($matches[1])
    }
}
$durationStr = 'N/A'
if ($firstTs -and $lastTs) {
    $dur = $lastTs - $firstTs
    $durationStr = "{0:D2}m {1:D2}s" -f [int]$dur.TotalMinutes, $dur.Seconds
}

# Parse FPS & draws
$allFps = New-Object System.Collections.Generic.List[double]
$gameplayFps = New-Object System.Collections.Generic.List[double]
$heavyCityFps = New-Object System.Collections.Generic.List[double]
$medians = New-Object System.Collections.Generic.List[double]
$p95s = New-Object System.Collections.Generic.List[double]
$p99s = New-Object System.Collections.Generic.List[double]

$dlssFgSamples = 0
$dlssFgOk = 0
$fsrFgActive = $false
$xessFgActive = $false
$xessFgFailed = 0
$xessFgLastStats = ''
$streamlineNotSetUp = $false
$lowMemWarns = 0
$streamlineOoo = 0
$droppedPipelines = 0
$unknownSettings = 0
$hitchDts = New-Object System.Collections.Generic.List[double]
$hitchCopyMs = New-Object System.Collections.Generic.List[double]
$dlssFgPauses = @{}
$dlssFgPauseTotal = 0
$maxVramMb = 0
$maxVramLvl = 0
$maxNoRoom = 0
$slOverBudget = 0

foreach ($l in $lines) {
    if ($l -match 'larp_gpu::host:\s+(\d+\.\d+)\s+fps,\s+(\d+\.\d+)\s+ms/frame.*,\s+(\d+)\s+draws/frame;\s+dropped per frame:\s+(\d+)') {
        $f = [double]$matches[1]
        $draws = [int]$matches[3]
        $dropped = [int]$matches[4]
        $allFps.Add($f)
        if ($draws -ge 1500) { $gameplayFps.Add($f) }
        if ($draws -ge 4500) { $heavyCityFps.Add($f) }
        if ($dropped -gt 0)  { $droppedPipelines += $dropped }
    } elseif ($l -match 'times between presents over \d+ frames:.*median (\d+\.\d+), 95th percentile (\d+\.\d+), 99th (\d+\.\d+)') {
        $medians.Add([double]$matches[1])
        $p95s.Add([double]$matches[2])
        $p99s.Add([double]$matches[3])
    } elseif ($l -match 'hitch: frame interval exceeded threshold') {
        if ($l -match 'dt_ms=(\d+\.\d+)') {
            $hitchDts.Add([double]$matches[1])
        } else {
            $hitchDts.Add(0.0)
        }
        if ($l -match 'copies_ms=(\d+\.\d+)') {
            $hitchCopyMs.Add([double]$matches[1])
        }
    } elseif ($l -match 'card_mb=(\d+).*no_room=(\d+).*level=(\d+)') {
        $cm = [int]$matches[1]; $nr = [int]$matches[2]; $lv = [int]$matches[3]
        if ($cm -gt $maxVramMb)  { $maxVramMb = $cm }
        if ($nr -gt $maxNoRoom)  { $maxNoRoom = $nr }
        if ($lv -gt $maxVramLvl) { $maxVramLvl = $lv }
    } elseif ($l -match 'DLSS frame generation: paused for frame') {
        $dlssFgPauseTotal++
        $reason = if ($l -match 'reason="([^"]+)"') { $matches[1] } elseif ($l -match 'reason=([^\s,]+)') { $matches[1] } else { 'unknown' }
        if (-not $dlssFgPauses.ContainsKey($reason)) { $dlssFgPauses[$reason] = 0 }
        $dlssFgPauses[$reason]++
    } elseif ($l -match 'larp_gpu::dlssfg:.*status=0x([0-9a-fA-F]+)') {
        $dlssFgSamples++
        if ($matches[1] -eq '0') { $dlssFgOk++ }
    } elseif ($l -match 'FSR frame generation: on') {
        $fsrFgActive = $true
    } elseif ($l -match 'XeSS frame generation:\s+(?:generating|its swap chain presents)') {
        $xessFgActive = $true
    } elseif ($l -match 'XeSS frame generation:\s+(\d+\.\d+ presents a second,\s+\d+\.\d+ pictures shown.*)') {
        $xessFgActive = $true
        $xessFgLastStats = $matches[1]
    } elseif ($l -match 'XeSS frame generation:\s+generating failed') {
        $xessFgFailed++
    } elseif ($l -match 'Streamline is not set up') {
        $streamlineNotSetUp = $true
    }

    if ($l -match 'manageVRAM.*more than allowed') { $slOverBudget++ }
    if ($l -match 'low Windows memory headroom')   { $lowMemWarns++ }
    if ($l -match 'Out of order frame')            { $streamlineOoo++ }
    if ($l -match 'unknown key `')                 { $unknownSettings++ }
}

function Get-Stats($list) {
    if ($list.Count -eq 0) { return @{ Count = 0; Avg = 0; Min = 0; Max = 0 } }
    $m = $list | Measure-Object -Average -Minimum -Maximum
    return @{
        Count = $m.Count
        Avg   = [math]::Round($m.Average, 1)
        Min   = [math]::Round($m.Minimum, 1)
        Max   = [math]::Round($m.Maximum, 1)
    }
}

$sAll   = Get-Stats $allFps
$sGame  = Get-Stats $gameplayFps
$sHeavy = Get-Stats $heavyCityFps
$sMed   = Get-Stats $medians
$sP95   = Get-Stats $p95s
$sP99   = Get-Stats $p99s
$sHitch = Get-Stats $hitchDts
$sCopy  = Get-Stats $hitchCopyMs

$hitchSummary = if ($sHitch.Count -gt 0) {
    $copyPart = if ($sCopy.Count -gt 0) { ", copies avg $($sCopy.Avg) ms / max $($sCopy.Max) ms" } else { "" }
    "$($sHitch.Count) events (avg $($sHitch.Avg) ms / max $($sHitch.Max) ms$copyPart)"
} else {
    "0 events"
}

$vramSummary = if ($maxVramMb -gt 0) {
    "peak $maxVramMb MB | max pressure lvl=$maxVramLvl | no_room=$maxNoRoom | Streamline over-budget=$slOverBudget"
} else {
    "N/A"
}

$fgPauseSummary = if ($dlssFgPauseTotal -gt 0) {
    $topReasons = ($dlssFgPauses.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 3 | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ', '
    "$dlssFgPauseTotal ($topReasons)"
} else {
    "0"
}

$fgStatus = if ($xessFgActive) {
    $extra = if ($xessFgLastStats) { " ($xessFgLastStats)" } else { "" }
    $failPart = if ($xessFgFailed -gt 0) { " [failed frames: $xessFgFailed]" } else { "" }
    "XeSS FG$extra$failPart"
} elseif ($dlssFgSamples -gt 0) {
    "DLSS FG ($dlssFgOk / $dlssFgSamples healthy samples)"
} elseif ($fsrFgActive) {
    if ($streamlineNotSetUp) { "FSR FG 2x (fallback: Streamline not initialized at startup)" } else { "FSR FG 2x" }
} else {
    "Off / not detected"
}

if ($Markdown) {
    Write-Output "### VODKA Session Report ($(Split-Path -Leaf $LogPath))"
    Write-Output "| Metric | Value |"
    Write-Output "| --- | --- |"
    Write-Output "| Duration | $durationStr |"
    Write-Output "| Native FPS (all, n=$($sAll.Count)) | avg **$($sAll.Avg)** (min $($sAll.Min) / max $($sAll.Max)) |"
    Write-Output "| Native FPS (gameplay >=1500 draws, n=$($sGame.Count)) | avg **$($sGame.Avg)** (~$([math]::Round($sGame.Avg*2,0)) w/ FG 2x) |"
    Write-Output "| Native FPS (heavy city >=4500 draws, n=$($sHeavy.Count)) | avg **$($sHeavy.Avg)** (~$([math]::Round($sHeavy.Avg*2,0)) w/ FG 2x) |"
    Write-Output "| Frametime (avg median / 95th / 99th) | $($sMed.Avg) ms / $($sP95.Avg) ms / $($sP99.Avg) ms |"
    Write-Output "| Frame Generation | $fgStatus |"
    Write-Output "| VRAM health | $vramSummary |"
    Write-Output "| Long-frame hitches (v0.6+) | $hitchSummary |"
    Write-Output "| DLSS FG pauses (v0.6+) | $fgPauseSummary |"
    Write-Output "| Warnings (low RAM / FG OOO / dropped pipelines) | $lowMemWarns / $streamlineOoo / $droppedPipelines |"
} else {
    Write-Host ""
    Write-Host "=== VODKA Log Summary ===" -ForegroundColor Cyan
    Write-Host "  Log file:          $LogPath"
    Write-Host "  Session duration:  $durationStr"
    Write-Host "  Native FPS (all):  avg $($sAll.Avg) fps | min $($sAll.Min) | max $($sAll.Max) (samples: $($sAll.Count))"
    if ($sGame.Count -gt 0) {
        Write-Host "  Gameplay (>=1500 draws): avg $($sGame.Avg) fps (~$([math]::Round($sGame.Avg*2,0)) fps w/ FG 2x, samples: $($sGame.Count))" -ForegroundColor Green
    }
    if ($sHeavy.Count -gt 0) {
        Write-Host "  Heavy city (>=4500 draws): avg $($sHeavy.Avg) fps (~$([math]::Round($sHeavy.Avg*2,0)) fps w/ FG 2x, samples: $($sHeavy.Count))" -ForegroundColor Yellow
    }
    if ($sMed.Count -gt 0) {
        Write-Host "  Frametime avg:     median $($sMed.Avg) ms | 95th $($sP95.Avg) ms | 99th $($sP99.Avg) ms"
    }
    Write-Host "  Frame Generation:  $fgStatus"
    Write-Host "  VRAM health:       $vramSummary"
    Write-Host "  Hitches (v0.6+):   $hitchSummary | DLSS FG pauses: $fgPauseSummary"
    Write-Host "  Health counters:   low-RAM=$lowMemWarns | FG-out-of-order=$streamlineOoo | dropped-pipelines=$droppedPipelines | unknown-ini-keys=$unknownSettings"
}
