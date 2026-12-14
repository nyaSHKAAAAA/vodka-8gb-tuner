<#
.SYNOPSIS
    VODKA 8 GB VRAM / 16 GB RAM Tuner & Smart Launcher
.DESCRIPTION
    Auto-detects VODKA paths from launcher-config.json (or local folder),
    runs pre-flight RAM/Pagefile/VRAM/runtime checks, applies clean visual
    post-processing overrides, and launches VODKA with logging.
#>
param(
    [ValidateSet('', 'balanced', 'visuals', 'low-ram')]
    [string]$Preset = '',
    [string]$VodkaDir = '',
    [switch]$Intro,
    [switch]$CheckOnly,
    [switch]$ApplySettingsIni,
    [switch]$FreeRam,
    [switch]$NoFreeRam,
    [switch]$NoAnalyze
)

$ErrorActionPreference = 'Stop'
$scriptRoot = $PSScriptRoot

function Write-Section($title) {
    Write-Host ""
    Write-Host "=== $title ===" -ForegroundColor Cyan
}

function Write-Ok($msg)   { Write-Host "  [OK]   $msg" -ForegroundColor Green }
function Write-Warn($msg) { Write-Host "  [WARN] $msg" -ForegroundColor Yellow }
function Write-Err($msg)  { Write-Host "  [ERR]  $msg" -ForegroundColor Red }

# 1. Load presets
$presetsFile = Join-Path $scriptRoot 'presets\presets.json'
if (-not (Test-Path $presetsFile)) {
    throw "Missing presets file: $presetsFile"
}
$configJson = Get-Content -Raw -Encoding UTF8 $presetsFile | ConvertFrom-Json
$presetsData = $configJson.presets
$ramCleanupList = if ($configJson.ramCleanupProcesses) {
    @($configJson.ramCleanupProcesses)
} else {
    @('vivaldi','msedge','msedgewebview2','chrome','firefox','Telegram','Discord','steam','steamwebhelper','DS4Windows','opencode-cli','Antigravity IDE','agy','NVIDIA Overlay')
}

function Invoke-RamCleanup {
    param([string[]]$ProcessNames)

    Write-Section "Free RAM Cleanup (keeping VPN / Bluetooth / Audio)"
    $osBefore = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
    $freeBeforeMb = if ($osBefore) { [math]::Round($osBefore.FreePhysicalMemory / 1024) } else { 0 }
    $totalMb = if ($osBefore) { [math]::Round($osBefore.TotalVisibleMemorySize / 1024) } else { 0 }
    if ($osBefore) {
        Write-Host ("  BEFORE: Used {0} MB / {1} MB (Free: {2} MB)" -f ($totalMb - $freeBeforeMb), $totalMb, $freeBeforeMb) -ForegroundColor DarkGray
    }

    $closed = New-Object System.Collections.Generic.List[string]
    foreach ($name in $ProcessNames) {
        $procs = Get-Process -Name $name -ErrorAction SilentlyContinue
        if ($procs) {
            Stop-Process -Name $name -Force -ErrorAction SilentlyContinue
            $closed.Add($name)
        }
    }

    if ($closed.Count -gt 0) {
        Start-Sleep -Seconds 2
        Write-Ok ("Closed: " + ($closed -join ', '))
    } else {
        Write-Ok "No listed background apps were running"
    }

    $osAfter = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
    if ($osAfter) {
        $freeAfterMb = [math]::Round($osAfter.FreePhysicalMemory / 1024)
        $gainedMb = $freeAfterMb - $freeBeforeMb
        $sign = if ($gainedMb -ge 0) { "+$gainedMb" } else { "$gainedMb" }
        Write-Ok ("AFTER : Used {0} MB / {1} MB (Free: {2} MB, {3} MB)" -f ($totalMb - $freeAfterMb), $totalMb, $freeAfterMb, $sign)
    }
}

# 2. Auto-detect VODKA paths (supports portable v0.6.2+ installs and AppData)
$cfgCandidates = @()
if ($VodkaDir) { $cfgCandidates += (Join-Path $VodkaDir 'launcher-config.json') }
$cfgCandidates += (Join-Path $scriptRoot 'launcher-config.json')
$cfgCandidates += (Join-Path (Split-Path -Parent $scriptRoot) 'launcher-config.json')
$cfgCandidates += (Join-Path $env:APPDATA 'app.skuza.vodka\launcher-config.json')
$launcherCfgPath = $cfgCandidates | Where-Object { Test-Path $_ } | Select-Object -First 1

$gameDir = $null
$dataDir = $null
$cacheDir = $null
$vodkaExe = $null

if ($launcherCfgPath) {
    try {
        $cfg = Get-Content -Raw -Encoding UTF8 $launcherCfgPath | ConvertFrom-Json
        if ($cfg.paths.gameDir)  { $gameDir  = $cfg.paths.gameDir }
        if ($cfg.paths.dataDir)  { $dataDir  = $cfg.paths.dataDir }
        if ($cfg.paths.cacheDir) { $cacheDir = $cfg.paths.cacheDir }
        if ($cfg.paths.larpExe -and (Test-Path $cfg.paths.larpExe)) {
            $vodkaExe = $cfg.paths.larpExe
            if (-not $VodkaDir) { $VodkaDir = Split-Path -Parent $vodkaExe }
        }
    } catch {
        Write-Warn "Failed to parse launcher-config.json: $($_.Exception.Message)"
    }
}

if (-not $VodkaDir) {
    if (Test-Path (Join-Path $scriptRoot 'vodka.exe')) {
        $VodkaDir = $scriptRoot
    } elseif (Test-Path (Join-Path (Split-Path -Parent $scriptRoot) 'vodka.exe')) {
        $VodkaDir = Split-Path -Parent $scriptRoot
    }
}

if ($VodkaDir -and -not $vodkaExe) {
    $candidate = Join-Path $VodkaDir 'vodka.exe'
    if (Test-Path $candidate) { $vodkaExe = $candidate }
}

if (-not $gameDir -and $VodkaDir) {
    $gdFile = Join-Path $VodkaDir 'game-dir.txt'
    if (Test-Path $gdFile) {
        $gameDir = (Get-Content $gdFile -TotalCount 1).Trim()
    }
}

if (-not $dataDir -and $VodkaDir)  { $dataDir  = Join-Path $VodkaDir 'data' }
if (-not $cacheDir)                { $cacheDir = Join-Path $env:LOCALAPPDATA 'larp\cache' }

# 3. Pre-flight diagnostics
Write-Section "Pre-Flight Check (8 GB VRAM / 16 GB RAM)"

# RAM check
$os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
if ($os) {
    $totalRamGb = [math]::Round($os.TotalVisibleMemorySize / 1MB, 1)
    $freeRamGb  = [math]::Round($os.FreePhysicalMemory / 1MB, 1)
    if ($freeRamGb -ge 7.0) {
        Write-Ok "RAM: $freeRamGb GB free / $totalRamGb GB total"
    } else {
        Write-Warn "RAM: only $freeRamGb GB free / $totalRamGb GB total (close browsers/heavy apps or use 'low-ram' preset)"
    }
}

# Pagefile check
$pf = Get-CimInstance Win32_PageFileUsage -ErrorAction SilentlyContinue
if ($pf) {
    $totalPfGb = [math]::Round(($pf | Measure-Object -Property AllocatedBaseSize -Sum).Sum / 1024, 1)
    if ($totalPfGb -ge 16.0) {
        Write-Ok "Pagefile: $totalPfGb GB allocated"
    } else {
        Write-Warn "Pagefile: $totalPfGb GB allocated (16-32 GB recommended on 16 GB RAM systems)"
    }
} else {
    Write-Warn "Pagefile: could not query allocated size (ensure system-managed or 16+ GB pagefile)"
}

# GPU check
$gpus = Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue | Where-Object { $_.Name -notmatch 'Microsoft Basic' }
foreach ($g in $gpus) {
    Write-Ok "GPU: $($g.Name) (Driver: $($g.DriverVersion))"
}

# DS4Windows conflict check
if (Get-Process -Name 'DS4Windows' -ErrorAction SilentlyContinue) {
    Write-Warn "DS4Windows is running - close it for native DualSense/DualShock 4 HID support"
} else {
    Write-Ok "No DS4Windows conflict detected"
}

# Paths & runtimes check
if ($vodkaExe -and (Test-Path $vodkaExe)) {
    Write-Ok "VODKA executable: $vodkaExe"
} else {
    Write-Err "vodka.exe not found. Pass -VodkaDir <path> or place this folder inside VODKA."
}

$titleExe = $null
if ($gameDir) {
    $titleExe = Join-Path $gameDir 'game_scarlett_master.exe'
    if (Test-Path $titleExe) {
        Write-Ok "Game directory: $gameDir"
    } else {
        Write-Err "game_scarlett_master.exe not found in $gameDir"
    }
} else {
    Write-Err "Game directory not detected (no launcher-config.json or game-dir.txt)"
}

if ($VodkaDir) {
    $dlssDll = Join-Path $VodkaDir 'dlss\nvngx_dlss.dll'
    $mfgDll  = Join-Path $VodkaDir 'mfg\MFGUnlocker.dll'
    $slDll   = Join-Path $VodkaDir 'streamline\sl.dlss_g.dll'
    $xessDll = Join-Path $VodkaDir 'xess\libxess.dll'
    $xefgDll = Join-Path $VodkaDir 'xess\libxess_fg.dll'
    $xellDll = Join-Path $VodkaDir 'xess\libxell.dll'
    $shaderDir = Join-Path $VodkaDir 'shader-replace'
    if (Test-Path $dlssDll) { Write-Ok "DLSS runtime found" } else { Write-Warn "Missing dlss\nvngx_dlss.dll" }
    if (Test-Path $mfgDll)  { Write-Ok "MFGUnlocker found" }  else { Write-Warn "Missing mfg\MFGUnlocker.dll" }
    if (Test-Path $slDll)   { Write-Ok "Streamline DLSS-G found" } else { Write-Warn "Missing streamline\sl.dlss_g.dll" }
    if ((Test-Path $xefgDll) -and (Test-Path $xellDll)) {
        Write-Ok "Intel XeSS + XeSS-FG runtime found"
    } elseif (Test-Path $xessDll) {
        Write-Ok "Intel XeSS upscaler runtime found"
    }
    if (Test-Path $shaderDir) { Write-Ok "shader-replace folder found" } else { Write-Warn "Missing shader-replace folder beside vodka.exe" }
}

# settings.ini health check
$settingsIni = $null
if ($dataDir) {
    $candidateIni = Join-Path $dataDir '7952987A\settings.ini'
    if (Test-Path $candidateIni) {
        $settingsIni = $candidateIni
        $iniText = Get-Content $settingsIni -Raw
        if ($iniText -match 'texture_level_bias') {
            Write-Warn "settings.ini contains deprecated key 'texture_level_bias' (harmless, ignored by VODKA)"
        } else {
            Write-Ok "settings.ini found: $settingsIni"
        }
    }
}

if ($CheckOnly) {
    Write-Section "CheckOnly complete"
    exit 0
}

if (-not $vodkaExe -or -not $titleExe -or -not (Test-Path $titleExe)) {
    throw "Cannot launch: missing vodka.exe or game_scarlett_master.exe."
}

# 3.5 Optional RAM cleanup before launch
$doFreeRam = $false
if ($FreeRam) {
    $doFreeRam = $true
} elseif (-not $NoFreeRam -and -not $Preset) {
    Write-Host ""
    $ans = Read-Host "Free RAM before launch? Closes browsers/Discord/Telegram/Steam/DS4Windows/etc. [Y/n] (default: Y)"
    if ($ans -notmatch '^[nN]') {
        $doFreeRam = $true
    }
}
if ($doFreeRam) {
    Invoke-RamCleanup -ProcessNames $ramCleanupList
}

# 4. Choose preset if not specified
if (-not $Preset) {
    Write-Section "Select Preset"
    Write-Host "  [1] balanced  - $($presetsData.balanced.label)"
    Write-Host "                  $($presetsData.balanced.description)" -ForegroundColor DarkGray
    Write-Host "  [2] visuals   - $($presetsData.visuals.label)"
    Write-Host "                  $($presetsData.visuals.description)" -ForegroundColor DarkGray
    Write-Host "  [3] low-ram   - $($presetsData.'low-ram'.label)"
    Write-Host "                  $($presetsData.'low-ram'.description)" -ForegroundColor DarkGray
    Write-Host ""
    $choice = Read-Host "Choose preset [1/2/3] (default: 1)"
    switch ($choice) {
        '2' { $Preset = 'visuals' }
        '3' { $Preset = 'low-ram' }
        default { $Preset = 'balanced' }
    }
}

$pCfg = $presetsData.$Preset

# 5. Optionally update settings.ini to match preset
if ($ApplySettingsIni -and $settingsIni) {
    $backup = "$settingsIni.bak"
    if (-not (Test-Path $backup)) { Copy-Item $settingsIni $backup }
    $content = Get-Content $settingsIni
    $updated = $content | ForEach-Object {
        if ($_ -match '^\s*upscaler_mode\s*=') { "upscaler_mode = $($pCfg.upscalerMode)" }
        elseif ($_ -match '^\s*shadow_particle_shadows\s*=') { "shadow_particle_shadows = $($pCfg.shadowParticleShadows)" }
        elseif ($_ -match '^\s*motion_blur\s*=') { "motion_blur = off" }
        elseif ($_ -match '^\s*depth_of_field\s*=') { "depth_of_field = off" }
        else { $_ }
    }
    Set-Content -Path $settingsIni -Value $updated -Encoding UTF8
    Write-Ok "Updated settings.ini for preset '$Preset' (backup: $backup)"
}

# 6. Configure environment & launch
Get-ChildItem env:LARP_* -ErrorAction SilentlyContinue | ForEach-Object { Remove-Item "env:$($_.Name)" }
$env:LARP_CACHE_DIR = $cacheDir
$env:LARP_DATA_DIR = $dataDir
$env:LARP_DLSS_PATH = Join-Path $VodkaDir 'dlss'
$env:LARP_STREAMLINE_DIR = Join-Path $VodkaDir 'streamline'
$mfgPath = Join-Path $VodkaDir 'mfg\MFGUnlocker.dll'
if (Test-Path $mfgPath) { $env:LARP_MFG_UNLOCKER = $mfgPath }
$env:LARP_FSR_PATH = Join-Path $VodkaDir 'fsr'
$xessDir = Join-Path $VodkaDir 'xess'
if (Test-Path $xessDir) { $env:LARP_XESS_PATH = $xessDir }
$env:LARP_RESOLUTION = $pCfg.resolution
$env:LARP_FRAME_RATE = "$($pCfg.frameRate)"
$env:LARP_DLSS_PRESET = $pCfg.dlssPreset
$env:LARP_PRELOAD_THREADS = "$($pCfg.preloadThreads)"
$env:LARP_DSTORAGE_WORKERS = "$($pCfg.dstorageWorkers)"
$env:LARP_RT_FAST_TRACE = "$($pCfg.rtFastTrace)"
if ($null -ne $pCfg.inWorldPipelineWorkers) {
    $env:LARP_IN_WORLD_PIPELINE_WORKERS = "$($pCfg.inWorldPipelineWorkers)"
}
if ($null -ne $pCfg.hostRamFloorMb) {
    $env:LARP_HOST_RAM_FLOOR_MB = "$($pCfg.hostRamFloorMb)"
}
if ($null -ne $pCfg.dlssKeepSr) {
    $env:LARP_DLSS_KEEP_SR = "$($pCfg.dlssKeepSr)"
}
if ($null -ne $pCfg.rrPrewarmSr) {
    $env:LARP_RR_PREWARM_SR = "$($pCfg.rrPrewarmSr)"
}
if ($pCfg.pipelineBanner) {
    $env:LARP_PIPELINE_BANNER = "$($pCfg.pipelineBanner)"
}
if ($null -ne $pCfg.recordPriority) {
    $env:LARP_RECORD_PRIORITY = "$($pCfg.recordPriority)"
}
if ($null -ne $pCfg.textureAtCache) {
    $env:LARP_TEXTURE_AT_CACHE = "$($pCfg.textureAtCache)"
}
if ($null -ne $pCfg.copySlab) {
    $env:LARP_COPY_SLAB = "$($pCfg.copySlab)"
}
if ($null -ne $pCfg.sunTilePack) {
    $env:LARP_SUN_TILE_PACK = "$($pCfg.sunTilePack)"
}
$env:LARP_TRAINER = '1'
if (-not (Get-Process -Name 'DS4Windows' -ErrorAction SilentlyContinue)) {
    $env:LARP_DUALSENSE = '1'
}

if ($pCfg.cleanPostProcessing) {
    $env:LARP_DEPTH_OF_FIELD = '0'
    $env:LARP_VIGNETTE = '0'
    $env:LARP_AIM_VIGNETTE = '0'
    $env:LARP_DARK_EDGES = '0'
    $env:LARP_HEAT_HAZE = '0'
}

$logsDir = Join-Path $VodkaDir 'logs'
New-Item -ItemType Directory -Force $cacheDir, $dataDir, $logsDir | Out-Null
$logFile = Join-Path $logsDir "play-$Preset.log"

$argsList = @(
    'run', "`"$titleExe`"",
    '--execute',
    '--console', $pCfg.console,
    '--stream-budget', "$($pCfg.streamBudget)",
    '--card-budget', "$($pCfg.cardBudget)",
    '--'
)
if (-not $Intro) { $argsList += '-skipToIIS' }

Write-Section "Launching VODKA [$Preset]"
Write-Host "  Console: $($pCfg.console) | Res: $($pCfg.resolution) | DLSS Preset $($pCfg.dlssPreset) | RT_FAST_TRACE=$($pCfg.rtFastTrace)"
Write-Host "  Budgets: stream=$($pCfg.streamBudget) MB, card=$($pCfg.cardBudget) MB | in-world workers=$($pCfg.inWorldPipelineWorkers) | DLSS_KEEP_SR=$($pCfg.dlssKeepSr)"
if ($null -ne $pCfg.recordPriority -or $null -ne $pCfg.textureAtCache) {
    Write-Host "  v0.7.1:  RECORD_PRIORITY=$($pCfg.recordPriority) | TEXTURE_AT_CACHE=$($pCfg.textureAtCache)"
}
Write-Host "  Log:     $logFile"

Set-Location $VodkaDir
$proc = Start-Process -FilePath $vodkaExe -ArgumentList $argsList -NoNewWindow -PassThru `
    -RedirectStandardOutput $logFile -RedirectStandardError "$logFile.err"
$null = $proc.Handle
$proc.WaitForExit()

if (Test-Path "$logFile.err") {
    Get-Content "$logFile.err" | Add-Content $logFile
    Remove-Item -LiteralPath "$logFile.err"
}

Write-Host "VODKA exited with code $($proc.ExitCode)" -ForegroundColor Cyan

if (-not $NoAnalyze) {
    $analyzer = Join-Path $scriptRoot 'analyze-log.ps1'
    if (Test-Path $analyzer) {
        & $analyzer -LogPath $logFile
    }
}

exit $proc.ExitCode

