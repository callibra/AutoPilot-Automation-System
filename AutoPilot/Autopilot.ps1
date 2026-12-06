# ============================================================
# 🔐 AutoPilot SECURITY DESIGN Script
# ============================================================
# • Commands accepted ONLY from OwnerId
# • Private chats only (non-private blocked)
# • Unauthorized access is logged (AUDIT)
# • Security alerts enabled with rate-limit
# • Y/N confirmations are case-sensitive
# • Protected against brute-force & injection
# ------------------------------------------------------------
# Status: PRODUCTION-READY
# ============================================================

Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force

# 🌐 NETWORK HARDENING (prevents hang after internet drop)
# Timeout (sec) for every Telegram HTTP request. Without it a half-open connection blocks the whole script.
$global:TgTimeoutSec = 15
try {
    [System.Net.ServicePointManager]::SetTcpKeepAlive($true, 15000, 5000)   # detect dead TCP connections
    [System.Net.ServicePointManager]::MaxServicePointIdleTime = 10000
    [System.Net.ServicePointManager]::DnsRefreshTimeout = 10000
    [System.Net.ServicePointManager]::FindServicePoint("https://api.telegram.org").ConnectionLeaseTimeout = 30000  # recycle connection every 30s
} catch {}
$global:TgBlockedUntil = [datetime]::MinValue   # backoff after failed getUpdates
$global:TgWasDown = $false

# 🔧 Disable QuickEdit (prevents terminal freeze on mouse click)
Add-Type @"
using System;
using System.Runtime.InteropServices;
public class ConsoleMode {
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern IntPtr GetStdHandle(int nStdHandle);
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool GetConsoleMode(IntPtr hConsoleHandle, out int lpMode);
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool SetConsoleMode(IntPtr hConsoleHandle, int dwMode);
}
"@

$STD_INPUT_HANDLE      = -10
$ENABLE_QUICK_EDIT     = 0x0040
$ENABLE_EXTENDED_FLAGS = 0x0080
$hConsole = [ConsoleMode]::GetStdHandle($STD_INPUT_HANDLE)
[int]$mode = 0
[ConsoleMode]::GetConsoleMode($hConsole, [ref]$mode) | Out-Null
$newMode = ($mode -band (-bnot $ENABLE_QUICK_EDIT)) -bor $ENABLE_EXTENDED_FLAGS
[ConsoleMode]::SetConsoleMode($hConsole, $newMode) | Out-Null

# --- Admin authorization ---
If (-NOT ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole] "Administrator")) {
    Write-Warning "🔰 AutoPilot must be run as 🛡️ Administrator!"
    if (-not $Silent) { Pause }
    Exit
}

# ================= INIT UI STATE (START OF RUN) =================
$statePath = "$PSScriptRoot\JSON\autopilot_state.json"
try {
    if (Test-Path $statePath) {
        Remove-Item $statePath -Force -ErrorAction SilentlyContinue
		Start-Sleep -Milliseconds 50  # 🛡️ 
    }
$global:runStatus = "Initializing"
$global:finishReason = $null
$global:skippedDay = $null
@{
    runId          = $global:runId
    status         = $global:runStatus
    reason         = "Starting"
    cycle          = 0
    totalCompleted = 0
    total          = if ($maxRuns -eq 0) { "LOOP" } else { $maxRuns }
    skippedDay     = $null
    timestamp      = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    } | ConvertTo-Json -Depth 5 | Set-Content $statePath -Encoding UTF8
}
catch {
    Write-Host "UI State reset failed: $_" -ForegroundColor Yellow
}
# ===============================================================

# --- App ROOT ---
$AppRoot = $PSScriptRoot

# ================= JSON LOADER =================
$settingsPath = Join-Path -Path $PSScriptRoot -ChildPath "JSON\settings.json"
$settingsScriptPath = Join-Path -Path $PSScriptRoot -ChildPath "JSON\settings_scripts.json"
# Проверка за settings.json
if (-not (Test-Path $settingsPath)) {
    Write-Host "📝 Config file does not exist in $settingsPath - ⚠️ AutoPilot ⛔ STOP Running!" -ForegroundColor Red
	Start-Sleep -Seconds 35
    exit
}
# Проверка за settings_script.json
if (-not (Test-Path $settingsScriptPath)) {
    Write-Host "📝 Config file does not exist in $settingsScriptPath - ⚠️ AutoPilot ⛔ STOP Running!" -ForegroundColor Red
	Start-Sleep -Seconds 35
    exit
}
try {
    $config = Get-Content $settingsPath -Raw | ConvertFrom-Json
    $configScript = Get-Content $settingsScriptPath -Raw | ConvertFrom-Json
} catch {
    Write-Warning "⚠️ Error Loading settings.json or settings_scripts.json: $_"
	Write-Host ""
	Write-Host " - ⚠️ AutoPilot ⛔ STOP Running!" -ForegroundColor Red
	Start-Sleep -Seconds 35
    exit
}

# ===================== Scripts Fixed Commands In/Out LOOP (ON/OFF) =====================
if ($null -ne $config.FIXED_NO_BLOCK_CYCLE) {
    $fixedNoBlockCycle = [bool]$config.FIXED_NO_BLOCK_CYCLE
}
else {
    $fixedNoBlockCycle = $false
}

# ================= HELPER FUNCTIONS =================
function Get-IntConfigValue([PSCustomObject]$cfg, [string]$name, [int]$default) {
    if ($cfg.PSObject.Properties.Name -contains $name -and [int]::TryParse($cfg.$name,[ref]$null)) {
        return [int]$cfg.$name
    }
    return $default
}

function Get-BoolConfigValue([PSCustomObject]$cfg, [string]$name, [bool]$default) {
    if ($cfg.PSObject.Properties.Name -contains $name) {
        return [bool]$cfg.$name
    }
    return $default
}

function Validate-TelegramBotConfig(
    [string]$botName,
    [string]$token,
    [string]$chatId,
    [array]$ownerIds,
    [string]$url = $null
) {
    $errors = @()
    if (-not $token -or $token.Length -lt 10) { $errors += "$botName Token is not valid" }
    if (-not ($chatId -match '^-?\d+$')) { $errors += "$botName CHAT_ID not a valid number" }
    if (-not $ownerIds -or $ownerIds.Count -eq 0) {
        $errors += "$botName OWNER_IDS not set"
    } else {
        foreach ($id in $ownerIds) {
            if (-not ($id -match '^\d+$')) { $errors += "$botName OWNER_IDS contains an invalid ID: $id" }
        }
    }
    if ($url -and -not ($url -match '^https?://[^\s/$.?#].[^\s]*$')) {
        $errors += "$botName URL not a valid"
    }
    return $errors
}

# ================= LOAD MAIN CONFIG =================
$TempCheckInterval = Get-IntConfigValue $config "TEMP_CHECK_INTERVAL" 300
$AutoStartMonitoring = Get-BoolConfigValue $config "AUTO_START_MONITORING" $false
$TrafficMonitorAutoStart = Get-BoolConfigValue $config "TRAFFIC_MONITOR_AUTO_START" $false

$allowedDays = if ($config.PSObject.Properties.Name -contains "ALLOWED_DAYS" -and $config.ALLOWED_DAYS) {
    $config.ALLOWED_DAYS
} else { @("Monday","Tuesday","Wednesday","Thursday","Friday","Saturday","Sunday") }

$maxRuns = Get-IntConfigValue $config "MAX_RUNS" 1
$cpuLimit = Get-IntConfigValue $config "CPU_LIMIT" 50
$cpuTempCriticalLimit = Get-IntConfigValue $config "CPU_TEMP_CRITICAL_LIMIT" 60
$diskLimit = Get-IntConfigValue $config "DISK_LIMIT" 45
$diskTempCriticalLimit = Get-IntConfigValue $config "DISK_TEMP_CRITICAL_LIMIT" 52
$mbLimit = Get-IntConfigValue $config "MB_LIMIT" 45
$mbTempCriticalLimit = Get-IntConfigValue $config "MB_TEMP_CRITICAL_LIMIT" 50
$gpuLimit = Get-IntConfigValue $config "GPU_LIMIT" 50
$gpuTempCriticalLimit = Get-IntConfigValue $config "GPU_TEMP_CRITICAL_LIMIT" 70
$ramUsageAlarmLimit = Get-IntConfigValue $config "RAM_USAGE_ALARM_LIMIT" 60
$ramUsageCriticalLimit = Get-IntConfigValue $config "RAM_USAGE_CRITICAL_LIMIT" 88
$cpuLoadAlarmLimit = Get-IntConfigValue $config "CPU_LOAD_ALARM_LIMIT" 88
$cpuLoadCriticalLimit = Get-IntConfigValue $config "CPU_LOAD_CRITICAL_LIMIT" 101

# ================= Command Toggle Flags =================
$enableRestart = Get-BoolConfigValue $config "ENABLE_RESTART" $false
$enableShutdown = Get-BoolConfigValue $config "ENABLE_SHUTDOWN" $false

function Set-CommandState([string]$command, [bool]$enable) {
    if ($enable) {
        return $command -replace '^\s*#\s*',''  # uncomment
    } else {
        if ($command -notmatch '^\s*#') {
            return "# $command"                  # comment
        } else {
            return $command
        }
    }
}

$restartCmd  = Set-CommandState "Restart-Computer -Force" $enableRestart
$shutdownCmd = Set-CommandState "Stop-Computer -Force" $enableShutdown

# ================= Toggle Flags =================
$AutoPilotTelegramEnabled = Get-BoolConfigValue $config "AUTOPILOT_TELEGRAM_ENABLED" $false
$MediaTelegramEnabled     = Get-BoolConfigValue $config "MEDIA_TELEGRAM_ENABLED" $false

# ================= AutoPilot Telegram Bot =================
if ($AutoPilotTelegramEnabled) {
    $telegramBotToken = $config.TELEGRAM_BOT_TOKEN
    $telegramChatId   = $config.TELEGRAM_CHAT_ID
    $OwnerId          = $config.OWNER_ID
    $autoPilotUrl     = $config.AUTOPILOT_URL  

    if (-not $autoPilotUrl -or $autoPilotUrl.Trim() -eq "") {
        Write-Host "🔰 AUTOPILOT_URL missing in AutoPilot Settings (Empty)!" -ForegroundColor Yellow
        Start-Sleep -Seconds 3
    }
    $errors = Validate-TelegramBotConfig "AutoPilot" $telegramBotToken $telegramChatId @($OwnerId) $autoPilotUrl
    if ($errors.Count -gt 0) {
        Write-Host "⚠️ WARNING: AutoPilot Telegram Bot is ✅ ENABLED, but the configuration is ⛔ invalid!" -ForegroundColor Red
        $errors | ForEach-Object { Write-Host " - $_" -ForegroundColor Red }
        Write-Host "👉 Check the 🔰 AutoPilot Bot settings in AutoPilot Settings." -ForegroundColor DarkCyan
        Write-Host ""
	    Write-Host " - ⚠️ AutoPilot ⛔ STOP Running!" -ForegroundColor Red
		Start-Sleep -Seconds 35
        exit
    }
    $OwnerId = [long]$OwnerId
    Write-Host "🔰 AutoPilot Telegram Bot is ✅ ENABLED and properly configured." -ForegroundColor Green
} else {
    Write-Host "🔰 AutoPilot Telegram Bot is ⛔ DISABLED, skipping." -ForegroundColor DarkYellow
	Start-Sleep -Seconds 3
}

$global:MediaTelegramDisabledLogged = $false

function Is-MediaTelegramOperational {
    # Returns $true only if enabled AND properly configured
    return $MediaTelegramEnabled -and ($MediaTelegramConfigValid -eq $true)
}

# ================= Media Telegram Bot =================
if ($MediaTelegramEnabled) {
    $MediaFolderUrl = $config.MEDIA_FOLDER_URL
    $BotToken       = $config.BOT_TOKEN
    $ChatId         = $config.CHAT_ID
    $OwnerIds       = $config.OWNER_IDS

    $errors = Validate-TelegramBotConfig "Media" $BotToken $ChatId $OwnerIds $MediaFolderUrl
    if ($errors.Count -gt 0) {
        Write-Host "⚠️ WARNING: Media Telegram Bot is ✅ ENABLED, but the configuration is ⛔ invalid!" -ForegroundColor Yellow
        $errors | ForEach-Object { Write-Host " - $_" -ForegroundColor Yellow }
        Write-Host "👉 Check the 📁 Media Bot settings in AutoPilot Settings." -ForegroundColor DarkCyan
		$MediaTelegramConfigValid = $false
        Start-Sleep -Seconds 5
    } else {
        Write-Host "📁 Media Telegram Bot is ✅ ENABLED and properly configured." -ForegroundColor Green
		$MediaTelegramConfigValid = $true
        Start-Sleep -Seconds 3
    }
} else {
    Write-Host "📁 Media Telegram Bot is ⛔ DISABLED, skipping." -ForegroundColor DarkYellow
	$MediaTelegramConfigValid = $false
	Start-Sleep -Seconds 3
}
# ================= END CONFIG LOADING =================

# Global variables
$global:scriptStopped = $false
$global:scriptPaused = $false
$global:confirmationRequests = @{}
$lastUpdateId = 0

# --- Anti-spam alarm rate-limit 
if (-not $global:LastAuditAlert) { $global:LastAuditAlert = @{} }

# --- GLOBAL VARIABLES ---
$Global:WorkerPath = "$PSScriptRoot\SystemMonitorWorker.ps1"
$Global:pauseFlagPath = "$PSScriptRoot\Autopilot_Data\pause.flag"

# --- Command Execution ---
$global:commandsExecuted = @{}

# --- Modular Scripts ---
. "$PSScriptRoot\Graphs.ps1"
. "$PSScriptRoot\Media.ps1"
. "$PSScriptRoot\NetTrafficTable.ps1"
. "$PSScriptRoot\System.ps1"
. "$PSScriptRoot\Vlc.ps1"

# 🟩 INICIJALIZACIJA NA LOGOVI ZA AUTOPILOT Main ***
$Global:logDate = Get-Date -Format 'yyyy-MM-dd'
$Global:logFolder = "$PSScriptRoot\Autopilot_Data\Autopilot_Logs"
if (-not (Test-Path $Global:logFolder)) {
    New-Item -Path $Global:logFolder -ItemType Directory | Out-Null
}
# 📄 Дневен лог фајл za AUTOPILOT
$Global:logPath = "$Global:logFolder\autopilot_$Global:logDate.txt"

# 🟩 INICIJALIZACIJA NA LOGOVI ZA MONITORING Function ***
$Global:monitoringDate = Get-Date -Format 'yyyy-MM-dd'
$Global:monitoringLogsFolder = "$PSScriptRoot\Autopilot_Data\Monitoring_Logs"
if (-not (Test-Path $Global:monitoringLogsFolder)) {
    New-Item -Path $Global:monitoringLogsFolder -ItemType Directory | Out-Null
}
# 📄 Дневен лог фајл za MONITORING
$Global:LogFile = "$Global:monitoringLogsFolder\monitoring_$Global:monitoringDate.txt"

# 🟩 INICIJALIZACIJA NA LOGOVI ZA DATA Function ***
$Global:dataDate = Get-Date -Format 'yyyy-MM-dd'
$Global:dataLogFolder = "$PSScriptRoot\Autopilot_Data\DataFolder_Logs"
if (-not (Test-Path $Global:dataLogFolder)) { 
    New-Item -Path $Global:dataLogFolder -ItemType Directory | Out-Null 
}
# 📄 Дневен лог фајл za DATA
$Global:dataLogFile = "$Global:dataLogFolder\audit_$Global:dataDate.txt"

# 🟩 INICIJALIZACIJA NA LOGOVI ZA UPDATER ***
$Global:updaterLogsFolder = "$PSScriptRoot\AutoPilot_Data\Update_Logs"
if (-not (Test-Path $Global:updaterLogsFolder)) {
    New-Item -Path $Global:updaterLogsFolder -ItemType Directory | Out-Null
}
# 📄 Лог фајл за UPDATER (фиксно име)
$Global:updaterLogFile = "$Global:updaterLogsFolder\Updater.log"

# 🟩 INICIJALIZACIJA NA LOGOVI ZA PROCESS MANAGER ***
$Global:processManagerDate = Get-Date -Format 'yyyy-MM-dd'
$Global:processManagerLogsFolder = "$PSScriptRoot\Autopilot_Data\Process_Logs"
if (-not (Test-Path -LiteralPath $Global:processManagerLogsFolder)) {
    New-Item -Path $Global:processManagerLogsFolder -ItemType Directory -Force | Out-Null
}
# 📄 Дневен audit log фајл za PROCESS MANAGER
$Global:processManagerLogFile = "$Global:processManagerLogsFolder\ProcessLog_$Global:processManagerDate.log"
# 🔧 Патека за постојниот Process Manager audit систем
$script:ProcessLogDirectory = $Global:processManagerLogsFolder

# --- Avtomatski komandi ---
function Load-AutoCommandsFromJson {
    param (
        [string]$JsonPath = "$PSScriptRoot\JSON\commands_edit.json"
    )
    if (-not (Test-Path $JsonPath)) {
        Write-Host " 📝 JSON file for AutoCommands ⛔ not found: $JsonPath" -ForegroundColor Yellow
        Write-Host ""
	    Write-Host " - ⚠️ AutoPilot ⛔ STOP Running!" -ForegroundColor Red
		Start-Sleep -Seconds 35
        exit
    } else {
        try {
            $jsonContent = Get-Content -Path $JsonPath -Raw | ConvertFrom-Json
            if (-not $jsonContent.AutoCommands -or $jsonContent.AutoCommands.PSObject.Properties.Count -eq 0) {
                Write-Host " 📝 JSON file is empty or contains no AutoCommands: $JsonPath" -ForegroundColor Cyan
                Write-Host ""
				Write-Host " - ⚠️ AutoPilot ⛔ STOP Running!" -ForegroundColor Red
				Start-Sleep -Seconds 8
            }
        } catch {
            Write-Host " ⚠️ Error reading 📝 JSON file: $JsonPath" -ForegroundColor Red
            Write-Host ""
			Write-Host " - ⚠️ AutoPilot ⛔ STOP Running!" -ForegroundColor Red
			Start-Sleep -Seconds 35
			exit
        }
    }
    $global:AutoCommands = @{ }
    foreach ($key in $jsonContent.AutoCommands.PSObject.Properties.Name) {
        $command = $jsonContent.AutoCommands.$key
        $timesArray = @($command.Times)
        $repeatArray = @($command.RepeatIntervalMinutes)
        # ---------- LOGIKA ZA Day ----------
        $dayArray = @()
		if ($command.PSObject.Properties.Name -contains "Day" -and
			$command.Day -and
			$command.Day.Count -gt 0) {
			$rawDays = @($command.Day)
			for ($i = 0; $i -lt $command.Day.Count; $i++) {
				if (-not [string]::IsNullOrWhiteSpace($command.Day[$i])) {
					# Formatiraj datum da se osiguraju 2 cifri za mesec i dan
					$parts = $command.Day[$i] -split "-"
					$year = $parts[0]
					$month = "{0:D2}" -f [int]$parts[1]
					$day = "{0:D2}" -f [int]$parts[2]
					$dayArray += "$year-$month-$day"
				}
				else {
					# 🔥 НОВО: зачувај позиција (ИСТО како Scripts loader)
					$dayArray += ""
				}
			}
		}
        # ---------- Dodavanje u AutoCommands ----------
        $global:AutoCommands[$key] = @{
            Cmd = $command.Cmd
            Times = $timesArray
            RepeatIntervalMinutes = $repeatArray
            Type = $command.Type
			Mode = @($command.Mode)
            Day = $dayArray
        }
    }
}
# Ucitaj JSON
Load-AutoCommandsFromJson

$global:CommandToImagePath = @{
	# Graphs Load
    "Generate-LoadGraph-Day"    = Join-Path $AppRoot "Data\load_1d.png"
    "Generate-LoadGraph-Week"   = Join-Path $AppRoot "Data\load_7d.png"
    "Generate-LoadGraph-Month"  = Join-Path $AppRoot "Data\load_30d.png"
    "Generate-LoadGraph-Year"   = Join-Path $AppRoot "Data\load_365d.png"
	"Generate-LoadGraph-All"    = Join-Path $AppRoot "Data\load_Alld.png"
	# Graphs Temp
    "Generate-TempGraph-Day"    = Join-Path $AppRoot "Data\temperature_1d.png"
    "Generate-TempGraph-Week"   = Join-Path $AppRoot "Data\temperature_7d.png"
    "Generate-TempGraph-Month"  = Join-Path $AppRoot "Data\temperature_30d.png"
    "Generate-TempGraph-Year"   = Join-Path $AppRoot "Data\temperature_365d.png"
	"Generate-TempGraph-All"    = Join-Path $AppRoot "Data\temperature_Alld.png"
	# Graphs Load Disk
	"Generate-DiskGraph-Day"    = Join-Path $AppRoot "Data\disk_1d.png"
    "Generate-DiskGraph-Week"   = Join-Path $AppRoot "Data\disk_7d.png"
    "Generate-DiskGraph-Month"  = Join-Path $AppRoot "Data\disk_30d.png"
    "Generate-DiskGraph-Year"   = Join-Path $AppRoot "Data\disk_365d.png"
	"Generate-DiskGraph-All"    = Join-Path $AppRoot "Data\disk_Alld.png"
	"Take-Screenshot"           = Join-Path $AppRoot "Screenshot\screenshot.png"
	# Graphs Power Consumption
	"Generate-PowerGraph-Day"   = Join-Path $AppRoot "Data\power_1d.png"
    "Generate-PowerGraph-Week"  = Join-Path $AppRoot "Data\power_7d.png"
    "Generate-PowerGraph-Month" = Join-Path $AppRoot "Data\power_30d.png"
    "Generate-PowerGraph-Year"  = Join-Path $AppRoot "Data\power_365d.png"
	"Generate-PowerGraph-All"   = Join-Path $AppRoot "Data\power_Alld.png"
	# Table Network Traffic
	"Generate-TableGraph-Day"   = Join-Path $AppRoot "Data\table_1d.png"
	"Generate-TableGraph-Week"  = Join-Path $AppRoot "Data\table_7d.png"
	"Generate-TableGraph-Month" = Join-Path $AppRoot "Data\table_30d.png"
	"Generate-TableGraph-Year"  = Join-Path $AppRoot "Data\table_365d.png"
	"Generate-TableGraph-All"   = Join-Path $AppRoot "Data\table_Alld.png"
}

# --- Avtomatski komandi (vremenski zakazani) za 8 scripti
$configPath = "$PSScriptRoot\JSON\scripts_edit.json"
if (-not (Test-Path $configPath)) {
    Write-Host " 📝 JSON file for Scripts ⛔ not found: $configPath" -ForegroundColor Yellow
    Write-Host ""
	Write-Host " - ⚠️ AutoPilot ⛔ STOP Running!" -ForegroundColor Red
	Start-Sleep -Seconds 35
	exit
} else {
    try {
        $config = Get-Content $configPath -Raw | ConvertFrom-Json
        if (-not $config.ScheduledScripts -or $config.ScheduledScripts.Count -eq 0) {
            Write-Host " 📝 JSON file is empty or contains no Scripts: $configPath" -ForegroundColor Cyan
            Write-Host ""
	        Write-Host " - ⚠️ AutoPilot ⛔ STOP Running!" -ForegroundColor Red
		    Start-Sleep -Seconds 8
        }
    } catch {
        Write-Host " ⚠️ Error reading 📝 JSON file: $configPath" -ForegroundColor Red
        Write-Host ""
	    Write-Host " - ⚠️ AutoPilot ⛔ STOP Running!" -ForegroundColor Red
		Start-Sleep -Seconds 35
		exit
    }
}
$ScheduledScripts = @()
foreach ($script in $config.ScheduledScripts) {
    $scriptPath = Join-Path $PSScriptRoot $script.Path
    # DIRECT PASS THROUGH (NO REBUILD)
    $ScheduledScripts += @{
        Path = $scriptPath
        Commands = $script.Commands
        Times = $script.Times
        DelaySeconds = $script.DelaySeconds
        RepeatIntervalMinutes = $script.RepeatIntervalMinutes
        Mode = $script.Mode
        Day = $script.Day
    }
}

# Manuelni komandi za Telegram (5 za sekoja skripta)
$ManualCommands = @{
    # Defender manual commands
    "/def1"  = @{ Path = Join-Path $AppRoot "Defender.ps1"; Cmd = "1" }
    "/def2"  = @{ Path = Join-Path $AppRoot "Defender.ps1"; Cmd = "2" }
    "/def3"  = @{ Path = Join-Path $AppRoot "Defender.ps1"; Cmd = "3" }
    "/def4"  = @{ Path = Join-Path $AppRoot "Defender.ps1"; Cmd = "4" }
    "/def5"  = @{ Path = Join-Path $AppRoot "Defender.ps1"; Cmd = "5" }
    # Pi manual commands
    "/pi1"   = @{ Path = Join-Path $AppRoot "Pi.ps1"; Cmd = "1" }
    "/pi2"   = @{ Path = Join-Path $AppRoot "Pi.ps1"; Cmd = "2" }
    "/pi3"   = @{ Path = Join-Path $AppRoot "Pi.ps1"; Cmd = "3" }
    "/pi4"   = @{ Path = Join-Path $AppRoot "Pi.ps1"; Cmd = "4" }
    "/pi5"   = @{ Path = Join-Path $AppRoot "Pi.ps1"; Cmd = "5" }
    "/pi6"   = @{ Path = Join-Path $AppRoot "Pi.ps1"; Cmd = "6" }
    # Docker manual commands
    "/docker1"  = @{ Path = Join-Path $AppRoot "Docker.ps1"; Cmd = "1" }
    "/docker2"  = @{ Path = Join-Path $AppRoot "Docker.ps1"; Cmd = "2" }
    "/docker3"  = @{ Path = Join-Path $AppRoot "Docker.ps1"; Cmd = "3" }
    "/docker4"  = @{ Path = Join-Path $AppRoot "Docker.ps1"; Cmd = "4" }
    "/docker5"  = @{ Path = Join-Path $AppRoot "Docker.ps1"; Cmd = "5" }
    "/docker6"  = @{ Path = Join-Path $AppRoot "Docker.ps1"; Cmd = "6" }
    "/docker7"  = @{ Path = Join-Path $AppRoot "Docker.ps1"; Cmd = "7" }
    "/docker8"  = @{ Path = Join-Path $AppRoot "Docker.ps1"; Cmd = "8" }
    "/docker9"  = @{ Path = Join-Path $AppRoot "Docker.ps1"; Cmd = "9" }
    "/docker10" = @{ Path = Join-Path $AppRoot "Docker.ps1"; Cmd = "10" }
    # Cleaner manual commands
    "/cleaner1"  = @{ Path = Join-Path $AppRoot "Cleaner.ps1"; Cmd = "1" }
    "/cleaner2"  = @{ Path = Join-Path $AppRoot "Cleaner.ps1"; Cmd = "2" }
    "/cleaner3"  = @{ Path = Join-Path $AppRoot "Cleaner.ps1"; Cmd = "3" }
    "/cleaner4"  = @{ Path = Join-Path $AppRoot "Cleaner.ps1"; Cmd = "4" }
    "/cleaner5"  = @{ Path = Join-Path $AppRoot "Cleaner.ps1"; Cmd = "5" }
    "/cleaner6"  = @{ Path = Join-Path $AppRoot "Cleaner.ps1"; Cmd = "6" }
    "/cleaner7"  = @{ Path = Join-Path $AppRoot "Cleaner.ps1"; Cmd = "7" }
    "/cleaner8"  = @{ Path = Join-Path $AppRoot "Cleaner.ps1"; Cmd = "8" }
    "/cleaner9"  = @{ Path = Join-Path $AppRoot "Cleaner.ps1"; Cmd = "9" }
    "/cleaner10" = @{ Path = Join-Path $AppRoot "Cleaner.ps1"; Cmd = "10" }
    "/cleaner11" = @{ Path = Join-Path $AppRoot "Cleaner.ps1"; Cmd = "11" }
    "/cleaner12" = @{ Path = Join-Path $AppRoot "Cleaner.ps1"; Cmd = "12" }
    # Network manual commands
    "/net1" = @{ Path = Join-Path $AppRoot "Network.ps1"; Cmd = "1" }
    "/net2" = @{ Path = Join-Path $AppRoot "Network.ps1"; Cmd = "2" }
    "/net3" = @{ Path = Join-Path $AppRoot "Network.ps1"; Cmd = "3" }
    "/net4" = @{ Path = Join-Path $AppRoot "Network.ps1"; Cmd = "4" }
    "/net5" = @{ Path = Join-Path $AppRoot "Network.ps1"; Cmd = "5" }
    "/net6" = @{ Path = Join-Path $AppRoot "Network.ps1"; Cmd = "6" }
    "/net7" = @{ Path = Join-Path $AppRoot "Network.ps1"; Cmd = "7" }
    "/net8" = @{ Path = Join-Path $AppRoot "Network.ps1"; Cmd = "8" }
    "/net9" = @{ Path = Join-Path $AppRoot "Network.ps1"; Cmd = "9" }
	"/net10" = @{ Path = Join-Path $AppRoot "Network.ps1"; Cmd = "10" }
    # Net Traffic manual commands
    "/net_monitoring1" = @{ Path = Join-Path $AppRoot "NetTraffic.ps1"; Cmd = "1" }
    "/net_monitoring2" = @{ Path = Join-Path $AppRoot "NetTraffic.ps1"; Cmd = "2" }
    "/net_monitoring3" = @{ Path = Join-Path $AppRoot "NetTraffic.ps1"; Cmd = "3" }
    "/net_monitoring4" = @{ Path = Join-Path $AppRoot "NetTraffic.ps1"; Cmd = "4" }
    "/net_monitoring5" = @{ Path = Join-Path $AppRoot "NetTraffic.ps1"; Cmd = "5" }
    "/net_monitoring6" = @{ Path = Join-Path $AppRoot "NetTraffic.ps1"; Cmd = "6" }
    "/net_monitoring7" = @{ Path = Join-Path $AppRoot "NetTraffic.ps1"; Cmd = "7" }
    "/net_monitoring8" = @{ Path = Join-Path $AppRoot "NetTraffic.ps1"; Cmd = "8" }
	# System commands
    "/system_status"      = @{ Cmd = "System-Status" }
	"/system_settings"    = @{ Cmd = "System-Settings" }
	"/power"              = @{ Cmd = "Power-Consumption" }
	"/ping"               = @{ Cmd = "Get-NetworkStatus" }
	"/autopilot_log"      = @{ Cmd = "Autopilot-Log" } 
	"/update_log"         = @{ Cmd = "Update-Log" }
    "/process_log"        = @{ Cmd = "Process-Log" }
	"/pause"              = @{ Cmd = "Pause" }
    "/resume"             = @{ Cmd = "Resume" }
    "/status"             = @{ Cmd = "Status" }
	"/restart"            = @{ Cmd = "Restart-System" }
    "/shutdown"           = @{ Cmd = "Shutdown-System" }
    "/stop"               = @{ Cmd = "Stop-Script" }
	"/hide"               = @{ Cmd = "Hide-Script" }
    "/show"               = @{ Cmd = "Show-Script" }
	"/visible_status"     = @{ Cmd = "Visible-Status" }
	"/reset"              = @{ Cmd = "Reset-Script" }
	"/temp"               = @{ Cmd = "Get-Temperatures" }
	"/monitor_open"       = @{ Cmd = "Open-SystemMonitor" }
	"/monitor_exit"       = @{ Cmd = "Stop-SystemMonitor" }
	"/dashboard_open"     = @{ Cmd = "Dashboard-Open" }
	"/dashboard_exit"     = @{ Cmd = "Dashboard-Stop" }
	"/commands_list"      = @{ Cmd = "Commands-ListAll" }
	"/hardware_load"      = @{ Cmd = "Get-LoadOnlyHardwareData" }
    "/hardware_data"      = @{ Cmd = "Get-NonLoadHardwareData" }
    "/autostart_enable"   = @{ Cmd = "Enable-AutoStart" }
    "/autostart_disable"  = @{ Cmd = "Disable-AutoStart" }
    "/autostart_status"   = @{ Cmd = "Status-AutoStart" }
	"/process_start"      = @{ Cmd = "Process-Start" }
	"/process_stop"       = @{ Cmd = "Process-Stop" }
	"/process_status"     = @{ Cmd = "Process-Status" }
	"/start"              = @{ Cmd = "Show-HelpMenu" }
	"/shutdownPC"         = @{ Cmd = "Auto-Shutdown-System" }
	"/restartPC"          = @{ Cmd = "Auto-Restart-System" }
	"/pauseAP"            = @{ Cmd = "Pause-AutoPilot" }
	"/resetAP"            = @{ Cmd = "Reset-AutoPilot" }
	# Recordings commands
	"/screen"             = @{ Cmd = "Take-Screenshot" }
	"/record"             = @{ Cmd = "Take-ScreenRecord" }
	"/rec_start"          = @{ Cmd = "Start-Recording" }
	"/rec_stop"           = @{ Cmd = "Stop-Recording" }
	# Camera commands
	"/cam_start"          = @{ Cmd = "Start-CameraRecording" }
    "/cam_stop"           = @{ Cmd = "Stop-CameraRecording" }
	"/data"               = @{ Cmd = "Data-CameraRecording" }
	"/data_stop"          = @{ Cmd = "Stop-DataServer" }
	"/data_log"           = @{ Cmd = "Data-Log" }    
	# Monitoring Start Stop Status commands
	"/monitoring_start"   = @{ Cmd = "Monitoring-Start" }
    "/monitoring_stop"    = @{ Cmd = "Monitoring-Stop" }
    "/monitoring_status"  = @{ Cmd = "Monitoring-Status" }
	"/monitoring_log"     = @{ Cmd = "Monitoring-Log" } 
	# Graph Load commands
	"/load_day"           = @{ Cmd = "Generate-LoadGraph-Day" }
    "/load_week"          = @{ Cmd = "Generate-LoadGraph-Week" }
    "/load_month"         = @{ Cmd = "Generate-LoadGraph-Month" }
    "/load_year"          = @{ Cmd = "Generate-LoadGraph-Year" }
	"/load_all"           = @{ Cmd = "Generate-LoadGraph-All" }
    # Graph Temperature commands
    "/temp_day"           = @{ Cmd = "Generate-TempGraph-Day" }
    "/temp_week"          = @{ Cmd = "Generate-TempGraph-Week" }
    "/temp_month"         = @{ Cmd = "Generate-TempGraph-Month" }
    "/temp_year"          = @{ Cmd = "Generate-TempGraph-Year" }
	"/temp_all"           = @{ Cmd = "Generate-TempGraph-All" }
	# Graph Disk Load commands
	"/disk_day"           = @{ Cmd = "Generate-DiskGraph-Day" }
    "/disk_week"          = @{ Cmd = "Generate-DiskGraph-Week" }
    "/disk_month"         = @{ Cmd = "Generate-DiskGraph-Month" }
    "/disk_year"          = @{ Cmd = "Generate-DiskGraph-Year" }
	"/disk_all"           = @{ Cmd = "Generate-DiskGraph-All" }
    # Graph Power Consumption commands
	"/power_day"          = @{ Cmd = "Generate-PowerGraph-Day" }
    "/power_week"         = @{ Cmd = "Generate-PowerGraph-Week" }
    "/power_month"        = @{ Cmd = "Generate-PowerGraph-Month" }
    "/power_year"         = @{ Cmd = "Generate-PowerGraph-Year" }
	"/power_all"          = @{ Cmd = "Generate-PowerGraph-All" }
	# Table Net Traffic commands
	"/table_day"          = @{ Cmd = "Generate-TableGraph-Day" }
	"/table_week"         = @{ Cmd = "Generate-TableGraph-Week" }
	"/table_month"        = @{ Cmd = "Generate-TableGraph-Month" }
	"/table_year"         = @{ Cmd = "Generate-TableGraph-Year" }
	"/table_all"          = @{ Cmd = "Generate-TableGraph-All" }
	# User commands
	"/teamviewer_start"   = @{ Cmd = "Start-TeamViewer" }
    "/teamviewer_stop"    = @{ Cmd = "Stop-TeamViewer" }
    "/teamviewer_status"  = @{ Cmd = "Status-TeamViewer" }
	"/das_start"          = @{ Cmd = "Start-Das" }
	"/das_stop"           = @{ Cmd = "Stop-Das" }
	"/das_status"         = @{ Cmd = "Status-Das" }
	# Vlc commands
    "/vlc_play"   = @{ Cmd = "Play-VLC" }
    "/vlc_stop"   = @{ Cmd = "Stop-VLC" }
    "/vlc_next"   = @{ Cmd = "Next-Station" }
    "/vlc_prev"   = @{ Cmd = "Prev-Station" }
	"/vlc_list"   = @{ Cmd = "Vlc-List" }
    "/vlc_status" = @{ Cmd = "VLC-Status" }
}
# 📌 Vreme na start na skriptata (za trajanje)
$scriptStartTime = Get-Date

# 🔄 UPDATE LOG FILE - Funkcija za log
function Update-LogPath {
    $currentDate = Get-Date -Format 'yyyy-MM-dd'
    # AUTOPILOT лог
    if ($Global:logDate -ne $currentDate) {
        $Global:logDate = $currentDate
        $Global:logPath = "$Global:logFolder\autopilot_$currentDate.txt"
        if (-not (Test-Path $Global:logPath)) {
            New-Item -Path $Global:logPath -ItemType File | Out-Null
        }
        # 🔥 Бришење на AUTOPILOT фајлови постари од 30 дена
        Get-ChildItem -Path $Global:logFolder -Filter "autopilot_*.txt" |
            Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-30) } |
            Remove-Item -Force
    }
    # MONITORING лог
    if ($Global:monitoringDate -ne $currentDate) {
        $Global:monitoringDate = $currentDate
        $Global:LogFile = "$Global:monitoringLogsFolder\monitoring_$currentDate.txt"
        if (-not (Test-Path $Global:LogFile)) {
            New-Item -Path $Global:LogFile -ItemType File | Out-Null
        }
        # 🔥 Бришење на MONITORING фајлови постари од 30 дена
        Get-ChildItem -Path $Global:monitoringLogsFolder -Filter "monitoring_*.txt" |
            Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-30) } |
            Remove-Item -Force
    }
}

# 📝 Funkcija za AUTOPILOT log
function Write-Log {
    param (
        [string]$Message,
        [switch]$Display
    )
    Update-LogPath
    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $logMessage = "$timestamp - $Message"
    # Shared-access write + short retry: opening the log in another program no longer produces an error
    $written = $false
    for ($try = 1; $try -le 5 -and -not $written; $try++) {
        $fs = $null; $sw = $null
        try {
            $fs = [System.IO.File]::Open($Global:logPath, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite)
            $sw = [System.IO.StreamWriter]::new($fs, [System.Text.UTF8Encoding]::new($fs.Length -eq 0))
            $sw.WriteLine($logMessage)
            $written = $true
        } catch {
            Start-Sleep -Milliseconds 100
        } finally {
            if ($sw) { $sw.Dispose() } elseif ($fs) { $fs.Dispose() }
        }
    }
    if ($Display) {
        Write-Host $Message -ForegroundColor Green
    }
}

# 📝 Funkcija za MONITORING log
function Write-MonitoringLog {
    param (
        [string]$Message,
        [switch]$Display
    )
    Update-LogPath
    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $logMessage = "$timestamp - $Message"
    try {
        # Otvori FileStream so FileShare.ReadWrite
        $fs = [System.IO.File]::Open(
            $Global:LogFile,
            [System.IO.FileMode]::Append,
            [System.IO.FileAccess]::Write,
            [System.IO.FileShare]::ReadWrite
        )
        $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
        $sw = [System.IO.StreamWriter]::new($fs, $utf8NoBom)
        $sw.WriteLine($logMessage)
        $sw.Close()
        $fs.Close()
    }
    catch {
        Write-Host "Cannot write to the log file: $($_.Exception.Message)"
    }
    if ($Display) {
        Write-Host "[MONITORING] $Message" -ForegroundColor Yellow
    }
}

# ⚠️ Funkcija za Stuck Command Display Status (Write)
function Write-StuckCommandDisplayStatus {
    param(
        [Parameter(Mandatory = $true)][string]$Command,
        [Parameter(Mandatory = $true)][string]$ScriptName,
        [Parameter(Mandatory = $true)][ValidateSet('AwaitingConfirmation', 'RestartAutoPilot', 'RestartPC', 'ShutdownPC', 'CancelledRestart')][string]$Action,
        [int]$DisplaySeconds = 15
    )
    $statusPath = Join-Path $PSScriptRoot 'JSON\autopilot_stuck_status.json'
    $now = [datetime]::UtcNow
    $testMode = -not $enableRestart -and -not $enableShutdown
    $status = [pscustomobject]@{
        Timestamp = $now.ToString('o', [Globalization.CultureInfo]::InvariantCulture)
        ExpiresAt = $now.AddSeconds($DisplaySeconds).ToString('o', [Globalization.CultureInfo]::InvariantCulture)
        Command = $Command
        Script = $ScriptName
        Action = $Action
        TestMode = $testMode
    }
    try {
        [System.IO.File]::WriteAllText(
            $statusPath,
            (ConvertTo-Json -InputObject $status -Compress),
            [System.Text.UTF8Encoding]::new($false)
        )
        if ($testMode) {
            Write-Log "🛡️ TEST MODE: 🚧 Stuck command $Command ($ScriptName); restart and shutdown are 🚫 disabled."
			Write-Host "🛡️ TEST MODE: 🚧 Stuck command $Command ($ScriptName); restart and shutdown are 🚫 disabled." -ForegroundColor Green
        }
    } catch {
        Write-Log "⚠️ Failed to update stuck-command dashboard status: $_"
    }
}

# ⚠️ Funkcija za Stuck Command Display Status (Clear)
function Clear-StuckCommandDisplayStatus {
    $statusPath = Join-Path $PSScriptRoot 'JSON\autopilot_stuck_status.json'
    if (Test-Path -LiteralPath $statusPath) {
        try {
            Remove-Item -LiteralPath $statusPath -Force -ErrorAction Stop
        } catch {
            Write-Log "⚠️ Failed to clear stale stuck-command dashboard status: $_"
        }
    }
}
Clear-StuckCommandDisplayStatus

# ================= AutoPilot Telegram Bot =================
$global:TelegramDisabledLogged = $false

function Is-AutoPilotTelegramEnabled {
    return $AutoPilotTelegramEnabled
}

# 📨 Funkcija za isprakjanje poraki na Telegram
function Send-TelegramMessage {
    param (
        [string]$message
    )
	if (-not (Is-AutoPilotTelegramEnabled)) {
        if (-not $global:TelegramDisabledLogged) {
            Write-Log "⚛️ AutoPilot Telegram Bot is ❌ disabled, message ⛔ Skipped."
            $global:TelegramDisabledLogged = $true
        }
        return
    }
	# Header Footer
    $Footer = "`n" + ("-" * 18) + "`n🔰 AutoPilot | Start Menu - /start"
    $Message = $message + $Footer 
    
	$uri = "https://api.telegram.org/bot$telegramBotToken/sendMessage"
    $body = @{ chat_id = $telegramChatId; text = $message }
    try {
        $null = Invoke-RestMethod -Uri $uri -Method Post -Body $body -TimeoutSec $global:TgTimeoutSec -ErrorAction Stop
        Write-Log "✅ Telegram message ➡️ sent."
    } catch {
        Write-Log "⚠️ Error with Telegram: $_"
    }
}

# 🔄 Funkcija za dobivanje novite Telegram poraki (updates)
function Get-Updates {
	if (-not (Is-AutoPilotTelegramEnabled)) {
        if (-not $global:TelegramDisabledLogged) {
            Write-Log "⚛️ AutoPilot Telegram Bot is ❌ disabled, message ⛔ Skipped."
            $global:TelegramDisabledLogged = $true
        }
        return
    }
    # Lokacija na offset fajlot
    $offsetFile = "$PSScriptRoot\Autopilot_Data\Autopilot_Logs\offset.txt"
    $offset = 0

    # Proveri dali ima offset zacuvan
    if (Test-Path $offsetFile) {
        $offset = Get-Content $offsetFile | Out-String
        $offset = [int]$offset.Trim()
    }
	
	# Backoff: after a failed request do not retry every second
    if ((Get-Date) -lt $global:TgBlockedUntil) { return @() }

    $uri = "https://api.telegram.org/bot$telegramBotToken/getUpdates?offset=$offset"
    try {
        $response = Invoke-RestMethod -Uri $uri -Method Get -TimeoutSec $global:TgTimeoutSec -ErrorAction Stop
		if ($global:TgWasDown) {
			$global:TgWasDown = $false
			Write-Log "✅ Telegram connection 🔃 restored."
        }

        if ($response.result.Count -gt 0) {
            # Zacuvaj posledno offset + 1 vo fajl
            $maxUpdateId = ($response.result | Sort-Object update_id -Descending | Select-Object -First 1).update_id
            $nextOffset = $maxUpdateId + 1
            Set-Content -Path $offsetFile -Value $nextOffset
        }

        return $response.result
    } catch {
        Write-Log "⚠️ Error retrieving Telegram messages: $_"
		$global:TgWasDown = $true
        $global:TgBlockedUntil = (Get-Date).AddSeconds(10)
        return @()
    }
}

# 🔄 SENT PHOTO MESSAGE
function Send-TelegramPhoto {
    param (
        [string]$photoPath,
        [string]$caption = ""
    )
    if (-not (Is-AutoPilotTelegramEnabled)) {
        if (-not $global:TelegramDisabledLogged) {
            Write-Log "⚛️ AutoPilot Telegram Bot is ❌ disabled, message ⛔ Skipped."
            $global:TelegramDisabledLogged = $true
        }
        return
    }
    if (-not (Test-Path $photoPath)) {
        Write-Host "File does not exist: $photoPath"
        return
    }

    Add-Type -AssemblyName System.Net.Http

    $client = [System.Net.Http.HttpClient]::new()
    $uri = "https://api.telegram.org/bot$telegramBotToken/sendPhoto"

    $content = [System.Net.Http.MultipartFormDataContent]::new()
    $content.Add([System.Net.Http.StringContent]::new($telegramChatId), "chat_id")
    $content.Add([System.Net.Http.StringContent]::new($caption), "caption")

    $fileStream = [System.IO.File]::OpenRead($photoPath)
    $fileContent = [System.Net.Http.StreamContent]::new($fileStream)
    $fileContent.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::Parse("image/png")
    $content.Add($fileContent, "photo", [System.IO.Path]::GetFileName($photoPath))

    try {
        $response = $client.PostAsync($uri, $content).Result
        $result = $response.Content.ReadAsStringAsync().Result
        if ($response.IsSuccessStatusCode) {
            Write-Host "Telegram photo sent: $photoPath"
        }
        else {
            Write-Host "Error sending Telegram photo: $result"
        }
    }
    catch {
        Write-Host "Error sending Telegram photo: $_"
    }
    finally {
        $fileStream.Dispose()
        $client.Dispose()
    }
}

# 🔄 SENT VIDEO MESSAGE
function Send-TelegramVideo {
    param (
        [string]$videoPath,
        [string]$caption = ""
    )
    if (-not (Is-AutoPilotTelegramEnabled)) {
        if (-not $global:TelegramDisabledLogged) {
            Write-Log "⚛️ AutoPilot Telegram Bot is ❌ disabled, message ⛔ Skipped."
            $global:TelegramDisabledLogged = $true
        }
        return
    }
    if (-not (Test-Path $videoPath)) {
        Write-Host "File does not exist: $videoPath"
        return
    }

    Add-Type -AssemblyName System.Net.Http

    $client = [System.Net.Http.HttpClient]::new()
    $uri = "https://api.telegram.org/bot$telegramBotToken/sendVideo"

    $content = [System.Net.Http.MultipartFormDataContent]::new()
    $content.Add([System.Net.Http.StringContent]::new($telegramChatId), "chat_id")
    if ($caption) {
        $content.Add([System.Net.Http.StringContent]::new($caption, [System.Text.Encoding]::UTF8), "caption")
    }

    $fileStream = [System.IO.File]::OpenRead($videoPath)
    $fileContent = [System.Net.Http.StreamContent]::new($fileStream)
    $fileContent.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::Parse("video/mp4")
    $content.Add($fileContent, "video", [System.IO.Path]::GetFileName($videoPath))

    try {
        $response = $client.PostAsync($uri, $content).Result
        $result = $response.Content.ReadAsStringAsync().Result
        if ($response.IsSuccessStatusCode) {
            Write-Host "Telegram video sent: $videoPath"
        }
        else {
            Write-Host "Error sending Telegram video: $result"
        }
    }
    catch {
        Write-Host "Error sending Telegram video: $_"
    }
    finally {
        $fileStream.Dispose()
        $client.Dispose()
    }
}

############### Dashboard #################################
$panelPath = Join-Path $PSScriptRoot "Loading.ps1"
$flagFile = "$PSScriptRoot\Autopilot_Data\Dashboard.flag"

try {
    $listenerScript = {
        param($panelPath, $flagFile)
        while ($true) {
            try {
                # Proverka za key W
                if ([Console]::KeyAvailable) {
                    $key = [Console]::ReadKey($true)
                    if ($key.Key -eq 'W') {
                        if (-not (Test-Path $flagFile)) {
                            # Kreiraj flag file
                            New-Item -Path $flagFile -ItemType File -Force | Out-Null
                            try {
                                & $panelPath
                            } finally {
                                # Remove flag file
                                Remove-Item $flagFile -ErrorAction SilentlyContinue
                                # Cistenje na eventualni W pritisnati dodeka Panel bil otvoren
                                while ([Console]::KeyAvailable) {
                                    [Console]::ReadKey($true) | Out-Null
                                }
                            }
                        }
                        else {
                            # Panel is Open ignore W
                        }
                    }
                }
            } catch {
                # Ignore Error
            }
            Start-Sleep -Milliseconds 50
        }
    }
    # Runspace
    $runspace = [runspacefactory]::CreateRunspace()
    $runspace.ApartmentState = "STA"
    $runspace.ThreadOptions = "ReuseThread"
    $runspace.Open()
    $ps = [powershell]::Create()
    $ps.Runspace = $runspace
    $ps.AddScript($listenerScript).AddArgument($panelPath).AddArgument($flagFile) | Out-Null
    $ps.BeginInvoke() | Out-Null

} finally {
    $dashboardRunning = Get-CimInstance Win32_Process | Where-Object {
        $_.Name -eq "AutoPilot.exe"
    }
    if (-not $dashboardRunning) {
        if (Test-Path $flagFile) {
            Remove-Item $flagFile -Force -ErrorAction SilentlyContinue
        }
    }
}

############### MONITORING CODE START ###############

# === START TRAFFIC MONITORING ===
if ($TrafficMonitorAutoStart) {
    $timestamp = Get-Date -Format '📆 yyyy-MM-dd 🕒 HH:mm:ss'
    if (-not (Test-Path ($DataFolder = Join-Path $PSScriptRoot "Data"))) {
        New-Item $DataFolder -ItemType Directory -Force | Out-Null
    }
    Start-Process powershell.exe -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSScriptRoot\TrafficMonitorWorker.ps1`"" -WindowStyle Hidden
    Send-TelegramMessage "🌍 Network Monitoring is Starting at: $timestamp. TrafficMonitorWorker has ✅ Started."
}

# === START MONITORING ===
function Start-Monitoring {
    $existing = Get-WmiObject Win32_Process | Where-Object {
        $_.Name -eq "powershell.exe" -and $_.CommandLine -match "SystemMonitorWorker\.ps1"
    }
    $timestamp = Get-Date -Format '📆 yyyy-MM-dd 🕒 HH:mm:ss'
    # --- Fixed flag file paths ---
    $monitoringStartFlag = "$Global:monitoringLogsFolder\monitoring_start.flag"
    # --- Ako worker proces postoi → ne startuvaj ---
    if ($existing) {
        $msg = "📈 Monitoring is already Running ✅ (Active process)."
        Write-MonitoringLog $msg -NoDisplay
        Send-TelegramMessage $msg
        return
    }
    # --- Kreiraj ili osvezi start flag so timestamp ---
    Set-Content -Path $monitoringStartFlag -Value $timestamp -Encoding UTF8
    Add-Content -Path $Global:LogFile -Value "[$timestamp] Monitoring Start in $timestamp" -Encoding UTF8
    # --- Start Worker proces ---
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = "powershell.exe"
    $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$($Global:WorkerPath)`""
    $psi.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden
    $psi.UseShellExecute = $true
    $proc = [System.Diagnostics.Process]::Start($psi)
    if ($proc) {
        Write-MonitoringLog "SystemMonitorWorker process started (PID: $($proc.Id))" -NoDisplay
    } else {
        Write-MonitoringLog "ERROR: SystemMonitorWorker process cannot be started!" -NoDisplay
    }
    $msg = "📈 System Monitoring is Starting at: $timestamp. SystemMonitorWorker has ✅ Started."
    Write-MonitoringLog $msg -NoDisplay
    Send-TelegramMessage $msg
}
# === Автоматски старт ако е дозволено ===
if ($AutoStartMonitoring) {
    Start-Monitoring
}

# === STOP MONITORING ===
function Stop-Monitoring {
    $existing = Get-WmiObject Win32_Process | Where-Object {
        $_.Name -eq "powershell.exe" -and $_.CommandLine -match "SystemMonitorWorker\.ps1"
    }
    $timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    # --- Fixed flag file paths ---
    $monitoringStopFlag = "$Global:monitoringLogsFolder\monitoring_stop.flag"
    if ($existing) {
        # --- Kreiraj/osvezi stop flag ---
        Set-Content -Path $monitoringStopFlag -Value $timestamp -Encoding UTF8
        # --- Zatvoranje na procesite direktno ---
        foreach ($proc in $existing) {
            try {
                Stop-Process -Id $proc.ProcessId -Force
            } catch {
                Write-MonitoringLog "ERROR while closing PID $($proc.ProcessId): $_" -NoDisplay
            }
        }
        Start-Sleep -Seconds 1
        $msg = "📈 Monitoring is ⏹️ Stopped. SystemMonitorWorker script closed at $timestamp."
        Write-MonitoringLog $msg -NoDisplay
        Send-TelegramMessage $msg
    }
    # Ако Monitoring НЕ работи
    else {
        # --- Ако постои monitoring_stop.flag → земи реално stop време ---
        if (Test-Path $monitoringStopFlag) {
            $realStopTime = Get-Content $monitoringStopFlag
        } else {
            # ако нема flag → користи тековно време
            $realStopTime = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
        }
        $msg = "📈 Monitoring is Not Running. Last ⏹️ Stopped at $realStopTime"
        Write-MonitoringLog $msg -NoDisplay
        Send-TelegramMessage $msg
    }
}

# === STATUS MONITORING ===
function Get-MonitoringStatus {
    $monitoringStartFlag = "$Global:monitoringLogsFolder\monitoring_start.flag"
    $monitoringStopFlag  = "$Global:monitoringLogsFolder\monitoring_stop.flag"
    $workerProc = Get-WmiObject Win32_Process | Where-Object {
        $_.Name -eq "powershell.exe" -and $_.CommandLine -match "SystemMonitorWorker\.ps1"
    }
    if ($workerProc -and (Test-Path $monitoringStartFlag)) {
        $startTime = Get-Content $monitoringStartFlag
        $msg = "📈 Monitoring is ✅ ACTIVE. Started at $startTime."
    }
    elseif (-not $workerProc -and (Test-Path $monitoringStopFlag)) {
        $stopTime = Get-Content $monitoringStopFlag
        $msg = "📈 Monitoring is ⏹️ STOPPED. Stopped at $stopTime."
    }
    elseif ((Test-Path $monitoringStartFlag) -and -not (Test-Path $monitoringStopFlag)) {
        $startTime = Get-Content $monitoringStartFlag
        $msg = "📈 Monitoring may be active ℹ️ (process not found, start flag exists) since $startTime."
    }
    else {
        $msg = "📈 Monitoring status cannot be determined ℹ️ (no flag files found)."
    }
    Write-MonitoringLog $msg -NoDisplay
    Send-TelegramMessage $msg
}
############### MONITORING CODE END ###############

# ============================================
##### Automatic Commands Function START #####
# ============================================
function Check-AutoCommands {
    if ($global:scriptStopped) { return }
    $currentTime = Get-Date
    $todayStr = $currentTime.ToString("yyyy-MM-dd")
    # ================= BUILD SORTED TASK LIST =================
    $sortedTasks = @()
    foreach ($commandKey in $global:AutoCommands.Keys) {
        $cmdInfo = $global:AutoCommands[$commandKey]
        for ($i = 0; $i -lt $cmdInfo.Times.Count; $i++) {
            $timeStr = $cmdInfo.Times[$i]
            $mode = if ($cmdInfo.Mode.Count -gt $i) { $cmdInfo.Mode[$i] } else { "loop" }
            $type = if ($cmdInfo.ContainsKey("Type")) {
                if ($cmdInfo.Type -is [Array]) { $cmdInfo.Type[$i] } else { $cmdInfo.Type }
            } else { "daily" }
            $dayStr = if ($cmdInfo.ContainsKey("Day") -and $cmdInfo.Day.Count -gt $i -and $cmdInfo.Day[$i]) {
                $cmdInfo.Day[$i]
            } else { "" }
			# ===== ИСТА TIME ЛОГИКА КАКО TIMELINE =====
            if ($mode -eq "fixed" -and $dayStr) {
                $dt = [datetime]::ParseExact("$dayStr $timeStr","yyyy-MM-dd HH:mm:ss",$null)
            } else {
                $today = Get-Date
                $timeParts = $timeStr -split ":"
                $dt = $today.Date.
                    AddHours([int]$timeParts[0]).
                    AddMinutes([int]$timeParts[1]).
                    AddSeconds([int]$timeParts[2])
                switch ($type.ToLower()) {
                    "weekly" {
                        while ($dt.DayOfWeek -ne [System.DayOfWeek]::Sunday) {
                            $dt = $dt.AddDays(1)
                        }
                    }
                    "monthly" {
                        $lastDay = [datetime]::DaysInMonth($dt.Year, $dt.Month)
                        $dt = [datetime]::new($dt.Year,$dt.Month,$lastDay,$dt.Hour,$dt.Minute,$dt.Second)
                    }
                    "yearly" {
                        $dt = [datetime]::new($dt.Year,12,31,$dt.Hour,$dt.Minute,$dt.Second)
                    }
                }
            }
            $sortedTasks += [PSCustomObject]@{
                Key = $commandKey
                CmdInfo = $cmdInfo
                Index = $i
                TimeStr = $timeStr
                DateTime = $dt
            }
        }
    }
    # ===== СОРТИРАЊЕ ПО ВРЕМЕ =====
    $sortedTasks = $sortedTasks | Sort-Object DateTime
    # ================= EXECUTION =================
    foreach ($task in $sortedTasks) {
        $commandKey = $task.Key
        $cmdInfo = $task.CmdInfo
        $i = $task.Index
        $timeStr = $task.TimeStr
        $targetTime = $task.DateTime
        $repeatMinutes = 0
        if ($cmdInfo.ContainsKey("RepeatIntervalMinutes") -and $cmdInfo.RepeatIntervalMinutes.Count -gt $i) {
            $repeatMinutes = $cmdInfo.RepeatIntervalMinutes[$i]
        }
        $execKey = "$commandKey|$i|$timeStr|$todayStr"
        $shouldRun = $true
        $type = if ($cmdInfo.ContainsKey("Type")) {
            if ($cmdInfo.Type -is [Array]) { $cmdInfo.Type[$i] } else { $cmdInfo.Type }
        } else { "daily" }
        switch ($type.ToLower()) {
            "weekly" {
                if ($currentTime.DayOfWeek -ne 'Sunday') { $shouldRun = $false }
            }
            "monthly" {
                $lastDay = [DateTime]::DaysInMonth($currentTime.Year, $currentTime.Month)
                if ($currentTime.Day -ne $lastDay) { $shouldRun = $false }
            }
            "yearly" {
                if (!($currentTime.Month -eq 12 -and $currentTime.Day -eq 31)) {
                    $shouldRun = $false
                }
            }
        }
		# ===== DAY CHECK (fixed) =====
        if ($shouldRun -and $cmdInfo.ContainsKey("Day") -and $cmdInfo.Day.Count -gt $i -and $cmdInfo.Day[$i]) {
            if ($cmdInfo.Day[$i] -ne $todayStr) {
                $shouldRun = $false
            }
        }
        if (-not $shouldRun) { continue }
        # ===== EXECUTION WINDOW =====
        $diff = ($currentTime - $targetTime).TotalSeconds
        if ($diff -ge 0 -and $diff -le 120 -and $targetTime -ge $scriptStartTime) {
            if (-not $global:commandsExecuted.ContainsKey($execKey)) {
			# ===== SECURITY CHECK =====
			if ($AutoPilotTelegramEnabled) {
				$allowedOwnerId = ([string]$OwnerId).Trim()
				$chatId = ([string]$telegramChatId).Trim()
				if (
					[string]::IsNullOrWhiteSpace($allowedOwnerId) -or
					[string]::IsNullOrWhiteSpace($chatId) -or
					$chatId -cne $allowedOwnerId
				) {
					$blockedKey = "$execKey|SecurityBlocked"
					if (-not $global:commandsExecuted.ContainsKey($blockedKey)) {
						Write-Log "🛡️ AUDIT: Unauthorized AutoCommand Message | 👨‍💼 UserId=$allowedOwnerId | 🆔 ChatId=$chatId | 📨 Command: $commandKey"
						$now = Get-Date
						Send-TelegramMessage -message @"
🛡️ SECURITY ALERT 🛡️
Unauthorized Access Attempt!

👨‍💼 UserId: $allowedOwnerId
🆔 ChatId: $chatId
📨 Command: $commandKey  ⛔ Blocked
🕒 Time: $now

⛔ Automatic command blocked.
"@
                    Write-Host "🛡️ SECURITY ALERT - Unauthorized AutoCommand Message 🛡️`nUnauthorized Access Attempt!`n`n🙍 UserId: $allowedOwnerId`n🆔 ChatId: $chatId`n📨 Command: $commandKey  ⛔ Blocked`n🕒 Time: $now`n`n⛔ Automatic command blocked." -ForegroundColor Blue
					$global:commandsExecuted[$blockedKey] = $now
				}
				continue
			}
		}
		# ===== EXECUTE COMMAND =====
		        Invoke-CommandAndNotify $commandKey $cmdInfo.Cmd $timeStr
				$global:commandsExecuted[$execKey] = $currentTime
				if ($repeatMinutes -gt 0) {
					$global:commandsExecuted["$execKey-Repeat"] = $currentTime
				}
			}
		}
        # ===== REPEAT =====
        if ($repeatMinutes -gt 0 -and $global:commandsExecuted.ContainsKey("$execKey-Repeat")) {
            $lastRun = $global:commandsExecuted["$execKey-Repeat"]
            $minutesSinceLast = ($currentTime - $lastRun).TotalMinutes
            $secondsSinceLast = ($currentTime - $lastRun).TotalSeconds
            if ($minutesSinceLast -ge $repeatMinutes -and $secondsSinceLast -lt (($repeatMinutes * 80) + 55)) {
                Invoke-CommandAndNotify $commandKey $cmdInfo.Cmd "$timeStr-Repeat"
                $global:commandsExecuted["$execKey-Repeat"] = $currentTime
            }
        }
    }
    # ================= CLEANUP =================
    $keysToRemove = @()
    foreach ($key in $global:commandsExecuted.Keys) {
        $executedTime = $global:commandsExecuted[$key]
        if ($currentTime -ge $executedTime.AddHours(24)) {
            $keysToRemove += $key
        }
    }
    foreach ($k in $keysToRemove) {
        $global:commandsExecuted.Remove($k)
    }
}

###############  Invoke-CommandAndNotify Automation Code
function Invoke-CommandAndNotify {
	param($commandKey, $cmdToRun, $timeStr)

	Write-Output "🔰 Executing command: $cmdToRun ($timeStr)"

	# Иницијализирај глобални хаштабли ако не постојат
	if ($null -eq $global:CommandToImagePath) { $global:CommandToImagePath = @{} }
	if ($null -eq $global:CommandToVideoPath) { $global:CommandToVideoPath = @{} }

	try {
		# Изврши ја командата
		& $cmdToRun

		$now = Get-Date
		$captionBase = "🤖 Automatic command: $commandKey`n🕒 Time: $($now.ToString('dd.MM.yyyy - HH:mm:ss'))`n" + ("-" * 18) + "`n🔰 AutoPilot | Start Menu - /start"

		# 📸 Ако има слика → прати ја
		if ($global:CommandToImagePath -and $global:CommandToImagePath.ContainsKey($cmdToRun)) {
			$imagePath = $global:CommandToImagePath[$cmdToRun]
			if ($imagePath -and (Test-Path $imagePath) -and ($imagePath -like "*.png")) { # Charts Del
				$fileName = [System.IO.Path]::GetFileNameWithoutExtension($imagePath)
				if ($fileName -notmatch 'screenshot') {
					$saveFolder = "$PSScriptRoot\Charts"
					if (!(Test-Path $saveFolder)) {
						New-Item -ItemType Directory -Path $saveFolder | Out-Null
					}
					# 🛡️ Without DATE - Del
					$noDateFiles = @("disk_Alld", "temperature_Alld", "load_Alld", "table_Alld")
					if ($noDateFiles -contains $fileName) {
					# 🔵 ALWAYS OVERWRITE (latest only)
					$destination = Join-Path $saveFolder "$fileName.png"
					}
					else {
					# 🟡 ARCHIVE BY DATE - Del
					$timestamp = Get-Date -Format "yyyy-MM-dd"
					$destination = Join-Path $saveFolder ("{0}_{1}.png" -f $fileName, $timestamp)
					}# - Del
					Copy-Item $imagePath $destination -Force
				}
			}                                                                              # Charts Del
			if (-not [string]::IsNullOrEmpty($imagePath) -and (Test-Path $imagePath)) {
				if ($imagePath -match '\.(png|jpg|jpeg|bmp|gif)$') {
					Send-TelegramPhoto -photoPath $imagePath -caption $captionBase
				}
			}
		}
		<# 🎥 AUTO VIDEO ORGINAL CODE
		if ($global:CommandToVideoPath -and $global:CommandToVideoPath.ContainsKey($cmdToRun)) {
			$videoPath = $global:CommandToVideoPath[$cmdToRun]
			if (-not [string]::IsNullOrEmpty($videoPath) -and (Test-Path $videoPath)) {
				Send-TelegramVideo -videoPath $videoPath -caption $captionBase
			}
		}#>
		# 🎥 AUTO CUSTOM RECORD
		if ($cmdToRun -eq "Stop-Recording") {
			$videoPath = $global:LastDesktopRecordingFile
			if (![string]::IsNullOrEmpty($videoPath) -and (Test-Path $videoPath)) {
				$fileName = [System.IO.Path]::GetFileNameWithoutExtension($videoPath)
				if ($fileName -eq "rec") {   # 1. if ($fileName -in @("rec", "recording")) { - multi files     2. if ($fileName -eq "rec") { - single file
					$saveFolder = "$PSScriptRoot\Archive\Recordings"
					if (!(Test-Path $saveFolder)) {
						New-Item -ItemType Directory -Path $saveFolder | Out-Null
					}
					$newHash = (Get-FileHash -Path $videoPath -Algorithm SHA256).Hash
					$duplicate = $false
					foreach ($file in Get-ChildItem -Path $saveFolder -File) {
						$existingHash = (Get-FileHash -Path $file.FullName -Algorithm SHA256).Hash
						if ($existingHash -eq $newHash) {
							$duplicate = $true
							Write-Host "AUTO REC skipped (already exists): $($file.Name)" -ForegroundColor Yellow
							break
						}
					}
					if (-not $duplicate) {
						$timestamp = Get-Date -Format "yyyy-MM-dd_HH-mm-ss"
						$extension = [System.IO.Path]::GetExtension($videoPath)
						$destination = Join-Path $saveFolder ("{0}_{1}{2}" -f $fileName, $timestamp, $extension)
						Copy-Item -Path $videoPath -Destination $destination -Force
						Write-Host "AUTO REC saved: $destination" -ForegroundColor Green
					}
				}
			}
		}
	    # 🎥 AUTO SHORT RECORD
        if ($cmdToRun -eq "Take-ScreenRecord") {
		Start-Job -ScriptBlock {
			param($PSScriptRoot)
			Start-Sleep -Seconds 50
			$videoPath = "$PSScriptRoot\ScreenRecordings\recording.mp4"
			if (Test-Path $videoPath) {
				$saveFolder = "$PSScriptRoot\Archive\Recordings"
				if (!(Test-Path $saveFolder)) {
					New-Item -ItemType Directory -Path $saveFolder | Out-Null
				}
				$fileName = [System.IO.Path]::GetFileNameWithoutExtension($videoPath)
				$timestamp = Get-Date -Format "yyyy-MM-dd_HH-mm-ss"
				$extension = [System.IO.Path]::GetExtension($videoPath)
				$destination = Join-Path $saveFolder ("{0}_{1}{2}" -f $fileName, $timestamp, $extension)
				Copy-Item $videoPath $destination -Force
			    }
		    } -ArgumentList $PSScriptRoot | Out-Null
		}
	    } catch {
		Write-Output ("Error executing {0}: {1}" -f $cmdToRun, $_)
	}
}
# ============================================
##### Automatic Commands Function END #####
# ============================================

# 💻 Status na sistemot (CPU, RAM, Disk)
function System-Status {
    # CPU
    $cpu = [math]::Round((Get-Counter '\Processor(_Total)\% Processor Time').CounterSamples.CookedValue, 2)
    # RAM
    $ram = Get-CimInstance Win32_OperatingSystem
    $usedRAM = [math]::Round(($ram.TotalVisibleMemorySize - $ram.FreePhysicalMemory)/1MB, 2)
    $totalRAM = [math]::Round($ram.TotalVisibleMemorySize/1MB, 2)
    $ramPercent = [math]::Round(($usedRAM / $totalRAM) * 100, 2)
    # Disks
    $diskInfoString = (Get-CimInstance Win32_LogicalDisk -Filter "DriveType=3" |
        ForEach-Object { "$($_.DeviceID) $([math]::Round($_.FreeSpace/1GB,2))GB free of $([math]::Round($_.Size/1GB,2))GB" }
    ) -join "`n"
    # Network adapters (+ connection type: Wi-Fi SSID / Ethernet / Virtual Machine)
    $currentSsid = $null
    try {
        $ssidLine = netsh wlan show interfaces 2>$null | Select-String 'SSID' | Where-Object { $_ -notmatch 'BSSID' } | Select-Object -First 1
        if ($ssidLine) { $currentSsid = ($ssidLine.ToString() -split ':', 2)[1].Trim() }
    } catch {}
    $networkStatsString = (Get-CimInstance Win32_NetworkAdapter |
        Where-Object NetEnabled -eq $true |
        ForEach-Object {
            $adapterText = "$($_.Name) $($_.NetConnectionID)"
            $connType = if ($_.PhysicalAdapter -eq $false -or $adapterText -match 'vEthernet|WSL|Hyper-V|Virtual|VMware|VirtualBox|VPN|TAP') {
                "🖥️ Virtual Machine"
            } elseif ($adapterText -match 'Wi-?Fi|Wireless|WLAN|802\.11') {
                if ($_.NetConnectionStatus -eq 2 -and $currentSsid) { "📶 Wi-Fi: $currentSsid" } else { "📶 Wi-Fi: not connected" }
            } else {
                "🔌 Ethernet"
            }
            "$($_.Description): Status - $($_.NetConnectionStatus) | $connType"
        }
    ) -join "`n"
    # Uptime
    $uptimeHours = [math]::Round(((Get-Date) - (Get-CimInstance Win32_OperatingSystem).LastBootUpTime).TotalHours, 2)
    # GPU load
    try {
        $gpus = Get-WmiObject Win32_VideoController
        $counter = Get-Counter '\GPU Engine(*)\Utilization Percentage' -ErrorAction Stop

        $gpuLoad = ($gpus | ForEach-Object {
            $name = $_.Name
            $sum = ($counter.CounterSamples |
                Where-Object { $_.InstanceName -like "*$name*" } |
                Measure-Object CookedValue -Sum).Sum

            "$name Load: $([math]::Round(($sum),2))%"
        }) -join "`n"
    } catch {
        $gpuLoad = "ℹ️ GPU Load: Not Available"
    }
    # AutoPilot Status
    $sepLine = "-------------------------------------"
    try {
        $apModeText = if ($script:maxRuns -eq 1) { "Single (1 Repeat)" } elseif ($script:maxRuns -gt 1) { "Limited ($($script:maxRuns) Repetitions)" } else { "Infinite (Loop)" }
        $apWindowText = if ((Get-Process -Id $PID).MainWindowHandle -eq 0) { "🔴 Hidden" } else { "🟢 Visible" }
        $apStartText = $script:scriptStartTime.ToString("📆 yyyy-MM-dd 🕒 HH:mm:ss")
        $allDayNames = @("Monday","Tuesday","Wednesday","Thursday","Friday","Saturday","Sunday")
        $apDayList = @($script:allowedDays | ForEach-Object { [string]$_ })
        $apDays = if (@($allDayNames | Where-Object { $apDayList -notcontains $_ }).Count -eq 0) { "All Days" } else { "$($apDayList.Count) days: $($apDayList -join ', ')" }
        $apRepText = if ($script:maxRuns -eq 0) { "Loop (run #$($script:r))" } else { "$($script:r) of $($script:maxRuns)" }
        $apRepStart = if ($script:cycleStartTime) { "📆 $($script:cycleStartTime.ToString('yyyy-MM-dd')) 🕒 $($script:cycleStartTime.ToString('HH:mm:ss'))" } else { "N/A" }
        $apFixedText = if ($script:fixedNoBlockCycle) { "🟣 Off (Repetition does not wait for 📆 Fixed Commands)" } else { "🟢 In (Repetition waits for 📆 Fixed Commands)" }
        # Alarm Limits mode from settings.json
        $apAlarmText = if ($script:enableRestart -and $script:enableShutdown) {
            "🔵 PRO"
        } elseif (-not $script:enableRestart -and -not $script:enableShutdown) {
            "🟢 TEST"
        } else {
            "⚠️ MIXED (Restart: $(if ($script:enableRestart) { 'true' } else { 'false' }), Shutdown: $(if ($script:enableShutdown) { 'true' } else { 'false' }))"
        }
        $apSysMonText = if ($script:AutoStartMonitoring) { "🟢 On" } else { "🔴 Off" }
        $apTrafficText = if ($script:TrafficMonitorAutoStart) { "🟢 On" } else { "🔴 Off" }
        $apStatus = "🔰 AutoPilot Status:`n$sepLine`n" +
                    "✅ Started: $apStartText`n" +
                    "🔢 Mode: $apModeText`n" +
					"⚛️ Cmd: $apWindowText`n" +
                    "📆 Allowed days: $apDays`n`n" +
                    "🔂 Repetition: $apRepText`n" +
                    "🏁 Started: $apRepStart`n`n" +
                    "🔁 Loop: $apFixedText`n`n" +
                    "📢 Alarm Limits Mode: $apAlarmText`n" +
                    "📊 AutoStart System Monitor: $apSysMonText`n" +
                    "🌍 AutoStart Traffic Monitor: $apTrafficText"
    } catch {
        $apStatus = "ℹ️ AutoPilot Status: Not Available"
    }
    # Compose output
    $status = @"
⚙️ System Status:
$sepLine
🔲 CPU Usage: $cpu %
💾 RAM: $usedRAM GB / $totalRAM GB ($ramPercent%)

📀 Disk:
$diskInfoString

📶 Network Statistics:
$networkStatsString

🕢 Uptime: $uptimeHours hours
🔁 Processes: $((Get-Process).Count)

🏿 $gpuLoad


$apStatus
"@
    Send-TelegramMessage -message $status
}

# 💻 Start na Dashboard  (CPU, GPU, RAM, MB, Disk)
function Start-Das {
    $DasPath = "C:\Program Files (x86)\TRIGONE\Remote System Monitor Server\RemoteSystemMonitorServerControl.exe"
    # Proveri dali procesot (EXE) postoi
    $proc1 = Get-Process -Name RemoteSystemMonitorServerControl -ErrorAction SilentlyContinue
    # ✅ Ispravno ime na servisot
    $service = Get-Service -Name RemoteSystemMonitorService -ErrorAction SilentlyContinue
    # ✅ Proverka dali servisot postoi
    if ($null -eq $service) {
        Write-Log "RemoteSystemMonitorService is Not Installed."
		Write-Host "RemoteSystemMonitorService is Not Installed."
        Send-TelegramMessage -message "ℹ️ RemoteSystemMonitorService is Not Installed."
        return
    }
    # Ako i EXE i servis se veќе aktivni
    if ($proc1 -and $service.Status -eq 'Running') {
        Write-Log "Dashboard is already running (exe and service). It will not be Restarted."
        Send-TelegramMessage -message "📊 Dashboard is already ✅ Running (exe i servis)."
        return
    }
    # Flagovi za status na startuvanje
    $startedExe = $false
    $startedService = $false
    # Startuvaj exe ako ne e aktivno
    if (-not $proc1) {
        if (Test-Path $DasPath) {
            Start-Process -FilePath $DasPath
            Write-Log "Dashboard exe is Running."
			Write-Host "Dashboard is Started."
            Send-TelegramMessage -message "⚙️ Dashboard exe is ✅ Running."
            $startedExe = $true
        }
        else {
            Write-Log "Dashboard exe not found at: $DasPath"
            Send-TelegramMessage -message "⚙️ Dashboard exe ⛔ not found at: $DasPath"
        }
    }
    else {
        Write-Log "Dashboard exe was already active."
    }
    # Startuvaj servis ako ne e vo 'Running' sostojba
    if ($service.Status -ne 'Running') {
        try {
            Start-Service -Name RemoteSystemMonitorService -ErrorAction Stop
            Write-Log "Dashboard service is running."
            Send-TelegramMessage -message "⚡ Dashboard service is ✅ Running."
            $startedService = $true
        }
        catch {
            Write-Log "Failed to start the service: $($_.Exception.Message)"
            Send-TelegramMessage -message "⚠️ Failed to start the service: $($_.Exception.Message)"
        }
    }
    else {
        Write-Log "Dashboard service was already Active."
    }
    # Ako nisto novo ne se startira, a nesto bese vekje aktivno - isprati info
    if (-not $startedExe -and -not $startedService) {
        if ($proc1) {
            Send-TelegramMessage -message "⚙️ Dashboard exe was already ✅ Running."
        }
        if ($service.Status -eq 'Running') {
            Send-TelegramMessage -message "⚡ Dashboard service was already ✅ Running."
        }
    }
}

# 💻 Stop na Dashboard  (CPU, GPU, RAM, MB, Disk)
function Stop-Das {
    $stoppedSomething = $false
    # 1. Stopiraj procesot (exe)
    $proc = Get-Process -Name RemoteSystemMonitorServerControl -ErrorAction SilentlyContinue
    if ($proc) {
        $proc | Stop-Process -Force
        Write-Log "RemoteSystemMonitorServerControl process is Stopped."
        $stoppedSomething = $true
    }
    # 2. Stopiraj servisot ako postoi (ISPRAVENO IME)
    $service = Get-Service -Name RemoteSystemMonitorService -ErrorAction SilentlyContinue
    if ($service -and $service.Status -eq 'Running') {
        Stop-Service -Name RemoteSystemMonitorService -Force
        Write-Log "RemoteSystemMonitorService service is Stopped."
        $stoppedSomething = $true
    }
    # 3. Telegram poraka
    if ($stoppedSomething) {
        Send-TelegramMessage -message "📊 Dashboard is ⏹️ Stopped (process and/or service)."
    } else {
        Write-Log "Dashboard was not Active (neither process nor service)." 
        Send-TelegramMessage -message "ℹ️ Dashboard was not Active."
    }
}

# 💻 Status na Dashboard  (CPU, GPU, RAM, MB, Disk)
function Status-Das {
    $msg = ""
    # Proces status
    $proc = Get-Process -Name RemoteSystemMonitorServerControl -ErrorAction SilentlyContinue
    if ($proc) {
        $msg += "`⚙️ Process:  ✅ ACTIVE (PID: $($proc.Id))"
    } else {
        $msg += "`⚙️ Process:  ❌ Not Active."
    }
    # Servis status (ISPRAVENO IME)
    $service = Get-Service -Name RemoteSystemMonitorService -ErrorAction SilentlyContinue
    if ($service -and $service.Status -eq 'Running') {
        $msg += "`⚡ Service:  ✅ ACTIVE (Status: $($service.Status))"
    } else {
        $msg += "`⚡ Service:  ❌ Not Active."
    }
    Send-TelegramMessage -message "📊 Dashboard status: $msg"
}

# 💻 Status na NETWORK  (PING)
function Get-NetworkStatus {
    try {
        $hostname = $env:COMPUTERNAME
        # --- PING ---
        $pingResult = Test-Connection -ComputerName 8.8.8.8 -Count 1 -ErrorAction Stop
        $ip = $pingResult.Address.IPAddressToString
        $time = $pingResult.ResponseTime
        # --- LOCAL IP ---
        $local = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                 Where-Object { $_.InterfaceAlias -notlike "Loopback*" -and $_.IPAddress -notlike "169.*" } |
                 Select-Object -First 1
        $localIP = if ($local) { $local.IPAddress } else { "N/A" }
        # --- GATEWAY ---
        $gateway = (Get-NetRoute -DestinationPrefix "0.0.0.0/0" |
                    Sort-Object RouteMetric |
                    Select-Object -First 1).NextHop
        if (-not $gateway) { $gateway = "N/A" }
        # --- DNS ---
        $dnsServers = (Get-DnsClientServerAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                       Select-Object -ExpandProperty ServerAddresses) -join ", "
        if (-not $dnsServers) { $dnsServers = "N/A" }
        # --- ACTIVE ADAPTER ---
        $activeAdapter = Get-NetAdapter | Where-Object Status -eq "Up" | Select-Object -First 1
        $adapterName = if ($activeAdapter) { $activeAdapter.Name } else { "N/A" }
        $adapterType = if ($activeAdapter) { $activeAdapter.MediaType } else { "N/A" }
        # --- WIFI SSID ---
        $wifiSSID = try { 
            (netsh wlan show interfaces | Select-String '^ *SSID *: (.+)$').Matches.Groups[1].Value 
        } catch { "" }
        if (-not $wifiSSID) { $wifiSSID = "N/A" }
        # --- ALL NETWORK ADAPTERS INFO ---
		$allAdapters = Get-NetAdapter | ForEach-Object {
			$ipAddresses = (Get-NetIPAddress -InterfaceIndex $_.InterfaceIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
							Select-Object -ExpandProperty IPAddress) -join ", "
			$gw = (Get-NetRoute -InterfaceIndex $_.InterfaceIndex -DestinationPrefix "0.0.0.0/0" -ErrorAction SilentlyContinue |
				   Select-Object -First 1 -ExpandProperty NextHop)
			if (-not $gw) { $gw = "N/A" }
			# Проверка дали адаптерот е виртуелен
			$virtualRegex = 'vEthernet|WSL|Hyper-V|Virtual|VMware|VPN'
            $isVirtual = ($_.Virtual -eq $true) -or
             ($_.Name -match $virtualRegex) -or
             ($_.InterfaceDescription -match $virtualRegex)

			[PSCustomObject]@{
				Name       = $_.Name
				Status     = $_.Status
				Type       = $_.MediaType
				MAC        = $_.MacAddress
				IPs        = if ($ipAddresses) { $ipAddresses } else { "N/A" }
				Gateway    = $gw
				SpeedMbps  = if ($isVirtual) { "N/A" } else { if ($_.Speed) { [math]::Round($_.Speed / 1MB, 0) } else { "N/A" } }
			}
		}
        # --- SPEED TEST ---
        $rx = (Get-Counter '\Network Interface(*)\Bytes Received/sec').CounterSamples |
              Sort-Object CookedValue -Descending |
              Select-Object -First 1 -ExpandProperty CookedValue
        $tx = (Get-Counter '\Network Interface(*)\Bytes Sent/sec').CounterSamples |
              Sort-Object CookedValue -Descending |
              Select-Object -First 1 -ExpandProperty CookedValue

        $downloadMbps = [math]::Round(($rx * 8) / 1MB, 2)
        $uploadMbps   = [math]::Round(($tx * 8) / 1MB, 2)
        # --- OUTPUT ---
        $output = @"
🖥️ $hostname  Internet: OK
Local IP        : $localIP
Gateway         : $gateway
DNS Servers     : $dnsServers
Ping to 8.8.8.8 : $time ms ($ip)
Wi-Fi SSID      : $wifiSSID
Active Adapter  : $adapterName

"@
        # Додавање на сите адаптери
        $allAdapters | ForEach-Object {
            $output += "`n📶 Adapter: $($_.Name)
  Status   : $($_.Status)
  Type     : $($_.Type)
  MAC      : $($_.MAC)
  IPs      : $($_.IPs)
  Gateway  : $($_.Gateway)
  Speed    : $($_.SpeedMbps) Mbps
  -------------------------------------"
}
        $output += "`n🔽 Download        : $downloadMbps Mbps
🔼 Upload          : $uploadMbps Mbps`n"

        return $output
    }
    catch {
        return "⚠️ Internet: NOT WORKING!"
    }
}

##### System Ssettings #####
# Pending changes: kept in memory only, written to settings.json when Y is confirmed (sys_reset)
if ($null -eq $script:PendingSystemSettings) { $script:PendingSystemSettings = @{} }
# Settings groups shown in the menu (one group = one row with two buttons)
function Get-SystemSettingGroups {
    return @(
        @{ Id = 'cycle';   Title = '🔁 Fixed Commands In/Out';         Keys = @('FIXED_NO_BLOCK_CYCLE');                  FalseLabel = ' 🟢 In';   TrueLabel = ' 🟣 Out' }
        @{ Id = 'power';   Title = '📢 Alarm Limits Mode Test/Pro';    Keys = @('ENABLE_RESTART', 'ENABLE_SHUTDOWN');     FalseLabel = ' 🟢 Test'; TrueLabel = ' 🔵 Pro' }
        @{ Id = 'monitor'; Title = '📊 Auto Start System Monitoring';  Keys = @('AUTO_START_MONITORING');                 FalseLabel = ' 🔴 Off';  TrueLabel = ' 🟢 On'  }
        @{ Id = 'traffic'; Title = '🌍 Auto Start Traffic Monitoring'; Keys = @('TRAFFIC_MONITOR_AUTO_START');            FalseLabel = ' 🔴 Off';  TrueLabel = ' 🟢 On'  }
    )
}
# System Settings File Path
function Get-SystemSettingsFilePath {
    if (-not [string]::IsNullOrWhiteSpace($settingsPath)) { return $settingsPath }
    return (Join-Path -Path $PSScriptRoot -ChildPath "JSON\settings.json")
}
# System Settings Read
function Read-SystemSettings {
    $path = Get-SystemSettingsFilePath
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw "settings.json not found: $path"
    }
    return (Get-Content -LiteralPath $path -Raw -ErrorAction Stop |
        ConvertFrom-Json -ErrorAction Stop)
}
# System Settings Save
function Save-SystemSettings {
    param([object]$Config)
    $path = Get-SystemSettingsFilePath
    $tmp  = "$path.tmp"
    $json = $Config | ConvertTo-Json -Depth 10
    # UTF-8 without BOM, written to temp file first, then swapped in
    [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $path -Force -ErrorAction Stop
}
# System Setting Value
function Set-SystemSettingValue {
    param([object]$Config, [string]$Name, [bool]$Value)
    if ($Config.PSObject.Properties[$Name]) {
        $Config.$Name = $Value
    }
    else {
        Add-Member -InputObject $Config -NotePropertyName $Name -NotePropertyValue $Value -Force
    }
}
# Settings from file with pending (not yet saved) changes applied on top
function Get-SystemSettingsEffective {
    $cfg = Read-SystemSettings
    foreach ($k in @($script:PendingSystemSettings.Keys)) {
        Set-SystemSettingValue -Config $cfg -Name $k -Value ([bool]$script:PendingSystemSettings[$k])
    }
    return $cfg
}
# Write pending changes to settings.json and clear them
function Save-PendingSystemSettings {
    if ($script:PendingSystemSettings.Count -eq 0) { return }
    $cfg = Read-SystemSettings
    foreach ($k in @($script:PendingSystemSettings.Keys)) {
        Set-SystemSettingValue -Config $cfg -Name $k -Value ([bool]$script:PendingSystemSettings[$k])
    }
    Save-SystemSettings -Config $cfg
    $script:PendingSystemSettings.Clear()
}
# Returns 'true', 'false' or 'mixed' for a group
function Get-SystemGroupState {
    param([object]$Config, [object]$Group)
    $values = @()
    foreach ($k in $Group.Keys) {
        $values += [bool]($Config.PSObject.Properties[$k] -and $Config.$k)
    }
    if (@($values | Where-Object { $_ }).Count -eq $values.Count) { return 'true' }
    if (@($values | Where-Object { -not $_ }).Count -eq $values.Count) { return 'false' }
    return 'mixed'
}
# System State Label
function Get-SystemStateLabel {
    param([string]$State, [object]$Group)
    switch ($State) {
        'true'  { return $Group.TrueLabel }
        'false' { return $Group.FalseLabel }
        default { return "⚠️ MIXED" }
    }
}
# Build the settings menu (text + inline keyboard)
function Get-SystemSettingsView {
    param([string]$StatusLine = "")
    $cfg      = Get-SystemSettingsEffective
    $groups   = Get-SystemSettingGroups
    $keyboard = [System.Collections.Generic.List[object]]::new()
    $lines    = [System.Collections.Generic.List[string]]::new()
    $lines.Add("⚙️ System Settings")
    $lines.Add("━━━━━━━━━━━━━━━━━━━━")
    foreach ($g in $groups) {
        $state = Get-SystemGroupState -Config $cfg -Group $g
        $lines.Add("$($g.Title): $(Get-SystemStateLabel -State $state -Group $g)")
        # Title row (non-clickable)
        $titleButton = @{
            text          = $g.Title
            callback_data = "sys_noop"
        }
        [void]$keyboard.Add([object[]]@($titleButton))
        # Two buttons row: false / true labels
        $falseText = if ($state -eq 'false') { "✅  $($g.FalseLabel)" } else { $g.FalseLabel }
        $trueText  = if ($state -eq 'true')  { "✅  $($g.TrueLabel)" }  else { $g.TrueLabel }
        $falseButton = @{ text = $falseText; callback_data = "sys_set:$($g.Id):false" }
        $trueButton  = @{ text = $trueText;  callback_data = "sys_set:$($g.Id):true"  }
        # On/Off groups: On first, then Off
        if ($g.Id -in @('monitor', 'traffic')) {
            $row = @($trueButton, $falseButton)
        }
        else {
            $row = @($falseButton, $trueButton)
        }
        [void]$keyboard.Add([object[]]$row)
    }
    # Restart AutoPilot button (last row)
    $restartButton = @{
        text          = "🔄  Restart AutoPilot"
        callback_data = "sys_restart"
    }
    [void]$keyboard.Add([object[]]@($restartButton))
    $lines.Add("")
    if ([string]::IsNullOrWhiteSpace($StatusLine)) {
        $lines.Add("👉 Select a value to apply:")
    }
    else {
        $lines.Add("📋 Status: $StatusLine")
    }
    $lines.Add("")
    $lines.Add("📝 Changes will be Applied and Active after AutoPilot 🔄 Restart.")
    $Footer = "`n" + ("-" * 18) + "`n🔰 AutoPilot | Start Menu - /start"
    return @{
        Text           = ($lines -join "`n") + $Footer
        InlineKeyboard = $keyboard.ToArray()
    }
}
# Answer Telegram callback
function Send-SystemCallbackAnswer {
    param(
        [string]$CallbackQueryId,
        [string]$Text = "",
        [bool]$ShowAlert = $false
    )
    try {
        $body = @{
            callback_query_id = $CallbackQueryId
            text              = $Text
            show_alert        = $ShowAlert
        } | ConvertTo-Json -Compress
        Invoke-RestMethod `
            -Uri "https://api.telegram.org/bot$telegramBotToken/answerCallbackQuery" `
            -Method Post `
            -ContentType "application/json; charset=utf-8" `
            -Body $body `
            -ErrorAction Stop | Out-Null
    }
    catch { }
}
# Send the settings menu (command: /settings)
function System-Settings {
    param([string]$ChatId)
    if ([string]::IsNullOrWhiteSpace($ChatId)) {
        return "⚠️ Could not display settings: ChatId is empty."
    }
    try {
        $view = Get-SystemSettingsView
    }
    catch {
        return "⚠️ Could not load settings: $($_.Exception.Message)"
    }
    $payload = @{
        chat_id      = $ChatId
        text         = $view.Text
        reply_markup = @{ inline_keyboard = $view.InlineKeyboard }
    }
    try {
        $json = $payload | ConvertTo-Json -Depth 10 -Compress
        $result = Invoke-RestMethod `
            -Uri "https://api.telegram.org/bot$telegramBotToken/sendMessage" `
            -Method Post `
            -ContentType "application/json; charset=utf-8" `
            -Body $json `
            -ErrorAction Stop
        if (-not $result.ok) {
            return "⚠️ Telegram error: $($result.description)"
        }
        return $null
    }
    catch {
        return "⚠️ Could not display settings menu: $($_.Exception.Message)"
    }
}
# Restart AutoPilot from the System Settings menu: save pending changes first, then restart
function Restart-AutoPilotWithSettings {
    try {
        Save-PendingSystemSettings
    }
    catch {
        Send-TelegramMessage -message "⚠️ Could not save settings: $($_.Exception.Message)"
        return
    }
    Send-TelegramMessage -message "The AutoPilot is 🔄 Restarting..."
    Stop-WorkerScripts
    Start-Process -WindowStyle Hidden -FilePath "powershell.exe" -ArgumentList "-ExecutionPolicy Bypass -File `"$PSCommandPath`""
    Stop-Process -Id $PID
}
# Cancel from the System Settings menu: discard pending changes, nothing is saved
function Cancel-SystemSettingsRestart {
    $script:PendingSystemSettings.Clear()
}
# Handle clicks on the settings buttons
function Invoke-SystemSettingsCallback {
    param([object]$CallbackQuery)
    $data       = [string]$CallbackQuery.data
    $chatId     = [string]$CallbackQuery.message.chat.id
    $messageId  = $CallbackQuery.message.message_id
    $callbackId = $CallbackQuery.id
    # Ignore unrelated callback buttons
    if (
        $data -notmatch '^sys_noop$' -and
        $data -ne 'sys_restart' -and
        $data -notmatch '^sys_set:(cycle|power|monitor|traffic):(true|false)$'
    ) {
        return
    }
    # Authorization: keep the existing owner check
    if (
        $OwnerId -and
        [string]$CallbackQuery.from.id -ne [string]$OwnerId
    ) {
        Send-SystemCallbackAnswer -CallbackQueryId $callbackId -Text "⛔ Not authorized." -ShowAlert $true
        return
    }
    # Title buttons do nothing
    if ($data -eq 'sys_noop') {
        Send-SystemCallbackAnswer -CallbackQueryId $callbackId -Text "👇 Choose VALUE below"
        return
    }
    # Restart AutoPilot (asks for confirmation first; own key "sys_reset", not "reset")
    if ($data -eq 'sys_restart') {
        Send-SystemCallbackAnswer -CallbackQueryId $callbackId -Text "❓ Confirm: reply Y or N"
        $confirmationRequests[[int64]$chatId] = "sys_reset"
        Send-TelegramMessage -message "Are you sure you want to 🔄 RESTART the AutoPilot? Reply with Y or N." -chatId $chatId
        return
    }
    $null     = $data -match '^sys_set:(cycle|power|monitor|traffic):(true|false)$'
    $groupId  = $Matches[1]
    $newValue = ($Matches[2] -eq 'true')
    $group    = Get-SystemSettingGroups | Where-Object { $_.Id -eq $groupId } | Select-Object -First 1
    $newLabel = if ($newValue) { $group.TrueLabel } else { $group.FalseLabel }
    try {
        $cfg   = Get-SystemSettingsEffective
        $state = Get-SystemGroupState -Config $cfg -Group $group
        # Already set: avoid "message is not modified" error from Telegram
        if ($state -eq $Matches[2]) {
            Send-SystemCallbackAnswer -CallbackQueryId $callbackId -Text "ℹ️ Already $newLabel"
            return
        }
        # Only remembered in memory, written to settings.json after Y (sys_reset)
        foreach ($k in $group.Keys) {
            $script:PendingSystemSettings[$k] = $newValue
        }
    }
    catch {
        Send-SystemCallbackAnswer -CallbackQueryId $callbackId -Text "⚠️ Could not save: $($_.Exception.Message)" -ShowAlert $true
        return
    }
    $statusLine = "$($group.Title) ➤ $newLabel  🕒 $(Get-Date -Format 'HH:mm:ss')"
    try {
        $view = Get-SystemSettingsView -StatusLine $statusLine
        $editPayload = @{
            chat_id      = $chatId
            message_id   = $messageId
            text         = $view.Text
            reply_markup = @{ inline_keyboard = $view.InlineKeyboard }
        }
        $json = $editPayload | ConvertTo-Json -Depth 10 -Compress
        Invoke-RestMethod `
            -Uri "https://api.telegram.org/bot$telegramBotToken/editMessageText" `
            -Method Post `
            -ContentType "application/json; charset=utf-8" `
            -Body $json `
            -ErrorAction Stop | Out-Null
        Send-SystemCallbackAnswer -CallbackQueryId $callbackId -Text "✅ Selected: $newLabel"
    }
    catch {
        Send-SystemCallbackAnswer -CallbackQueryId $callbackId -Text "⚠️ Selected, but could not refresh the menu." -ShowAlert $true
    }
}

##### Power Graphs Function #####
# Get Power Consumption View 
function Get-PowerConsumptionView {
    $keyboard = [System.Collections.Generic.List[object]]::new()
    [void]$keyboard.Add([object[]]@(
        @{ text = "📅 Day"; callback_data = "power_graph:Day" }
        @{ text = "📅 Week"; callback_data = "power_graph:Week" }
    ))
    [void]$keyboard.Add([object[]]@(
        @{ text = "📅 Month"; callback_data = "power_graph:Month" }
        @{ text = "📅 Year"; callback_data = "power_graph:Year" }
    ))
    [void]$keyboard.Add([object[]]@(
        @{ text = "📅 All"; callback_data = "power_graph:All" }
    ))
    $footer = "`n" + ("-" * 18) + "`n🔰 AutoPilot | Start Menu - /start"
    return @{
        Text           = "📊 Graphs Power Consumption" + $footer
        InlineKeyboard = $keyboard.ToArray()
    }
}
# Power Consumption
function Power-Consumption {
    param([string]$ChatId)
    if ([string]::IsNullOrWhiteSpace($ChatId)) {
        return "⚠️ Could not display power graphs: ChatId is empty."
    }
    $view = Get-PowerConsumptionView
    $payload = @{
        chat_id      = $ChatId
        text         = $view.Text
        reply_markup = @{ inline_keyboard = $view.InlineKeyboard }
    }
    try {
        $json = $payload | ConvertTo-Json -Depth 10 -Compress
        $result = Invoke-RestMethod `
            -Uri "https://api.telegram.org/bot$telegramBotToken/sendMessage" `
            -Method Post `
            -ContentType "application/json; charset=utf-8" `
            -Body $json `
            -ErrorAction Stop
        if (-not $result.ok) {
            return "⚠️ Telegram error: $($result.description)"
        }
        return $null
    }
    catch {
        return "⚠️ Could not display power graphs: $($_.Exception.Message)"
    }
}
# Invoke Power Consumption Callback
function Invoke-PowerConsumptionCallback {
    param([object]$CallbackQuery)
    $data = [string]$CallbackQuery.data
    if ($data -notmatch '^power_graph:(Day|Week|Month|Year|All)$') {
        return
    }
    $period = $Matches[1]
    $callbackId = [string]$CallbackQuery.id
    if (
        $OwnerId -and
        [string]$CallbackQuery.from.id -ne [string]$OwnerId
    ) {
        Send-SystemCallbackAnswer `
            -CallbackQueryId $callbackId `
            -Text "⛔ Not authorized." `
            -ShowAlert $true
        return
    }
    Send-SystemCallbackAnswer `
        -CallbackQueryId $callbackId `
        -Text "📊 Generating the $period power graph."
    Send-Graph -GraphType "Power" -Period $period
}

# Temperatura CPU GPU MB DISK 
function Get-Temperatures {
    param(
        [string]$DllPath = "$PSScriptRoot\Dll\LibreHardwareMonitorLib.dll"
    )
    # Проверка дали е load DLL библиотеката
    if (-not ("LibreHardwareMonitor.Hardware.Computer" -as [type])) {
        try {
            Add-Type -Path $DllPath
        } catch {
            return "⚠️ Error: Cannot load DLL file at the path $DllPath."
        }
    }

    $computer = New-Object LibreHardwareMonitor.Hardware.Computer
    $computer.IsCpuEnabled = $true
    $computer.IsMotherboardEnabled = $true
    $computer.IsStorageEnabled = $true
    $computer.IsGpuEnabled = $true
    $computer.Open()

    $result = [System.Collections.ArrayList]::new()
    $failures = [System.Collections.ArrayList]::new()
    $motherboardTempFound = $false
    $gpuTempFound = $false

    foreach ($hardware in $computer.Hardware) {
        $hardware.Update()
        $hwTypeStr = $hardware.HardwareType.ToString()

        foreach ($sensor in $hardware.Sensors) {
            if ($sensor.SensorType -eq [LibreHardwareMonitor.Hardware.SensorType]::Temperature) {
                if (-not $sensor.Value -or $sensor.Name -match "Distance to TjMax") {
                    if (-not $sensor.Value) {
                        $null = $failures.Add("$($hardware.Name) - $($sensor.Name)")
                    }
                    continue
                }

                if ($hwTypeStr -eq "Motherboard") { $motherboardTempFound = $true }
                if ($hwTypeStr -eq "GpuAmd" -or $hwTypeStr -eq "GpuNvidia") { $gpuTempFound = $true }

                $obj = [PSCustomObject]@{
                    HardwareType = $hwTypeStr
                    HardwareName = $hardware.Name
                    Sensor       = $sensor.Name
                    TemperatureC = $sensor.Value
                }
                $null = $result.Add($obj)
            }
        }
    }

    $computer.Close()

    $output = ""

    # Редослед на прикажување
    $displayOrder = @("Cpu", "GpuAmd", "GpuNvidia", "Motherboard", "Storage")

    foreach ($type in $displayOrder) {
        $items = $result | Where-Object { $_.HardwareType -eq $type }
        if ($items.Count -gt 0) {
            switch ($type) {
                "Cpu"         { $output += "`n🔲 CPU Temp:`n" }
                "GpuAmd"      { $output += "`n🏼 GPU Temp AMD:`n" }
                "GpuNvidia"   { $output += "`n🏼 GPU Temp NVIDIA:`n" }
                "Motherboard" { $output += "`n🏿 Motherboard Temp:`n" }
                "Storage"     { $output += "`n💾 Disk Temp:`n" }
                default       { $output += "`n[$type]`n" }
            }

            foreach ($item in $items) {
            if ($type -eq "Storage") {
                $name = "$($item.HardwareName)"
                $output += " $name - $($item.Sensor): $([math]::Round($item.TemperatureC, 2)) °C`n"
            } else {
                $output += " $($item.HardwareName) - $($item.Sensor): $([math]::Round($item.TemperatureC, 2)) °C`n"
            }
        }
    }
}
    if (-not $motherboardTempFound) {
        $output += "`nℹ️ Status: Cannot measure Motherboard temperature.`n"
    }
    if (-not $gpuTempFound) {
        $output += "`nℹ️ Status: GPU temperature not found (possibly no graphics card or sensor).`n"
    }

    if ($failures.Count -gt 0) {
        $output += "`nℹ Some sensors could not be measured:`n"
        foreach ($fail in $failures) {
            $output += " - $fail`n"
        }
    }

    return $output.Trim()
}

# Alarm za CPU GPU MB DISK RAM Temp Load
function Check-TemperatureAndNotify {
    $tempData = Get-Temperatures | Out-String

    # ==== Флагови и списоци ====
    $cpuExceeded = @(); $diskExceeded = @(); $mbExceeded = @(); $gpuExceeded = @()
    $cpuFound = $false; $diskFound = $false; $mbFound = $false; $gpuFound = $false
    $criticalTriggered = $false
    $criticalReasons = @()
    $msg = ""
	
    # ==== Парсирање температури ====
    foreach ($line in $tempData -split "`n") {
        # CPU
        if ($line -match "CPU.*:\s*([\d\.]+)") {
        $cpuFound = $true
        $temp = [double]$matches[1]
        # Проверка дали температурата го надминува обичниот алармски лимит
        if ($temp -gt $cpuLimit) {
            $cpuExceeded += $line
        }
        # Проверка дали температурата го надминува критичниот алармски лимит
        if ($temp -gt $cpuTempCriticalLimit) {
            $criticalTriggered = $true
            $criticalReasons += "CPU: $($temp)°C (Limit: $($cpuTempCriticalLimit) °C)"
           }
        }
		# Disk (isklucuvaj CPU/GPU/Mainboard liniji)
        elseif ($line -match "^(?!.*(CPU|GPU|Mainboard)).*Temperature:\s*([\d\.]+)") {
            $diskFound = $true
            $temp = [double]$matches[2]
            if ($line -match "^(.+?):") { $name = $matches[1].Trim() } else { $name = "Disk" }
            if ($temp -gt $diskLimit) { $diskExceeded += "● ${name}: $($temp)°C" }
            if ($temp -gt $diskTempCriticalLimit) {
                $criticalTriggered = $true
                $criticalReasons += "Disk ● ${name}: $($temp)°C (Limit: $($diskTempCriticalLimit) °C)"
            }
        }
		# Maticna
        elseif ($line -match "(ASUS|Mainboard).*:\s*([\d\.]+)") {
            $mbFound = $true
            $temp = [double]$matches[2]
            if ($line -match "^(.+?):") { $name = $matches[1].Trim() } else { $name = "Motherboard" }
            if ($temp -gt $mbLimit) { $mbExceeded += "${name}: $($temp)°C" }
            if ($temp -gt $mbTempCriticalLimit) {
                $criticalTriggered = $true
                $criticalReasons += "${name}: $($temp)°C (Limit: $($mbTempCriticalLimit) °C)"
            }
        }
		# GPU
        elseif ($line -match "(GPU|NVIDIA|Radeon).*:\s*([\d\.]+)") {
            $gpuFound = $true
            $temp = [double]$matches[2]
            if ($line -match "^(.+?):") { $name = $matches[1].Trim() } else { $name = "GPU" }
            if ($temp -gt $gpuLimit) { $gpuExceeded += "● ${name}: $($temp)°C" }
            if ($temp -gt $gpuTempCriticalLimit) {
                $criticalTriggered = $true
                $criticalReasons += "● ${name}: $($temp)°C (Limit: $($gpuTempCriticalLimit) °C)"
            }
        }
    }

    # ==== RAM & CPU Load ==== 
    # Uzimanje trenutnog RAM Usage
    $ramUsage = (Get-WmiObject Win32_OperatingSystem).TotalVisibleMemorySize - (Get-WmiObject Win32_OperatingSystem).FreePhysicalMemory
    $ramUsagePercent = [math]::Round(($ramUsage / (Get-WmiObject Win32_OperatingSystem).TotalVisibleMemorySize) * 100, 2)

    # Uzimanje trenutnog CPU Load
    $cpuLoad = (Get-Counter '\Processor(_Total)\% Processor Time').CounterSamples.CookedValue

    # Alarm vrednosti (bez limiti u običnom alarmu, samo brojke)
    if ($ramUsagePercent -gt $ramUsageAlarmLimit) {
        $msg += "🎟 RAM Load: $($ramUsagePercent)%`n"
    }
    if ($cpuLoad -gt $cpuLoadAlarmLimit) {
        $msg += "🔲 CPU Load: $([math]::Round($cpuLoad,2))%`n"
    }

    # Kritični alarmi (sa limitima samo ovde)
    if ($ramUsagePercent -gt $ramUsageCriticalLimit) {
        $criticalTriggered = $true
        $criticalReasons += "🎟 RAM Load: $($ramUsagePercent)% (Limit: $ramUsageCriticalLimit%)`n"
    }
    if ($cpuLoad -gt $cpuLoadCriticalLimit) {
        $criticalTriggered = $true
        $criticalReasons += "🔲 CPU Load: $([math]::Round($cpuLoad,2))% (Limit: $cpuLoadCriticalLimit%)`n"
    }
	
	# Vreme na izvrsuvanje na Alarmite
	$alarmTime = Get-Date -Format '🕒 HH:mm:ss  📆 dd-MM-yyyy'
	 
    # ==== Обична аларм порака (без критични лимити) ====
    if ($cpuExceeded -or $diskExceeded -or $mbExceeded -or $gpuExceeded -or $msg) {
        $msg = "🔵🔵🔵  ALARM: Temperature or Load Exceeded! ($alarmTime)`n`n" + $msg

        if ($cpuExceeded) { $msg += "🔲 CPU Temp:`n" + ($cpuExceeded -join "`n") + "`n`n" }
        if ($diskExceeded) { $msg += "💾 Disk Temp:`n" + ($diskExceeded -join "`n") + "`n`n" }
        if ($mbExceeded) { $msg += "🏿 Motherboard Temp:`n" + ($mbExceeded -join "`n") + "`n`n" }
        if ($gpuExceeded) { $msg += "🏼 GPU Temp:`n" + ($gpuExceeded -join "`n") + "`n`n" }

        if (-not $cpuFound) { $msg += "🔲 CPU temperature is not being measured.`n" }
        if (-not $diskFound) { $msg += "💾 Disk temperature is not being measured.`n" }
        if (-not $mbFound) { $msg += "🏿 Motherboard temperature is not being measured.`n" }
        if (-not $gpuFound) { $msg += "🏼 GPU temperature is not being measured.`n" }
    }

# ==== Критичен аларм (само тука ги прикажуваме критичните лимити) ====
if ($criticalTriggered) {
    $critMsg = "`n🔴🔴🔴  SECURITY ALARM: System Protection Activate! ($alarmTime)`n"

# Проверка на времето
$currentHour = (Get-Date).Hour
$actionMessage = ""

# Poverka za Restart ili Shutdown
$shouldRestart = $false
$shouldShutdown = $false

# Ако е помеѓу 11:00 и 13:00, изврши рестарт
if ($currentHour -ge 11 -and $currentHour -lt 13) { #(($currentHour -ge 15 -and $currentHour -lt 23) -or ($currentHour -ge 23 -and $currentHour -lt 24) -or ($currentHour -ge 0 -and $currentHour -lt 6)) Full Code 
    $actionMessage = "🔄 System is *RESTART* due to the following Exceedances:`n`n"
	$shouldRestart = $true
} 
# Ако е помеѓу 18:00 и 20:00, изврши рестарт
elseif ($currentHour -ge 18 -and $currentHour -lt 20) {
    $actionMessage = "🔄 System is *RESTART* due to the following Exceedances:`n`n"
	$shouldRestart = $true
}
# Ако е помеѓу 22:00 и 23:00, изврши рестарт
elseif ($currentHour -ge 22 -and $currentHour -lt 23) {
    $actionMessage = "🔄 System is *RESTART* due to the following Exceedances:`n`n"
	$shouldRestart = $true
} 
# Ако е помеѓу 00:00 и 24:00, изврши исклучување
else {
    $actionMessage = "⛔ System is *SHUTDOWN* due to the following Exceedances:`n`n"
	$shouldShutdown = $true
}
# Додавање на соодветното известување за рестарт или исклучување
$critMsg += $actionMessage

    # Иницијализација на групи со ASCII keys
    $groups = @{
        "CPU" = @()
        "Disk" = @()
        "Motherboard" = @()
        "GPU" = @()
        "RAM" = @()
        "CPU Load" = @()
        "Others" = @()
    }

    foreach ($reason in $criticalReasons) {
        if ($reason -match "^CPU Load\b") {
            $groups["🔲 CPU Load"] += $reason
        } elseif ($reason -match "^CPU\b") {
            $groups["🔲 CPU"] += @($reason)
        } elseif ($reason -match "^Disk") {
            $groups["💾 Disk"] += @($reason)
        } elseif ($reason -match "Motherboard") {
            $groups["🏿 Motherboard"] += @($reason)
        } elseif ($reason -match "GPU") {
            $groups["🏼 GPU"] += @($reason)
        } elseif ($reason -match "^RAM") {
            $groups["🎟️ RAM"] += @($reason)
        } else {
            $groups["📈 Load"] += $reason
        }
    }

    foreach ($key in $groups.Keys) {
        if ($groups[$key].Count -gt 0) {
            $critMsg += "${key}:`n"
            foreach ($item in $groups[$key]) {
                $critMsg += "$item`n"
            }
			$critMsg += "`r`n"
        }
    }

    # Запиши во текстуална датотека (предполагам $logPath е валиден пат)
    $critLogEntry = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') - ⚠️ SECURITY ALARM activated:`n" + ($criticalReasons -join "`n") + "`n"
    Add-Content -Path $logPath -Value $critLogEntry -Encoding UTF8
    # Пауза 2 секунди за да се осигура запишување на лог
    Start-Sleep -Seconds 2
    Write-Log "The 🖥️ System would be 🔄 Restarted or ⛔ Shut down at this moment."
    
    if ($msg) {
        $msg += "`n" + $critMsg
    } else {
        $msg = $critMsg
    }

    Write-Host "`n==================== ⚠️ SECURITY ALARM ⚠️ ============================================" -ForegroundColor Red
	Write-Host $msg -ForegroundColor DarkYellow
	Write-Host "======================================================================================`n" -ForegroundColor Red
    Send-TelegramMessage -message $msg
    Start-Sleep -Seconds 15
    # === Изврши реална команда ===
    if ($shouldRestart) {
       Invoke-Expression $restartCmd
    } elseif ($shouldShutdown) {
       Invoke-Expression $shutdownCmd
    }
}
    elseif ($msg) {
    # Ако има само аларм порака, испрати ја
	Write-Host "`n========================= 📢 ALARM 📢 ===========================================" -ForegroundColor Cyan
	Write-Host $msg -ForegroundColor Yellow
	Write-Host "=================================================================================`n" -ForegroundColor Cyan
    Send-TelegramMessage -message $msg
    }
}  

# LOAD STATISTIC FROM LibreHardwareMonitiorLib.dll
function Get-LoadOnlyHardwareData {
    Add-Type -Path "$PSScriptRoot\Dll\HidSharp.dll"
    Add-Type -Path "$PSScriptRoot\Dll\LibreHardwareMonitorLib.dll"
    $computer = New-Object LibreHardwareMonitor.Hardware.Computer
    $computer.IsCpuEnabled = $true
    $computer.IsGpuEnabled = $true
    $computer.IsMemoryEnabled = $true
    $computer.IsMotherboardEnabled = $true
    $computer.IsControllerEnabled = $true
    $computer.IsNetworkEnabled = $true
    $computer.IsStorageEnabled = $true
    $computer.Open()
    $hardwareList = @()
    foreach ($hardware in $computer.Hardware) {
        $hardware.Update()
        $loadSensors = $hardware.Sensors | Where-Object { $_.SensorType -eq "Load" }
        if ($loadSensors.Count -gt 0) {
            $text = "🔹 $($hardware.Name) - $($hardware.HardwareType)`n"
            foreach ($sensor in $loadSensors) {
                $value = if ($sensor.Value -ne $null) { "{0:N1}%" -f $sensor.Value } else { "N/A" }
                $text += " ● $($sensor.Name): $value`n"
            }
            $text += "`n"
            $hardwareList += $text
        }
    }
    $computer.Close()
    # Telegram limit = 4096
    $maxLength = 4000
    $messages = @()
    $currentMessage = "⚙️ LibreHardwareMonitor Load:`n`n"
    foreach ($item in $hardwareList) {
        if (($currentMessage.Length + $item.Length) -gt $maxLength) {
            $messages += $currentMessage
            $currentMessage = ""
        }
        $currentMessage += $item
    }
    if ($currentMessage.Length -gt 0) {
        $messages += $currentMessage
    }
    return $messages
}

# DATA STATISTIC FROM LibreHardwareMonitiorLib.dll
function Get-NonLoadHardwareData {
    Add-Type -Path "$PSScriptRoot\Dll\HidSharp.dll"
    Add-Type -Path "$PSScriptRoot\Dll\LibreHardwareMonitorLib.dll"
    $computer = New-Object LibreHardwareMonitor.Hardware.Computer
    $computer.IsCpuEnabled = $true
    $computer.IsGpuEnabled = $true
    $computer.IsMemoryEnabled = $true
    $computer.IsMotherboardEnabled = $true
    $computer.IsControllerEnabled = $true
    $computer.IsNetworkEnabled = $true
    $computer.IsStorageEnabled = $true
    $computer.Open()
    $hardwareList = @()
    foreach ($hardware in $computer.Hardware) {
        $hardware.Update()
        $otherSensors = $hardware.Sensors | Where-Object { $_.SensorType -ne "Load" }
        if ($otherSensors.Count -gt 0) {
            $text = "🔸 $($hardware.Name) - $($hardware.HardwareType)`n"
            foreach ($sensor in $otherSensors) {
                $value = if ($sensor.Value -ne $null) { "{0:N2}" -f $sensor.Value } else { "N/A" }
                $text += " ● $($sensor.SensorType): $($sensor.Name) = $value`n"
            }
            $text += "`n"
            $hardwareList += $text
        }
    }
    $computer.Close()
    # Telegram limit = 4096
    $maxLength = 4000
    $messages = @()
    $currentMessage = "⚙️ LibreHardwareMonitor Data:`n`n"
    foreach ($item in $hardwareList) {
        if (($currentMessage.Length + $item.Length) -gt $maxLength) {
            $messages += $currentMessage
            $currentMessage = ""
        }
        $currentMessage += $item
    }
    if ($currentMessage.Length -gt 0) {
        $messages += $currentMessage
    }
    return $messages
}

# TASK Enabled Disabled Status
function Manage-PiScheduledTasks {
    param(
        [ValidateSet("enable", "disable", "status")]
        [string]$Action
    )
    try {
        # AutoPilot scheduled task (прилагоди ако името/патеката се различни)
        $taskName = "AutoPilot"
        $taskPath = "\"
        $task = Get-ScheduledTask -TaskName $taskName -TaskPath $taskPath -ErrorAction SilentlyContinue
        if (-not $task) {
            return " *Auto-Start on AutoPilot does not exist ⚠️ (scheduled task is not created)."
        }
        switch ($Action) {
            "disable" {
                Disable-ScheduledTask -TaskName $taskName -TaskPath $taskPath -ErrorAction SilentlyContinue | Out-Null
                return " *Auto-Start for AutoPilot task is Disabled ⛔ (Turned Off)."
            }
            "enable" {
                Enable-ScheduledTask -TaskName $taskName -TaskPath $taskPath -ErrorAction SilentlyContinue | Out-Null
                return " *Auto-Start for AutoPilot task is Enabled ✅ (Turned On)."
            }
            "status" {
                $state = if ($task.State -eq "Disabled") { "Disabled ⛔ (Turned Off)" } else { "Enabled ✅ (Turned On)" }
                return " *Auto-Start for AutoPilot task status: $state."
            }
        }
    } catch {
        return "⚠️ Error in processing AutoPilot scheduled task: $_"
    }
}

# 📨 Send-LongTelegramLog - limitot na Telegram (4096 znaci)
function Send-LongTelegramLog {
    param(
        [Parameter(Mandatory)][string]$Header,
        [string[]]$Lines,
        [int]$MaxLength = 3800
    )
    $pieces = New-Object System.Collections.Generic.List[string]
    foreach ($line in $Lines) {
        $text = [string]$line
        if ($text.Length -le $MaxLength) {
            $pieces.Add($text)
        }
        else {
            for ($i = 0; $i -lt $text.Length; $i += $MaxLength) {
                $pieces.Add($text.Substring($i, [math]::Min($MaxLength, $text.Length - $i)))
            }
        }
    }
    $current = $Header
    foreach ($piece in $pieces) {
        if (($current.Length + 1 + $piece.Length) -gt $MaxLength) {
            Send-TelegramMessage -message $current
            Start-Sleep -Milliseconds 300
            $current = $piece
        }
        else {
            $current += "`n$piece"
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($current)) {
        Send-TelegramMessage -message $current
    }
}

# 📝 AUTOPILOT log (55 posledni linii)
function Autopilot-Log {
    $logDate = Get-Date -Format 'yyyy-MM-dd'
    $logFile = "$Global:logFolder\autopilot_$logDate.txt"

    if (Test-Path $logFile) {
        $logLines = @(Get-Content -Path $logFile -Tail 55 -Encoding UTF8)
        Send-LongTelegramLog -Header "📝 Last 55 lines from the AUTOPILOT log:" -Lines $logLines
    } else {
        Send-TelegramMessage -message "📝 The AUTOPILOT log file for today does not exist."
    }
}

# 📝 MONITORING log (55 posledni linii)
function Monitoring-Log {
    $monitoringDate = Get-Date -Format 'yyyy-MM-dd'
    $monitoringLogFile = "$Global:monitoringLogsFolder\monitoring_$monitoringDate.txt"

    if (Test-Path $monitoringLogFile) {
        $logLines = @(Get-Content -Path $monitoringLogFile -Tail 55 -Encoding UTF8)
        Send-LongTelegramLog -Header "📝 Last 55 lines from the MONITORING log:" -Lines $logLines
    } else {
        Send-TelegramMessage -message "📝 The MONITORING log file for today does not exist."
    }
}

# 📝 DATA log (55 posledni linii)
function Data-Log {
    $dataDate = Get-Date -Format 'yyyy-MM-dd'
    $dataLogFile = Join-Path $Global:dataLogFolder "audit_$dataDate.txt"

    if (Test-Path -LiteralPath $dataLogFile) {
        $logLines = @(Get-Content -LiteralPath $dataLogFile -Tail 55 -Encoding UTF8)
        Send-LongTelegramLog -Header "📝 Last 55 lines from the DATA log:" -Lines $logLines
    } else {
        Write-Host "The file was not found!"
        Send-TelegramMessage -message "📝 The DATA log file for today does not exist."
    }
}

# 📝 UPDATER log (55 posledni linii)
function Update-Log {
    $logFile = $Global:updaterLogFile  # Updater.log

    if (Test-Path -LiteralPath $logFile) {
        $logLines = @(Get-Content -LiteralPath $logFile -Tail 55 -Encoding UTF8)
        Send-LongTelegramLog -Header "📝 Last 55 lines from the UPDATER log:" -Lines $logLines
    } else {
        Write-Host "The UPDATER log file was not found!"
        Send-TelegramMessage -message "📝 The Updater log file does not exist."
    }
}

# 📝 PROCESS MANAGER log (55 posledni linii)
function Process-Log {
    $currentDate = Get-Date -Format 'yyyy-MM-dd'
    $logFile = Join-Path $Global:processManagerLogsFolder "ProcessLog_$currentDate.log"

    if (Test-Path -LiteralPath $logFile -PathType Leaf) {
        $logLines = @(Get-Content -LiteralPath $logFile -Tail 55 -Encoding UTF8)
        $logContent = $logLines -join "`n"
        if ([string]::IsNullOrWhiteSpace($logContent)) {
            Send-TelegramMessage -message "📝 The PROCESS MANAGER log is empty."
        }
        else {
            Send-LongTelegramLog -Header "📝 Last 55 lines from the PROCESS MANAGER log:" -Lines $logLines
        }
    }
    else {
        Write-Host "The PROCESS MANAGER log file was not found: $logFile"
        Send-TelegramMessage -message "📝 The Process Manager audit log does not exist."
    }
}

##### GRAPHS LOAD TEMP DISK #####
function Send-Graph {
    param(
        [Parameter(Mandatory)]
        [ValidateSet("Load","Temp","Disk","Power","Table")]
        [string]$GraphType,   # Load, Temp, Disk, Power, Table

        [Parameter(Mandatory)]
        [ValidateSet("Day","Week","Month","Year","All")]  # Додадено "All"
        [string]$Period       # Day, Week, Month, Year, All
    )
    # Динамично формирање на името на функцијата, пример: Generate-LoadGraph-Day или Generate-TableGraph-Week
    $functionName = "Generate-$GraphType" + "Graph-" + $Period
    Write-Host "Calling function: $functionName"

    # Проверка дали постои таа функција
    if (-not (Get-Command $functionName -ErrorAction SilentlyContinue)) {
        $msg = "⚠️ Function '$functionName' does not exist."
        Write-Host $msg
        Send-TelegramMessage -message $msg
        return
    }
    # Повик на функцијата за генерирање графикон или табела
    try {
        $result = & $functionName
    }
    catch {
        $msg = "⚠️ Error during execution of '$functionName': $($_.Exception.Message)"
        Write-Host $msg
        Send-TelegramMessage -message $msg
        return
    }
    # Подготовка на caption за Telegram
    $now = Get-Date
    $periodInfo = $now.ToString("dddd, dd MMMM yyyy", [System.Globalization.CultureInfo]::GetCultureInfo("en-EN"))
    $caption = "⚙️ Command: /$($GraphType.ToLower())_$($Period.ToLower())`n" +
               "📆 Period: $periodInfo`n🕒 Time: $($now.ToString('HH:mm:ss'))" +
               "`n" + ("-" * 18) + "`n🔰 AutoPilot | Start Menu - /start"

    # Определи патека до PNG фајлот (графикон или табела)
    if ($result -is [string]) {
        $photoPath = $result
    }
    elseif ($result -is [hashtable]) {
        $photoPath = $null
        foreach ($key in $result.Keys) {
            if ($key -match 'Graph$' -or $key -match 'Table$' -or $key -match 'Output$') {
                $photoPath = $result[$key]
                break
            }
        }
    }
    else {
        $photoPath = $null
    }
    # Проверка дали PNG фајлот постои
    if (-not $photoPath -or -not (Test-Path $photoPath)) {
        $msg = "ℹ️ CSV file not found for '$GraphType' for the period '$Period'."
        Write-Host $msg
        Send-TelegramMessage -message $msg
        return
    }
    # Испрати PNG (табела или графикон)
    Write-Host " Image sent: $photoPath"
    Send-TelegramPhoto -photoPath $photoPath -caption $caption
}

# ALL COMMANDS #
function Show-HelpMenu {
    $msg = @"
🔰 START MENU:

 🛡️ Defender:
🔶/def1  Stop Real-Time 
🔶/def2  Start Real-Time 
🔶/def3  Status Real-Time  
🔶/def4  Tamper Protection  
🔶/def5  Start Tamper Protection  

 👷 Pi Network:
🔷/pi1  Start Pi Node
🔷/pi2  Status Pi Node 
🔷/pi3  Stop Pi Node  
🔷/pi4  Restart Pi Node 
🔷/pi5  Disable Pi Node 
🔷/pi6  Clear Pi Node Cache

 🐳 Docker:
🔷/docker1  Star Pi Node  
🔷/docker2  Stop Pi Node  
🔷/docker3  Restart Pi Node  
🔷/docker4  Status Pi Node 
🔷/docker5  Start Docker 
🔷/docker6  Restart Docker
🔷/docker7  Stop Docker
🔷/docker8  Status Docker
🔷/docker9  Clear Cache Docker 
🔷/docker10  Clear Temp Folder

 🗑️ Cleaner:
🔶/cleaner1  Status Hibernation 
🔶/cleaner2  Stop Hibernation 
🔶/cleaner3  Clear Windows Temp 
🔶/cleaner4  Clear AppData Temp
🔶/cleaner5  Clear SoftwareDistribution 
🔶/cleaner6  Clear Prefetch
🔶/cleaner7  Disk Cleanup  
🔶/cleaner8  Clear Temp for All Users 
🔶/cleaner9  Clear Temp for User 
🔶/cleaner10  Total Clean 
🔶/cleaner11  Status 
🔶/cleaner12  Clean Registry  

 📶 Network:
🔷/net1  Connect to WiFi 1
🔷/net2  Connect to WiFi 2
🔷/net3  TASK (Switch WiFi 1 to WiFi 2)
🔷/net4  TASK (Switch WiFi 2 to WiFi 1)
🔷/net5  Show TASK
🔷/net6  Delete TASK
🔷/net7  Network Log
🔷/net8  Network Status
🔷/net9  Network Restart
🔷/net10  Network Check

 🌍 Net Traffic:
🔷/net_monitoring1  Net Monitoring Start 
🔷/net_monitoring2  Net Monitoring Stop
🔷/net_monitoring3  Net Monitoring Status
🔷/net_monitoring4  Net CSV File
🔷/net_monitoring5  Net Traffic Statistic
🔷/net_monitoring6  Net Traffic Log
🔷/net_monitoring7  Net Monitor Open
🔷/net_monitoring8  Net Monitor Exit

 ⚙️ System:
🔷/system_status  System Status
🔷/system_settings  System Settings
🔷/ping  Network
🔷/autopilot_log  AP Log
🔷/process_log  PCC Log
🔷/data_log  Data Log
🔷/update_log  AP Update Log
🔷/temp  Temperature System
🔷/power  Power Consumption
🔷/hardware_load  LHM Load
🔷/hardware_data  LHM Data 
🔷/monitor_open  System Monitor Open
🔷/monitor_exit  System Monitor Exit
🔷/dashboard_open  Dashboard Open
🔷/dashboard_exit  Dashboard Exit
🔷/commands_list  All Commands
🔷/pause  Pause AP
🔷/resume  Resume AP
🔷/stop  Stop AP
🔷/status  Status AP
🔷/reset  Restart AP
🔷/hide  Hide AP CMD 
🔷/show  Show AP CMD
🔷/visible_status  AP CMD Status
🔷/process_start  Start PCC
🔷/process_stop  Stop PCC
🔷/process_status  Status PCC
🔷/autostart_enable  Auto-Start Enable
🔷/autostart_disable  Auto-Start Disable
🔷/autostart_status  Auto-Start Status
🔷/restart  Restart PC
🔷/shutdown  Shutdown PC 

 🖥️ Recording:
🔶/screen  Desktop Screenshot
🔶/record  Desktop Recording
🔶/rec_start  Start Recording
🔶/rec_stop  Stop Recording
🔶/data  Recordings Video Storage

 📸 Camera:
🔶/cam_start  Start Camera 
🔶/cam_stop  Stop Camera
🔶/data  Camera Video Storage

 👨🏻‍💻 System Monitoring:
🔷/monitoring_start  Start Monitoring
🔷/monitoring_stop  Stop Monitoring
🔷/monitoring_status  Status Monitoring
🔷/monitoring_log  Monitoring Log

 📊 Graph Load:
🔷/load_day  Load Day 
🔷/load_week  Load Week   
🔷/load_month  Load Month
🔷/load_year  Load Year 
🔷/load_all  Load All 

 📊 Graph Temperature:
🔷/temp_day  Temperature Day        
🔷/temp_week  Temperature Week       
🔷/temp_month  Temperature Month     
🔷/temp_year  Temperature Year
🔷/temp_all  Temperature All 

 📊 Graph Disk Load:
🔷/disk_day  Disk Load Day
🔷/disk_week  Disk Load Week
🔷/disk_month  Disk Load Month
🔷/disk_year  Disk Load Year
🔷/disk_all  Disk Load All 

 📊 Table Net Traffic:
🔷/table_day  Net Traffic Day
🔷/table_week  Net Traffic Week
🔷/table_month  Net Traffic Month
🔷/table_year  Net Traffic Year
🔷/table_all  Net Traffic All 

 📱 Third-party App:
🔷/teamviewer_start  Start TW
🔷/teamviewer_stop  Stop TW 
🔷/teamviewer_status  Status TW
🔷/das_start  Start Dashboard
🔷/das_stop  Stop Dashboard 
🔷/das_status  Status Dashboard

 📟 Vlc Player:
🔶/vlc_play  Play Vlc
🔶/vlc_stop  Stop Vlc
🔶/vlc_next  Next 
🔶/vlc_prev  Prew
🔶/vlc_list  Play List
🔶/vlc_status  Status Vlc
"@
    return $msg
}
 
# Reset/Stop Show/Hide Script - AutoPilot
$StopFlagFile = Join-Path $PSScriptRoot "Autopilot_Data\Traffic_Logs\TrafficMonitor_Stop.flag"
$Global:monitorLogFolder = "$PSScriptRoot\Autopilot_Data\Traffic_Logs"
if (-not (Test-Path $Global:monitorLogFolder)) { New-Item $Global:monitorLogFolder -ItemType Directory | Out-Null }

$currentDate = Get-Date -Format 'yyyy-MM-dd'
$Global:monitorLogFile = Join-Path $Global:monitorLogFolder "traffic_$currentDate.txt"
if (-not (Test-Path $Global:monitorLogFile)) { New-Item $Global:monitorLogFile -ItemType File | Out-Null }

function Stop-WorkerScripts {
    $timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
	# STOP ALL FFMPEG.EXE PROCESSES
	$ffmpegStopped = @()
	$ffmpegErrors  = @()
	try {
		$ffmpegProcesses = @(Get-Process -Name "ffmpeg" -ErrorAction SilentlyContinue)
		foreach ($ff in $ffmpegProcesses) {
			$ffmpegPID = $ff.Id
			try {
				Stop-Process -Id $ffmpegPID -Force -ErrorAction Stop
				$ffmpegStopped += "🎬 PID $ffmpegPID stopped by AutoPilot."
			} catch {
				$ffmpegErrors += "⚠️ PID $ffmpegPID could not be stopped: $($_.Exception.Message)"
			}
		}
	} catch {
		$ffmpegErrors += "⚠️ FFMPEG process enumeration error: $($_.Exception.Message)"
	}
	# LOG FFMPEG.EXE PROCESSES
	$ffmpegMessageLines = @()
	if ($ffmpegStopped.Count -gt 0) {
		$ffmpegMessageLines += "⛔ AutoPilot Stop/Restart: stopped $($ffmpegStopped.Count) ffmpeg.exe process(es)."
		$ffmpegMessageLines += $ffmpegStopped
	}
	if ($ffmpegErrors.Count -gt 0) {
		$ffmpegMessageLines += $ffmpegErrors
	}
	if ($ffmpegMessageLines.Count -gt 0) {
		foreach ($line in $ffmpegMessageLines) {
			try { Write-Log $line } catch {}
		}
	}
	# STOP TrafficMonitorWorker.ps1
    $trafficProc = Get-CimInstance Win32_Process | Where-Object {
        $_.Name -eq "powershell.exe" -and $_.CommandLine -like "*TrafficMonitorWorker.ps1*"
    }
    if ($trafficProc) {
        foreach ($p in $trafficProc) {
            try { Stop-Process -Id $p.ProcessId -Force } catch {}
        }
        $stopFlagFolder = Split-Path $StopFlagFile
        if (-not (Test-Path $stopFlagFolder)) {
            New-Item -Path $stopFlagFolder -ItemType Directory | Out-Null
        }
        Set-Content -Path $StopFlagFile -Value $timestamp -Encoding UTF8
		Add-Content -Path $Global:monitorLogFile -Value "[${timestamp}] TrafficMonitorWorker IS STOPPED due to AutoPilot Restart/Stop.. Time: $timestamp"
    }
	# STOP SystemMonitorWorker.ps1
    $systemProc = Get-CimInstance Win32_Process | Where-Object {
        $_.Name -eq "powershell.exe" -and $_.CommandLine -like "*SystemMonitorWorker.ps1*"
    }
    if ($systemProc) {
        foreach ($p in $systemProc) {
            try { Stop-Process -Id $p.ProcessId -Force } catch {}
        }
        $monitoringStopFlag = Join-Path $Global:monitoringLogsFolder "monitoring_stop.flag"
        Set-Content -Path $monitoringStopFlag -Value $timestamp -Encoding UTF8
        Write-MonitoringLog "SystemMonitorWorker IS STOPPED due to AutoPilot Restart/Stop. Time: $timestamp"
    }
    # STOP File.exe 
    $cameraExePath = Join-Path $PSScriptRoot "FileStorage.exe"
    if (Test-Path $cameraExePath) {
        $cameraProcs = Get-Process -Name "FileStorage" -ErrorAction SilentlyContinue |
            Where-Object { $_.Path -eq $cameraExePath }
        foreach ($cam in $cameraProcs) {
            try {
                Stop-Process -Id $cam.Id -Force
                Add-Content -Path $Global:monitorLogFile -Value "[${timestamp}] FileStorage.exe process $($cam.Id) is STOPPED."
            } catch {}
        }
    }
}

# ⚙️ Funkcija za procesiranje na manuelni Telegram komandi
function Process-ManualCommands {
    param(
        [ref]$lastUpdateId
    )
    if (-not $global:confirmationRequests) {
        $global:confirmationRequests = @{}
    }
    $updates = Get-Updates -offset ($lastUpdateId.Value + 1)
    foreach ($update in $updates) {
		# Handle VLC station button / System-Settings button
		if ($update.callback_query) {
			Invoke-VLCStationCallback -CallbackQuery $update.callback_query # Vlc Play List
			Invoke-SystemSettingsCallback -CallbackQuery $update.callback_query # System-Settings
			Invoke-PowerConsumptionCallback -CallbackQuery $update.callback_query # Power-Consumption
			continue
		}
        if (-not ($update.message -and $update.message.text)) {
            continue
        }
        # 🛡️ SECURITY GATE 
		# Private chat
		if ($update.message.chat.type -ne "private") {
			Write-Log "🛡️ AUDIT: Message from non-private chat | 📝 ChatType=$($update.message.chat.type) | 🆔 ChatId=$($update.message.chat.id)"
			$lastUpdateId.Value = $update.update_id
			continue
		}
		# Chat OWNER
		$userId = $update.message.from.id
		if ($userId -ne $OwnerId) {

		$chatId = $update.message.chat.id
		$now = Get-Date
		# 📜 AUDIT LOG 
		Write-Log "🛡️ AUDIT: Unauthorized Manuel Message: Unauthorized Access | 👨‍💼 UserId=$userId | 🆔 ChatId=$chatId | 📨 Message='$($update.message.text)'"
		Write-Log "Access to Chat is ⛔ Forbidden."
		# 🔔 ALARM (rate-limited)
		if (
			-not $global:LastAuditAlert.ContainsKey($userId) -or
			($now - $global:LastAuditAlert[$userId]).TotalMinutes -ge 3
		) {
			Send-TelegramMessage -message @"
🛡️ SECURITY ALERT 🛡️
Unauthorized Access Attempt!

👨‍💼 UserId: $OwnerId
🆔 ChatId: $chatId
📨 Message: $($update.message.text)
🕒 Time: $now
"@
        Write-Host "🛡️ SECURITY ALERT - Unauthorized Manuel Message 🛡️`nUnauthorized Access Attempt!`n`n🙍 UserId: $OwnerId`n🆔 ChatId: $chatId`n📨 Message: $($update.message.text)`n🕒 Time: $now" -ForegroundColor Red
		$global:LastAuditAlert[$userId] = $now
		}
		# 🚫 Block
		Send-TelegramMessage -message "Access to Chat is ⛔ Forbidden."
		Write-Host "🛡️ Unauthorized Manuel Message 🛡️`nAccess to Chat is ⛔ Forbidden.`n🕒 Time: $now" -ForegroundColor DarkYellow
		$lastUpdateId.Value = $update.update_id
		continue
		}
            $text = $update.message.text.Trim()
            $chatId = $update.message.chat.id

            # ✅ Proveri dali se ocekuva potvrda za kriticna komanda
            if ($confirmationRequests.ContainsKey($chatId)) {
                switch -CaseSensitive ($text) {
                    "Y" {
                        switch ($confirmationRequests[$chatId]) {
                            "restart" {
                                Send-TelegramMessage -message "The System is 🔄 Restarting..."
                                Restart-Computer -Force
                            }
                            "shutdown" {
                                Send-TelegramMessage -message "The System is ⛔ Shutting Down..."
                                Stop-Computer -Force
                            }
                            "stop" {
                                Send-TelegramMessage -message "The AutoPilot is ⏹️ Stopped."
								Stop-WorkerScripts
                                $global:scriptStopped = $true
                            }
							"reset" {
								Send-TelegramMessage -message "The AutoPilot is 🔄 Restarting..."
								Stop-WorkerScripts
								Start-Process -WindowStyle Hidden -FilePath "powershell.exe" -ArgumentList "-ExecutionPolicy Bypass -File `"$PSCommandPath`""
								Stop-Process -Id $PID
							}
							"pause" {
								$global:scriptPaused = $true
								New-Item -Path $Global:pauseFlagPath -ItemType File -Force | Out-Null
								Send-TelegramMessage -message "The AutoPilot is ⏸️ PAUSED. To Resume, send /resume"
								Write-Log "The AutoPilot is ⏸️ PAUSED"
							}
							"sys_reset" { Restart-AutoPilotWithSettings }
							"show" {
                                $isHidden = (Get-Process -Id $PID).MainWindowHandle -eq 0
                                if (-not $isHidden) {
                                Send-TelegramMessage -message "The AutoPilot Cmd is already 🟢 VISIBLE (visible on the desktop). No restart is needed."
                                } else {
                                Send-TelegramMessage "🔄 Restarting AutoPilot Cmd in 🟢 VISIBLE mode..."
								Stop-WorkerScripts
                                $autoPilotLnk = Join-Path $PSScriptRoot "Shortcuts\Autopilot.lnk"
								if (Test-Path $autoPilotLnk) {
									Start-Process -WindowStyle Normal -FilePath $autoPilotLnk
								}
								else {
									Send-TelegramMessage "⚠️ Error: Autopilot.lnk was not found!"
								}
								Stop-Process -Id $PID
							}
							}
                            "hide" {
                                $isHidden = (Get-Process -Id $PID).MainWindowHandle -eq 0
                                if ($isHidden) {
                                Send-TelegramMessage -message "The AutoPilot Cmd is already in 🔴 HIDDEN mode (invisible). No restart is needed."
                                } else {
                                Send-TelegramMessage "🔄 Restarting AutoPilot Cmd in 🔴 HIDDEN mode..."
								Stop-WorkerScripts
                                Start-Process -WindowStyle Hidden -FilePath "powershell.exe" -ArgumentList "-ExecutionPolicy Bypass -File `"$PSCommandPath`""
                                Stop-Process -Id $PID
                                }
                            }
                        }
                    }
                    "N" {
                        if ($confirmationRequests[$chatId] -eq "sys_reset") {
                            Cancel-SystemSettingsRestart
                        }
                        Send-TelegramMessage -message "The Action has been ❌ Stopped."
                    }
                    default {
                        Send-TelegramMessage -message "⚠️ Incorrectly response. Reply with Y or N."
                    }
                }

                # ✅ Azhuriraj updateId za da ne se povtoruva istiot update
                $lastUpdateId.Value = $update.update_id
                $confirmationRequests.Remove($chatId)
                continue  # 🛑 Prekini ciklusot za da ne odi ponatamu
            }

            # ✅ Standardna obrabotka na komandi
            if ($ManualCommands.ContainsKey($text)) {
                $cmdInfo = $ManualCommands[$text]

                if ($cmdInfo.ContainsKey("Path")) {
					$scriptName = Split-Path $cmdInfo.Path -Leaf
                    Write-Log "Manual command applied $text - Invocation $($cmdInfo.Path) with argument $($cmdInfo.Cmd)"
                    Send-TelegramMessage -message "⚙️ Command applied $text - ⚛️ Executing script ($scriptName):"
            # Avtomatski RESTART SHUTDOWN RESTART-SCRIPT ako ne se izvrsi nekoja komanda !!!
            # Start skriptata vo background kako Job
			$job = Start-Job -ScriptBlock {
				param($path, $cmd)
				& "C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe" -ExecutionPolicy Bypass -File $path -AutoRunOps $cmd -Silent
			} -ArgumentList $cmdInfo.Path, $cmdInfo.Cmd

			$timeout = 355 # vo sekundi vremeto potrebno za da se izvrsi KOMANDA (Auto Manuelna).
			$jobCompleted = $job | Wait-Job -Timeout $timeout
			if ($jobCompleted) {
				try {
					$output = Receive-Job -Job $job
					Write-Log "📝 Result: $output"
					Send-TelegramMessage -message "➡️ Result from $($text) ($scriptName):`n$output"
				} catch {
					Write-Log "⚠️ Error retrieving result from job: $_"
					Send-TelegramMessage -message "⚠️ Error executing command $text ($scriptName)."
				}
			} 
			    else {
			# Timeout - komanda se zaglavi
			$currentTime = Get-Date -Format "HH:mm"
			$hour = (Get-Date).Hour
			Write-Log "⚙️ Command $text ($scriptName) is 🚧 stuck. Action is being executed according to schedule ($currentTime)."
            Write-Host "⚙️ Command $text ($scriptName) is 🚧 stuck. Action is being executed according to schedule ($currentTime)." -ForegroundColor Blue

			# 1. RESTART SCRIPT  Avtomatski restart na skripta vo 17:00 - 00:00
			if (($hour -ge 07 -and $hour -lt 09) -or ($hour -ge 11 -and $hour -lt 12) -or ($hour -ge 15 -and $hour -lt 19)) {
				Write-Log "(($hour -ge 07 -and $hour -lt 09) -or ($hour -ge 11 -and $hour -lt 12) -or ($hour -ge 15 -and $hour -lt 19)): RESTART of AutoPilot"
				Write-StuckCommandDisplayStatus -Command ([string]$cmdInfo.Cmd) -ScriptName $scriptName -Action RestartAutoPilot
				Send-TelegramMessage -message "⚙️ Command $text ($scriptName) is 🚧 stuck. AutoPilot is 🔄 Restarting..."
				Start-Process -WindowStyle Hidden -FilePath "powershell.exe" -ArgumentList "-ExecutionPolicy Bypass -File `"$PSCommandPath`""
				Stop-WorkerScripts
				Stop-Process -Id $PID
			}
			
			# 2. Vo site drugi slucai, pobaraj odgovor
			Write-StuckCommandDisplayStatus -Command ([string]$cmdInfo.Cmd) -ScriptName $scriptName -Action AwaitingConfirmation -DisplaySeconds 330
			Send-TelegramMessage -message "⚙️ Command $text ($scriptName) is 🚧 stuck. Should an automatic 🔄 Restart or ⛔ Shutdown of the PC be executed? Reply with 'Y' or 'N' within the next 5 minutes… Choosing 'N' will cancel the automatic command (🔄 Restart or ⛔ Shutdown) and only the AutoPilot will be 🔄 Restarted."
			
			# Cekaj odgovor do 5 minuti (300 sekundi)
			$startTime = Get-Date
			$response = $null
			
			do {
				Start-Sleep -Seconds 5
				try {
					$updates = Get-Updates
					foreach ($update in $updates) {
						$msgText = ($update.message.text).Trim()  
						if ($msgText -cmatch '^[YN]$') {          
							$response = $msgText
							break
						} else {
							Send-TelegramMessage -message "⚠️ Incorrectly response. Reply with Y or N."
						}
					}
				} catch {
					Write-Log "Error checking Telegram response: $_"
				}
            } 

            while (([datetime]::Now - $startTime).TotalSeconds -lt 300 -and -not $response)

			# Ako nema odgovor vo 5 minuti, default 'Y'
			if (-not $response) {
				$response = 'Y'
				Write-Log "No response within the time limit. Defaulting to 'Y'"
			}
			
			# Odluči akcija spored odgovor
			if ($response -eq 'Y') {
				# RESTART PC 09:00 - 10:00, 13:00 - 15:00, 21:00 - 23:00
				if (($hour -ge 09 -and $hour -lt 10) -or ($hour -ge 13 -and $hour -lt 15) -or ($hour -ge 21 -and $hour -lt 23)) {
					Write-Log "(($hour -ge 09 -and $hour -lt 10) -or ($hour -ge 13 -and $hour -lt 15) -or ($hour -ge 21 -and $hour -lt 23)): RESTART of PC"
					Write-StuckCommandDisplayStatus -Command ([string]$cmdInfo.Cmd) -ScriptName $scriptName -Action RestartPC
					Send-TelegramMessage -message "PC RESTART 🔄 is being Executed..."
					Invoke-Expression $restartCmd
				}
				# SHUTDOWN PC за сите други опсези
				elseif (($hour -ge 00 -and $hour -lt 24)) { #(($hour -ge 15 -and $hour -lt 23) -or ($hour -ge 23 -and $hour -lt 24) -or ($hour -ge 0 -and $hour -lt 6)) Full Code 
					Write-Log "00:00 - 24:00: SHUTDOWN of PC"
					Write-StuckCommandDisplayStatus -Command ([string]$cmdInfo.Cmd) -ScriptName $scriptName -Action ShutdownPC
					Send-TelegramMessage -message "PC SHUTDOWN ⛔ is being Executed..."
					Invoke-Expression $shutdownCmd
				}
				else {
					Write-Log "Unknown time range. No action is taken."
					Send-TelegramMessage -message "⚠️ Unknown time range. No action is taken."
				}
			}
			
			# DEFAULT RESTART SCRIPT
			elseif ($response -eq 'N') {
				Write-Log "The User replied 'N'. Only AutoPilot is Restarting."
				Write-StuckCommandDisplayStatus -Command ([string]$cmdInfo.Cmd) -ScriptName $scriptName -Action CancelledRestart
				Send-TelegramMessage -message "The Automatic Command is ❌ Stopped. Only the AutoPilot is 🔄 Restarting..."
				Start-Process -WindowStyle Hidden -FilePath "powershell.exe" -ArgumentList "-ExecutionPolicy Bypass -File `"$PSCommandPath`""
				Stop-WorkerScripts
				Stop-Process -Id $PID
			}
           
		    # Resetiraj Telegram offset
            try {
                $lastUpdates = Get-Updates
                if ($lastUpdates.Count -gt 0) {
                    $maxUpdateId = ($lastUpdates | Sort-Object update_id -Descending | Select-Object -First 1).update_id
                    $nextOffset = $maxUpdateId + 1
                    $resetUri = "https://api.telegram.org/bot$telegramBotToken/getUpdates?offset=$nextOffset"
                    Invoke-RestMethod -Uri $resetUri -Method Get -TimeoutSec $global:TgTimeoutSec -ErrorAction SilentlyContinue
                    Write-Log "Telegram offset reset to $nextOffset"
                }
            } catch {
                Write-Log "Failed attempt to reset Telegram offset: $_"
					}
			}	
                } else {
                    switch ($cmdInfo.Cmd) {
                        "Start-TeamViewer" {
							$teamViewerPath = "C:\Program Files\TeamViewer\TeamViewer.exe"
							$tvProc = Get-Process -Name TeamViewer -ErrorAction SilentlyContinue
							if ($tvProc) {
								Write-Host "TeamViewer is already running."
								Send-TelegramMessage -message "TeamViewer is already ✅ running."
							}
							elseif (Test-Path $teamViewerPath) {
								Start-Process -FilePath $teamViewerPath -ErrorAction SilentlyContinue
								Write-Host "TeamViewer is Started."
								Send-TelegramMessage -message "TeamViewer is ✅ Started."
							}
							else {
								Write-Host "TeamViewer is NOT Installed."
								Send-TelegramMessage -message "ℹ️ TeamViewer is NOT Installed."
							}
						}
                        "Stop-TeamViewer" {
                            Get-Process -Name TeamViewer -ErrorAction SilentlyContinue | Stop-Process -Force
                            Send-TelegramMessage -message "TeamViewer is ❌ Closed."
                        }
                        "Status-TeamViewer" {
                            $tvProc = Get-Process -Name TeamViewer -ErrorAction SilentlyContinue
                            if ($tvProc) {
                                Send-TelegramMessage -message "TeamViewer is ✅ ACTIVE."
                            } else {
                                Send-TelegramMessage -message "ℹ️ TeamViewer is Not Active."
                            }
                        }
                        "System-Status" {
                            System-Status
                        }
						"Start-Das"   { Start-Das }  # Call the Dashboard-Start function
                        "Stop-Das"    { Stop-Das }   # Call the Dashboard-Stop function
                        "Status-Das"  { Status-Das } # Call the Dashboard-Status function
						"Get-NetworkStatus" {
                                $status = Get-NetworkStatus
                                Send-TelegramMessage $status
                            }	
						"Pause" {
							$confirmationRequests[$chatId] = "pause"
							Send-TelegramMessage -message "Are you sure you want to ⏸️ PAUSE the AutoPilot? Reply with Y or N."
						}
                        "Resume" {
							if ($global:scriptPaused) {
								$global:scriptPaused = $false
								if (Test-Path $Global:pauseFlagPath) {
									Remove-Item -Path $Global:pauseFlagPath -Force
								}
								Send-TelegramMessage -message "AutoPilot is ✅ STARTED again."
								Write-Log "AutoPilot is STARTED again"
								Stop-WorkerScripts
								Start-Process -WindowStyle Hidden -FilePath "powershell.exe" -ArgumentList "-ExecutionPolicy Bypass -File `"$PSCommandPath`""
								Stop-Process -Id $PID
							} else {
								Send-TelegramMessage -message "AutoPilot is not ⏸️ PAUSED."
							}
						}
                        "Status" {
                            if ($global:scriptStopped) {
                                Send-TelegramMessage -message "Status: AutoPilot is ⏹️ STOPPED."
                            } elseif ($global:scriptPaused) {
                                Send-TelegramMessage -message "Status: AutoPilot is ⏸️ PAUSED."
                            } else {
                                Send-TelegramMessage -message "Status: AutoPilot is ✅ ACTIVE."
                            }
                        }
						"Restart-System" {
                            $confirmationRequests[$chatId] = "restart"
                            Send-TelegramMessage -message "Are you sure you want to perform a System 🔄 RESTART? Reply with Y or N."
                        }
                        "Shutdown-System" {
                            $confirmationRequests[$chatId] = "shutdown"
                            Send-TelegramMessage -message "Are you sure you want to perform a System ⛔ SHUTDOWN? Reply with Y or N."
                        }
                        "Stop-Script" {
                            $confirmationRequests[$chatId] = "stop"
                            Send-TelegramMessage -message "Are you sure you want to ⏹️ STOP the AutoPilot? Reply with Y or N."
                        }
						"Reset-Script" {
							$confirmationRequests[$chatId] = "reset"
							Send-TelegramMessage -message "Are you sure you want to 🔄 RESTART the AutoPilot? Reply with Y or N."
						}
						"Hide-Script" {
                            $confirmationRequests[$chatId] = "hide"
                            Send-TelegramMessage -message "Are you sure you want to 🔄 Restart the AutoPilot Cmd in 🔴 HIDDEN mode? Reply with Y or N."
                        }
                        "Show-Script" {
                            $confirmationRequests[$chatId] = "show"
                            Send-TelegramMessage -message "Are you sure you want to 🔄 Restart the AutoPilot Cmd in 🟢 VISIBLE mode? Reply with Y or N."
                        }
						"Visible-Status" {
                            $isHidden = (Get-Process -Id $PID).MainWindowHandle -eq 0
                            if ($isHidden) {
                            Send-TelegramMessage -message "The AutoPilot Cmd is currently in 🔴 HIDDEN mode (invisible)."
                            } else {
                            Send-TelegramMessage -message "The AutoPilot Cmd is currently in 🟢 VISIBLE mode (visible on the desktop)."
                            }
                        }
						# System-Settings
						"System-Settings" {
							$response = System-Settings -ChatId $chatId
							if ($response) {
								Send-TelegramMessage -message $response -chatId $chatId
							}
						}
						# Power-Consumption
						"Power-Consumption" {
							$response = Power-Consumption -ChatId $chatId
							if ($response) {
								Send-TelegramMessage -message $response -chatId $chatId
							}
						}
						"Process-Start" { Process-Start }
						"Process-Stop" { Process-Stop }
						"Play-VLC" {
                            $response = Play-VLC
                            Send-TelegramMessage -message $response -chatId $chatId
                        }
                        "Stop-VLC" {
                            $response = Stop-VLC
                            Send-TelegramMessage -message $response -chatId $chatId
                        }
                        "Next-Station" {
                            $response = Next-Station
                            Send-TelegramMessage -message $response -chatId $chatId
                        }
                        "Prev-Station" {
                            $response = Prev-Station
                            Send-TelegramMessage -message $response -chatId $chatId
                        }
                        "VLC-Status" {
                            $response = VLC-Status
                            Send-TelegramMessage -message $response -chatId $chatId
                        }
						"Vlc-List" {
						$response = Vlc-List -ChatId $chatId
							if ($response) {
								Send-TelegramMessage -message $response -chatId $chatId
							}
						}
						"Get-Temperatures" {
                            $response = Get-Temperatures
                            Send-TelegramMessage -message $response -chatId $chatId
                        }
						"Get-LoadOnlyHardwareData" {
							$parts = Get-LoadOnlyHardwareData
							foreach ($part in $parts) {
								Send-TelegramMessage -message $part -chatId $chatId
							}
						}
                        "Get-NonLoadHardwareData" {
							$parts = Get-NonLoadHardwareData
							foreach ($part in $parts) {
								Send-TelegramMessage -message $part -chatId $chatId
							}
						}
						"Show-HelpMenu" {
                            $msg = Show-HelpMenu
                            Send-TelegramMessage -message $msg -chatId $chatId
                        }
						"Enable-AutoStart" {
                            $msg = Manage-PiScheduledTasks -Action "enable"
                            Send-TelegramMessage -message $msg
                        }
                        "Disable-AutoStart" {
                            $msg = Manage-PiScheduledTasks -Action "disable"
                            Send-TelegramMessage -message $msg
                        }
                        "Status-AutoStart" {
                            $msg = Manage-PiScheduledTasks -Action "status"
                            Send-TelegramMessage -message $msg
                        }
						# Graph - Load Temperature Disk Power Consumption - Day Week Month Year All
						"Generate-LoadGraph-Day"    { Send-Graph -GraphType "Load" -Period "Day" }
						"Generate-LoadGraph-Week"   { Send-Graph -GraphType "Load" -Period "Week" }
						"Generate-LoadGraph-Month"  { Send-Graph -GraphType "Load" -Period "Month" }
						"Generate-LoadGraph-Year"   { Send-Graph -GraphType "Load" -Period "Year" }
						"Generate-LoadGraph-All"    { Send-Graph -GraphType "Load" -Period "All" }
						"Generate-TempGraph-Day"    { Send-Graph -GraphType "Temp" -Period "Day" }
						"Generate-TempGraph-Week"   { Send-Graph -GraphType "Temp" -Period "Week" }
						"Generate-TempGraph-Month"  { Send-Graph -GraphType "Temp" -Period "Month" }
						"Generate-TempGraph-Year"   { Send-Graph -GraphType "Temp" -Period "Year" }
						"Generate-TempGraph-All"    { Send-Graph -GraphType "Temp" -Period "All" }
						"Generate-DiskGraph-Day"    { Send-Graph -GraphType "Disk" -Period "Day" }
						"Generate-DiskGraph-Week"   { Send-Graph -GraphType "Disk" -Period "Week" }
						"Generate-DiskGraph-Month"  { Send-Graph -GraphType "Disk" -Period "Month" }
						"Generate-DiskGraph-Year"   { Send-Graph -GraphType "Disk" -Period "Year" }
						"Generate-DiskGraph-All"    { Send-Graph -GraphType "Disk" -Period "All" }
						"Generate-PowerGraph-Day"   { Send-Graph -GraphType "Power" -Period "Day" }
						"Generate-PowerGraph-Week"  { Send-Graph -GraphType "Power" -Period "Week" }
						"Generate-PowerGraph-Month" { Send-Graph -GraphType "Power" -Period "Month" }
						"Generate-PowerGraph-Year"  { Send-Graph -GraphType "Power" -Period "Year" }
						"Generate-PowerGraph-All"   { Send-Graph -GraphType "Power" -Period "All" }
						# Table - Network Traffic - Day Week Month Year All
						"Generate-TableGraph-Day"   { Send-Graph -GraphType "Table" -Period "Day" }
						"Generate-TableGraph-Week"  { Send-Graph -GraphType "Table" -Period "Week" }
						"Generate-TableGraph-Month" { Send-Graph -GraphType "Table" -Period "Month" }
						"Generate-TableGraph-Year"  { Send-Graph -GraphType "Table" -Period "Year" }
						"Generate-TableGraph-All"   { Send-Graph -GraphType "Table" -Period "All" }
						# Screenshot
						"Take-Screenshot" {
							$result = Take-Screenshot
							$now = Get-Date
							$periodInfo = $now.ToString("dddd, dd MMMM yyyy")
							$caption = "⚙️ Command: /screen`n📆 Period: $periodInfo`n🕒 Time: $($now.ToString('HH:mm:ss'))" + "`n" + ("-" * 18) + "`n🔰 AutoPilot | Start Menu - /start"
							if ($result -is [string]) {
								Send-TelegramMessage -message $result
							}
							else {
								Send-TelegramPhoto -photoPath $result.Screenshot -caption $caption
							}
						}
						# ScreenRecord
						"Take-ScreenRecord" { Take-ScreenRecord -DurationInSeconds 35 }
						# Start Recording
						"Start-Recording" { Start-Recording }
						# Stop Recording
						"Stop-Recording" {
							$result = Stop-Recording
							if ($result -is [hashtable] -and $result.ContainsKey("Video") -and (Test-Path $result.Video)) {
								$startTime = $result.Start
								$stopTime  = $result.Stop
								$duration  = $result.Duration
								$periodInfo = $startTime.ToString("dddd, dd MMMM yyyy")
								$caption = "⚙️ Command: /rec_stop`n📆 Period: $periodInfo`n🕒 Start: $($startTime.ToString('HH:mm:ss'))`n🕘 Stop: $($stopTime.ToString('HH:mm:ss'))`n⏳ Duration: $([math]::Round($duration.TotalSeconds)) seconds`n" + ("-" * 18) + "`n📁 Video Folder: /data`n🔰 AutoPilot | Start Menu - /start"
								Send-TelegramVideo -videoPath $result.Video -caption $caption
							} else {
								Write-Host " No valid video to send." -ForegroundColor Yellow
							}
						}
						# Start Camera Recording
                        "Start-CameraRecording" { Start-CameraRecording } 
						# Stop Camera Recording
						"Stop-CameraRecording" {
							$result = Stop-CameraRecording
							if ($result -is [hashtable] -and $result.ContainsKey("Video") -and (Test-Path $result.Video)) {
								$startTime = $result.Start
								$stopTime  = $result.Stop
								$duration  = $result.Duration
								$periodInfo = $startTime.ToString("dddd, dd MMMM yyyy")
								$caption = "⚙️ Command: /cam_stop`n📆 Period: $periodInfo`n🕒 Start: $($startTime.ToString('HH:mm:ss'))`n🕘 Stop: $($stopTime.ToString('HH:mm:ss'))`n⏳ Duration: $([math]::Round($duration.TotalSeconds)) seconds`n" + ("-" * 18) + "`n📁 Video Folder: /data`n🔰 AutoPilot | Start Menu - /start"
								Send-TelegramVideo -videoPath $result.Video -caption $caption
							} else {
								Write-Host " No valid video to send." -ForegroundColor Yellow
							}
						}
						# Data Folder
						"Data-CameraRecording" { Data-CameraRecording }
						"Stop-DataServer" { Stop-DataServer }
						# Live Monitoring
						"Monitoring-Start" { Start-Monitoring }
						"Monitoring-Stop" { Stop-Monitoring }
						"Monitoring-Status" { Get-MonitoringStatus }
						"Autopilot-Log" { Autopilot-Log }
						"Update-Log" { Update-Log }
						"Monitoring-Log" { Monitoring-Log }
						"Data-Log" { Data-Log }
						"Process-Log" { Process-Log }
						"Auto-Shutdown-System" { Auto-Shutdown-System }
                        "Auto-Restart-System"  { Auto-Restart-System }
						"Pause-Script"  { Pause-Script }
						"Open-SystemMonitor" { Open-SystemMonitor }
	                    "Stop-SystemMonitor" { Stop-SystemMonitor }
						"Dashboard-Open" { Dashboard-Open }
						"Process-Status" {Process-Status}
	                    "Dashboard-Stop" { Dashboard-Stop }
						"Commands-ListAll" { Commands-ListAll }
                        Default {
                            Send-TelegramMessage -message "⚠️ Unknown system command: $($cmdInfo.Cmd)"
                        }
                    }
                }
            } else {
                Send-TelegramMessage -message "⚠️ Unknown command: $text"
            }
        $lastUpdateId.Value = $update.update_id
    }
}

# ▶️ Start log
Clear-Host

# ASCII art za "AUTOPILOT"
$autoPilotArt = @"
_______       _____      ___________________     _____ 
___    |___  ___  /_________  __ \__(_)__  /_______  /_
__  /| |  / / /  __/  __ \_  /_/ /_  /__  /_  __ \  __/
_  ___ / /_/ // /_ / /_/ /  ____/_  / _  / / /_/ / /_  
/_/  |_\__,_/ \__/ \____//_/     /_/  /_/  \____/\__/  
                                                       
"@

$colors = @("Red", "Yellow", "Green", "Cyan", "Blue", "Magenta")
foreach ($line in $autoPilotArt -split "`n") {
    $charIndex = 0
    foreach ($char in $line.ToCharArray()) {
        $color = $colors[$charIndex % $colors.Length]
        Write-Host -NoNewline $char -ForegroundColor $color
        $charIndex++
    }
    Write-Host ""  
}
Write-Host " 🔰 AutoPilot by Ivance" -ForegroundColor Blue
Write-Host " 👉 Press W for Dashboard" -ForegroundColor DarkYellow
Write-Host " 👉 Press Hide Cmd for Hidden Mode" -ForegroundColor DarkCyan
Write-Host "=====================================" -ForegroundColor Cyan
Write-Host ""
Write-Host "=== ✅ START OF AUTOPILOT ===" -ForegroundColor Green
Write-Host ("⏲️ Time: {0}" -f (Get-Date -Format "📆 yyyy-MM-dd 🕒 HH:mm:ss")) -ForegroundColor Yellow
Write-Host ("👨 User: {0}" -f $env:USERNAME) -ForegroundColor Magenta
Write-Host ("🖥️ Computer: {0}" -f $env:COMPUTERNAME) -ForegroundColor Blue
Write-Host ("📑 PowerShell version: {0}" -f $PSVersionTable.PSVersion) -ForegroundColor Cyan
Write-Host ("🪟 OS version: {0}" -f (Get-CimInstance Win32_OperatingSystem).Caption) -ForegroundColor DarkCyan
Write-Host "=====================================" -ForegroundColor Cyan

if ($maxRuns -eq 1) {
    Write-Log "⚙️ Mode: SINGLE (1 Repeat)" -Display
} elseif ($maxRuns -gt 1) {
    Write-Log "⚙️ Mode: LIMITED ($maxRuns Repetitions)" -Display
} else {
    Write-Log "⚙️ Mode: INFINITE (Loop)" -Display
}

Write-Log "=====================================" -Display

if ($AutoPilotTelegramEnabled) {
    $hostname = $env:COMPUTERNAME
    $startTime = Get-Date -Format "📆 yyyy-MM-dd 🕒 HH:mm:ss"
    $message = "✅ AutoPilot started...`n🕒 Time: $startTime`n🔂 Maximum repetitions: $maxRuns`n📆 Day: $(Get-Date -Format 'dddd')"
    Send-TelegramMessage -message $message
}

# 🔄 DELETE PAUSE FLAG ON START AutoPilot
if (Test-Path $Global:pauseFlagPath) {
    Remove-Item -Path $Global:pauseFlagPath -Force
    Write-Log "Pause flag cleared at AutoPilot start"
}

#  Function PAUSE Flag
function Sync-PauseStateFromFlag {
    if (Test-Path $Global:pauseFlagPath) {
        if (-not $global:scriptPaused) {
            $global:scriptPaused = $true
            Write-Log "Pause activated via pause.flag (external)"
        }
    } else {
        if ($global:scriptPaused) {
            $global:scriptPaused = $false
            Write-Log "Resume activated via pause.flag (external)"
        }
    }
}

# 💎 Inicializiraj promenliva za sledniot update_id na Telegram
$lastTelegramUpdateId = 0
# 🔥 Dodatna promenliva za sledno vreme na proverka temperatura
$lastTempCheckTime = Get-Date
# ==================== HELPER FUNCTIONS BLOCK =====================
# 🧹 Clean overdue entries from the in-memory schedule queue.
function Send-StaleCleanupSummary {
    param([object[]]$Items)
    if (-not $Items -or $Items.Count -eq 0) { return }
    $groups = @($Items | Group-Object ScriptPath, Command | Sort-Object Name)
    $lines = @(
        "⚛️ AutoPilot 🗑️ Cleanup Summary"
        "━━━━━━━━━━━━━━━━━━━━━━━━━"
        "🗑️ Cleanup executions: $($Items.Count)"
        "⚙️ Different commands: $($groups.Count)"
        "🛡️ Rule: More than 5 minutes overdue"
        ""
    )
    $n = 0
    foreach ($g in $groups) {
        $entries = @($g.Group | Sort-Object { [datetime]$_.ExecTime })
        $first = $entries[0]
        $last  = $entries[-1]
        $name = Split-Path $first.ScriptPath -Leaf
        $firstTime = ([datetime]$first.ExecTime).ToString("yyyy-MM-dd HH:mm")
        $lastTime  = ([datetime]$last.ExecTime).ToString("yyyy-MM-dd HH:mm")
        $range = $firstTime
        if ($firstTime -ne $lastTime) {
            $range += " ➜ $lastTime"
        }
        $n++
        $lines += (
            "{0:D2}. 📝 {1} 🔹 ⚙️ Command: {2} 🔹 🗑️ Cleanup: {3}x 🔹 🕒 Time: {4}" -f
            $n, $name, $first.Command, $entries.Count, $range
        )
        # Blank vertical space between commands
        $lines += ""
    }
    $report = $lines -join "`r`n"
    Write-Log $report
    # Split long Telegram messages into smaller parts
    $telegramLimit = 3500
    $telegramMessages = @()
    $currentMessage = ""
    foreach ($line in $lines) {
        $candidate = if ($currentMessage.Length -gt 0) {
            "$currentMessage`r`n$line"
        } else {
            [string]$line
        }
        if ($candidate.Length -gt $telegramLimit -and $currentMessage.Length -gt 0) {
            $telegramMessages += $currentMessage
            $currentMessage = "⚛️ AutoPilot 🗑️ Cleanup Summary (continued)`r`n$line"
        } else {
            $currentMessage = $candidate
        }
    }
    if ($currentMessage.Length -gt 0) {
        $telegramMessages += $currentMessage
    }
    foreach ($telegramMessage in $telegramMessages) {
        Send-TelegramMessage -message $telegramMessage
    }
}
# 🕓 Detect manual or automatic wall-clock changes in either direction.
function Test-ClockAdjustment {
    param (
        [Parameter(Mandatory = $true)]
        [ref]$LastWallClock,
        [Parameter(Mandatory = $true)]
        [System.Diagnostics.Stopwatch]$MonotonicClock,
        [double]$ToleranceSeconds = 5
    )
    $currentWallClock = Get-Date
    $wallElapsedSeconds = ($currentWallClock - $LastWallClock.Value).TotalSeconds
    $monotonicElapsedSeconds = $MonotonicClock.Elapsed.TotalSeconds
    $clockShiftSeconds = $wallElapsedSeconds - $monotonicElapsedSeconds
    $LastWallClock.Value = $currentWallClock
    $MonotonicClock.Restart()

    return [bool]([Math]::Abs($clockShiftSeconds) -ge $ToleranceSeconds)
}
# 🛡️ Telegram auto message security gate 
function Send-AutoTelegramMessage {
    param (
        [Parameter(Mandatory = $true)]
        [string]$Message
    )
    # 🛡️ SECURITY GATE
    $allowedOwnerId = ([string]$OwnerId).Trim()
    $chatId = ([string]$telegramChatId).Trim()
    $now = Get-Date
    # 👤 OWNER CHECK
    if (
        [string]::IsNullOrWhiteSpace($allowedOwnerId) -or
        [string]::IsNullOrWhiteSpace($chatId) -or
        $chatId -cne $allowedOwnerId
    ) {
        # 📜 AUDIT LOG
        Write-Log "🛡️ AUDIT: Unauthorized Automatic Message | 👨‍💼 UserId=$allowedOwnerId | 🆔 ChatId=$chatId"
		Write-Host "🛡️ SECURITY ALERT - Unauthorized Automatic Message 🛡️`nUnauthorized Access Attempt!`n`n🙍 UserId: $allowedOwnerId`n🆔 ChatId: $chatId`n📨 Command: $(($Message -split '\r?\n')[0])  ⛔ Blocked`n🕒 Time: $now`n`n⛔ Automatic command blocked." -ForegroundColor DarkCyan
        # 🔔 IMMEDIATE SECURITY ALERT
        Send-TelegramMessage -message @"
🛡️ SECURITY ALERT 🛡️
Unauthorized Access Attempt!

👨‍💼 UserId: $allowedOwnerId
🆔 ChatId: $chatId
📨 Command: $(($Message -split '\r?\n')[0])  ⛔ Blocked
🕒 Time: $now

⛔ Automatic command blocked.
"@
        return
    }
    # ✅ AUTHORIZED — send normal message only
    Send-TelegramMessage -message $Message
}
# 🔁 Glaven loop za brojot na povtoruvanja
$r = 1
while ($maxRuns -eq 0 -or $r -le $maxRuns) {
    Sync-PauseStateFromFlag  # 👈 Pause from FLAG
    # Ako je pauza, čekaj na /resume komandu
    while ($global:scriptPaused) {
        Write-Log "AutoPilot is ⏸️ PAUSED. Waiting for the /resume command..."
        Start-Sleep -Seconds 5
        Process-ManualCommands -lastUpdateId ([ref]$lastTelegramUpdateId)
        Sync-PauseStateFromFlag  # 👈 Pause from FLAG 
    }

    $now = Get-Date
    if ($allowedDays -notcontains $now.DayOfWeek.ToString()) {
	# ================= SKIPPED DAY =================
	$global:runStatus = "Finished"
	$global:finishReason = "SkippedDay"
	$global:skippedDay = $now.DayOfWeek.ToString()
	@{
		runId          = $global:runId
		status         = $global:runStatus
		reason         = $global:finishReason
		skippedDay     = $global:skippedDay
		cycle          = $r
		total          = if ($maxRuns -eq 0) { "LOOP" } else { $maxRuns }
		timestamp      = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
	} | ConvertTo-Json -Depth 5 | Set-Content "$PSScriptRoot\JSON\autopilot_state.json"
	# =====================================================
        Write-Log "⛔ Skip: Day not allowed ($($now.DayOfWeek))"
		Write-Host "" 
		Write-Host "⛔ Skip: Day not allowed ($($now.DayOfWeek))" -ForegroundColor DarkYellow
		Write-Host ""
        if ($AutoPilotTelegramEnabled) {
			Write-Host "ℹ️ AutoPilot did not run today ($($now.DayOfWeek))." -ForegroundColor DarkYellow
            Send-TelegramMessage -message "ℹ️ AutoPilot did not run today ($($now.DayOfWeek))."
        }
        break
    }

    $repeatLabel = if ($maxRuns -eq 0) { "Loop" } else { "Repetition $r of $maxRuns Started..." }
    Write-Log "🔂 $repeatLabel" -Display
	# ================= REPETITION =================
	$global:runStatus = "Running"
	$global:finishReason = $null
	@{
		runId          = $global:runId
		status         = $global:runStatus
		reason         = "ActiveCycle"
		cycle          = $r
		total          = if ($maxRuns -eq 0) { "LOOP" } else { $maxRuns }
		timestamp      = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
	} | ConvertTo-Json -Depth 5 | Set-Content "$PSScriptRoot\JSON\autopilot_state.json"
	# =====================================================
	# ⏱️ Cycle (r) lasts 24h from its start.
	$cycleStartTime = Get-Date
	$cycleEndTime   = $cycleStartTime.AddHours(24)
	$cycleEndWithGrace = $cycleEndTime.AddSeconds(15)   # tiny tolerance for the gap between two cycles
    Write-Host ""
    Write-Host "📝 List of completed automatic commands:" -ForegroundColor Yellow
	if ($AutoPilotTelegramEnabled) {
		$repeatLabel = if ($maxRuns -eq 0) { "Loop" } else { "Repetition $r of $maxRuns" }
		Send-TelegramMessage -message "🔂 $repeatLabel Started..."
	}
	
    # --- Pravi listu svih narednih izvršenja komandi sa ponavljanjem i Day ---
	$allCommands = @()
	# Telegram: collect FIXED command notifications per repetition
	$fixedSkippedTelegramItems = @()
	$fixedAllowedTelegramItems = @()
	foreach ($script in $ScheduledScripts) {
		for ($i = 0; $i -lt $script.Commands.Count; $i++) {
			$timeSpan = [TimeSpan]::Parse($script.Times[$i])
			$delaySeconds = $script.DelaySeconds[$i]
			# Repeat interval
			$repeatInterval = 0
			if ($script.ContainsKey("RepeatIntervalMinutes") -and
				$script.RepeatIntervalMinutes.Count -gt $i) {
				$repeatInterval = $script.RepeatIntervalMinutes[$i]
			}
			# ---------- CHECK IF EXPLICIT DAY EXISTS ----------
			$useExplicitDay =
				$script.ContainsKey("Day") -and
				$script.Day -and
				$script.Day.Count -gt $i -and
				-not [string]::IsNullOrWhiteSpace($script.Day[$i])
				# FIXED_NO_BLOCK_CYCLE=true:
				# Skip FIXED commands until the final finite repetition.
				# If total is LOOP/unlimited, preserve the current behavior and skip them.
				# FIXED_NO_BLOCK_CYCLE=false remains unchanged.
				if ($fixedNoBlockCycle -and $useExplicitDay) {
					# Ignore FIXED commands whose scheduled date/time has already passed.
					$fixedScheduledTime = [datetime]::ParseExact(
						"$($script.Day[$i]) $($script.Times[$i])",
						"yyyy-MM-dd HH:mm:ss",
						$null
					)
					if ($fixedScheduledTime -lt (Get-Date)) {
						continue
					}
					$statePath = "$PSScriptRoot\JSON\autopilot_state.json"
					$state = $null
					try {
						if (Test-Path -LiteralPath $statePath) {
							$state = Get-Content -LiteralPath $statePath -Raw |
								ConvertFrom-Json -ErrorAction Stop
						}
					}
					catch {
						$state = $null
						Write-Log "Could not read ⚛️ AutoPilot state; FIXED command will be ⛔ skipped safely."
						Send-TelegramMessage -message "Could not read ⚛️ AutoPilot state; FIXED command will be ⛔ skipped safely."
					}
					$currentCycle = 0
					$totalCycles = 0
					$totalText = ""
					if ($null -ne $state) {
						if ($null -ne $state.cycle) {
							$currentCycle = [int]$state.cycle
						}
						if ($null -ne $state.total) {
							$totalText = ([string]$state.total).Trim()
						}
					}
					# Only a positive numeric total is considered a finite run.
					$hasFiniteTotal = $false
					if ($totalText -match '^\d+$') {
						$totalCycles = [int]$totalText
						$hasFiniteTotal = ($totalCycles -gt 0)
					}
					# FIXED command due after this cycle's 24h window (+15 s tolerance for the gap
					# between cycles): skip it here, a later cycle will run it on its date/time.
					if ($fixedScheduledTime -ge $cycleEndWithGrace) {
						# Keep individual log entries unchanged.
						Write-Log "FIXED_NO_BLOCK_CYCLE=true: ⛔ Skipping FIXED Command $($script.Commands[$i]) from $($script.Path): not due in this 24h cycle; cycle=$currentCycle; total=$totalText."
						# Collect skipped commands for ONE Telegram message.
						$fixedSkippedTelegramItems += [PSCustomObject]@{
								Command = [string]$script.Commands[$i]
								Script  = [string]$script.Path
								Day     = [string]$script.Day[$i]
								Time    = [string]$script.Times[$i]
								Cycle   = $currentCycle
								Total   = $totalText
						}
						continue
				}
				# Final repetition reached: allow existing scheduling logic.
				Write-Log "FIXED_NO_BLOCK_CYCLE=true: ✅ Allowing FIXED Command $($script.Commands[$i]) inside this 24h cycle ($currentCycle/$totalText)."
				# Collect allowed commands for ONE Telegram message.
				$fixedAllowedTelegramItems += [PSCustomObject]@{
						Command = [string]$script.Commands[$i]
						Script  = [string]$script.Path
						Day     = [string]$script.Day[$i]
						Time    = [string]$script.Times[$i]
						Cycle   = $currentCycle
						Total   = $totalText
				}
			}  
			# ---------- BASE TIME (FIXED + LOOP како TIMELINE) ----------
			$now = Get-Date
			if ($useExplicitDay) {
				# ===== FIXED =====
				$baseTime = [datetime]::ParseExact(
					"$($script.Day[$i]) $($script.Times[$i])",
					"yyyy-MM-dd HH:mm:ss",
					$null
				)
				# ако поминало → skip
				if ($baseTime -lt $now) {
					continue
				}
				$endTime = $baseTime.Date.AddDays(1)
			}
			else {
				# ===== LOOP =====
				$today = $now.Date
				$timeParts = $script.Times[$i] -split ":"
				$baseTime = $today.
					AddHours([int]$timeParts[0]).
					AddMinutes([int]$timeParts[1]).
					AddSeconds([int]$timeParts[2])
				# ако поминало → утре
				if ($baseTime -lt $now) {
					$baseTime = $baseTime.AddDays(1)
				}
				$endTime = $baseTime.AddDays(1)
			}
			# ⏱️ Repeat series that start inside the 24h window end with the window
			if ($baseTime -lt $cycleEndWithGrace -and $endTime -gt $cycleEndWithGrace) { $endTime = $cycleEndWithGrace }
			# ---------- GENERISANJE EXEC TIMES ----------
			if ($repeatInterval -gt 0) {
				$currentExecTime = $baseTime
				while ($currentExecTime -lt $endTime) {
					$execTime = $currentExecTime.AddSeconds($delaySeconds)
					$allCommands += [PSCustomObject]@{
						ScriptPath   = $script.Path
						Command      = $script.Commands[$i]
						ExecTime     = $execTime
						DelaySeconds = $delaySeconds
					}
					$currentExecTime = $currentExecTime.AddMinutes($repeatInterval)
				}
			}
			else {
				$execTime = $baseTime.AddSeconds($delaySeconds)
				$allCommands += [PSCustomObject]@{
					ScriptPath   = $script.Path
					Command      = $script.Commands[$i]
					ExecTime     = $execTime
					DelaySeconds = $delaySeconds
				}
			}
		}
	}
	# ================= GROUPED TELEGRAM NOTIFICATIONS =================
	# ONE message containing ALL skipped FIXED commands.
	if (@($fixedSkippedTelegramItems).Count -gt 0) {
		$firstSkipped = $fixedSkippedTelegramItems[0]
		$message = @"
⚙️ Fixed Commands  ⚠️ Out Of Loop
━━━━━━━━━━━━━━━━━━━━━━━━━
🔂 Repetition: $($firstSkipped.Cycle)/$($firstSkipped.Total)
⛔ Skipped commands: $(@($fixedSkippedTelegramItems).Count)

"@
	$number = 0
	foreach ($item in $fixedSkippedTelegramItems) {
			$number++
			$skipRepText = if ([string]$item.Total -match '^\d+$') {
					"🔂 Rep:$($item.Cycle)/$([int]$item.Total)"
			}
			elseif ([string]$item.Total -ieq "LOOP") {
					"🔂 Rep:$($item.Cycle)/Loop"
			}
			else {
					"🔂 Rep:$($item.Cycle)/Unavailable"
			}
			$message += @"

$number. ⚙️ Command: $($item.Command)
	   📝 Script: $(Split-Path $item.Script -Leaf)
	   📅 Date: $($item.Day)
	   🕒 Time: $($item.Time)
	   ⛔ Skipped: $skipRepText
           
"@
		}
		# Split long Telegram messages into smaller parts
		$telegramLimit = 3500
		$telegramMessages = @()
		$currentMessage = ""
		$messageLines = $message.Trim() -split "\r?\n"
		foreach ($line in $messageLines) {
			$candidate = if ($currentMessage.Length -gt 0) {
				"$currentMessage`r`n$line"
			} else {
				[string]$line
			}
			if ($candidate.Length -gt $telegramLimit -and $currentMessage.Length -gt 0) {
				$telegramMessages += $currentMessage
				$currentMessage = "⚙️ Fixed Commands ⚠️ Out Of Loop (continued)`r`n$line"
			} else {
				$currentMessage = $candidate
			}
		}
		if ($currentMessage.Length -gt 0) {
			$telegramMessages += $currentMessage
		}
		foreach ($telegramMessage in $telegramMessages) {
			Send-TelegramMessage -message $telegramMessage
		}
	}
	# ONE message containing ALL FIXED commands allowed on the final repetition.
	if (@($fixedAllowedTelegramItems).Count -gt 0) {
		$firstAllowed = $fixedAllowedTelegramItems[0]
		$message = @"
⚙️ Fixed Commands  ✅ Allowed
━━━━━━━━━━━━━━━━━━━━━━━━
🔂 Repetition: $($firstAllowed.Cycle)/$($firstAllowed.Total)
✅ Commands allowed: $(@($fixedAllowedTelegramItems).Count)

"@
	$number = 0
	foreach ($item in $fixedAllowedTelegramItems) {
		$number++
		$allowedRepText = if ([string]$item.Total -match '^\d+$') {
			"🔂 Rep:$($item.Cycle)/$([int]$item.Total)"
		}
		elseif ([string]$item.Total -ieq "LOOP") {
			"🔂 Rep:$($item.Cycle)/Loop"
		}
		else {
			"🔂 Rep:$($item.Cycle)/Unavailable"
		}
		$message += @"

$number. ⚙️ Command: $($item.Command)
	   📝 Script: $(Split-Path $item.Script -Leaf)
	   📅 Date: $($item.Day)
	   🕒 Time: $($item.Time)
	   ✅ Allowed: $allowedRepText

"@
		}
		# Split long Telegram messages into smaller parts
		$telegramLimit = 3500
		$telegramMessages = @()
		$currentMessage = ""
		$messageLines = $message.Trim() -split "\r?\n"
		foreach ($line in $messageLines) {
			$candidate = if ($currentMessage.Length -gt 0) {
				"$currentMessage`r`n$line"
			} else {
				[string]$line
			}
			if ($candidate.Length -gt $telegramLimit -and $currentMessage.Length -gt 0) {
				$telegramMessages += $currentMessage
				$currentMessage = "⚙️ Fixed Commands ✅ Allowed (continued)`r`n$line"
			} else {
				$currentMessage = $candidate
			}
		}
		if ($currentMessage.Length -gt 0) {
			$telegramMessages += $currentMessage
		}
		foreach ($telegramMessage in $telegramMessages) {
			Send-TelegramMessage -message $telegramMessage
		}
	}
    # ================================================================
    # Sortiraj komande po ExecTime
    $sortedCommands = $allCommands | Sort-Object ExecTime
	# 🧹 Clean overdue entries from the in-memory schedule queue.
	$staleCleanupItems = @()
	$cleanupCutoff = (Get-Date).AddMinutes(-5)
	$stalePendingCommands = @(
		$sortedCommands | Where-Object { $_.ExecTime -lt $cleanupCutoff }
	)
	if ($stalePendingCommands.Count -gt 0) {
		foreach ($staleCmd in $stalePendingCommands) {
			$staleCleanupItems += [PSCustomObject]@{
				Command    = [string]$staleCmd.Command
				ScriptPath = [string]$staleCmd.ScriptPath
				ExecTime   = $staleCmd.ExecTime
			}
		}
		$sortedCommands = @(
			$sortedCommands | Where-Object { $_.ExecTime -ge $cleanupCutoff }
		)
	}
	# ⏱️ Cycle end marker: 24h, or the last queued FIXED command if it is later.
	$cycleEndMarkerTime = $cycleEndTime
	$lastQueuedTime = ($sortedCommands | Select-Object -Last 1).ExecTime
	if ($lastQueuedTime -and $lastQueuedTime -gt $cycleEndMarkerTime) { $cycleEndMarkerTime = $lastQueuedTime }
	$cycleEndMarker = [PSCustomObject]@{
		ScriptPath   = ""
		Command      = "CYCLE_END"
		ExecTime     = $cycleEndMarkerTime
		DelaySeconds = 0
	}
	$sortedCommands = @(@($sortedCommands | Where-Object { $_ }) + $cycleEndMarker)
	# Monitor wall-clock against a monotonic timer during this repetition.
    $lastClockWallTime = Get-Date
    $clockStopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $clockResetRequested = $false
    # --- Izvrši komande po redosledu ---
    foreach ($cmd in $sortedCommands) {
		# Detect any clock adjustment since the last sample.
        if (Test-ClockAdjustment -LastWallClock ([ref]$lastClockWallTime) -MonotonicClock $clockStopwatch) {
            Write-Log "System 🕓 clock changed forward/backward. Discarding the old 📝 command timeline and rebuilding 🔂 repetition $r."
			Send-TelegramMessage -message "System 🕓 clock changed forward/backward. Discarding the old 📝 command timeline and rebuilding 🔂 repetition $r."
            $clockResetRequested = $true
            break
        }
        # Čekaj dok ne dođe vreme izvršenja komande
		if (
		$staleCleanupItems.Count -gt 0 -and
		$cmd.ExecTime -ge (Get-Date).AddMinutes(-5)
	    ) {
		Send-StaleCleanupSummary -Items $staleCleanupItems
		$staleCleanupItems = @()
	    }
        while ((Get-Date) -lt $cmd.ExecTime) {
			Sync-PauseStateFromFlag   # 👈 Pause from FLAG
            Start-Sleep -Seconds 1
            Process-ManualCommands -lastUpdateId ([ref]$lastTelegramUpdateId)
			Check-AutoCommands # NE RABOTI VO PAUSE
			# DODADI proverka temperatura na na 5 minuti  OVA E PLUS SAMO VO KODOT!
				# 🔹 Temperature - da se proveruva temperatura i dok e pauzirano
                $now = Get-Date
                if (($now - $lastTempCheckTime).TotalSeconds -ge $TempCheckInterval) {
                    Check-TemperatureAndNotify
                    $lastTempCheckTime = $now
                }
                # 🔹 Temperature
	        # Detect a clock change while waiting for the scheduled execution time.
            if (Test-ClockAdjustment -LastWallClock ([ref]$lastClockWallTime) -MonotonicClock $clockStopwatch) {
                Write-Log "System 🕓 clock changed forward/backward while ⌛ waiting. Discarding the old 📝 command timeline and rebuilding 🔂 repetition $r."
				Send-TelegramMessage -message "System 🕓 clock changed forward/backward while ⌛ waiting. Discarding the old 📝 command timeline and rebuilding 🔂 repetition $r."
                $clockResetRequested = $true
                break
            }
            while ($global:scriptPaused) {
                Write-Log "⚛️ AutoPilot is ⏸️ PAUSED. ⌛ Waiting for the /resume..."
				Sync-PauseStateFromFlag   # 👈 Pause from FLAG
				# 🔹 Temperature - da se proveruva temperatura i dok e pauzirano
                $now = Get-Date
                if (($now - $lastTempCheckTime).TotalSeconds -ge $TempCheckInterval) {
                    Check-TemperatureAndNotify
                    $lastTempCheckTime = $now
                }
                # 🔹 Temperature
				Start-Sleep -Seconds 5
                Process-ManualCommands -lastUpdateId ([ref]$lastTelegramUpdateId)
				# Check-AutoCommands # RABOTI VO PAUSE
                if ($global:scriptStopped) { break 3 } # Izlaz iz foreach i oba while
                if (Test-ClockAdjustment -LastWallClock ([ref]$lastClockWallTime) -MonotonicClock $clockStopwatch) {
                    Write-Log "System 🕓 clock changed forward/backward while ⏸️ paused. Discarding the old 📝 command timeline and rebuilding 🔂 repetition $r."
					Send-TelegramMessage -message "System 🕓 clock changed forward/backward while ⏸️ paused. Discarding the old 📝 command timeline and rebuilding 🔂 repetition $r."
                    $clockResetRequested = $true
                    break 2
                }
            }
            if ($clockResetRequested) { break }
            if ($global:scriptStopped) { break 2 }
        }
		
		# Catch a clock adjustment at the edge of the scheduled wait.
        if (-not $clockResetRequested -and (Test-ClockAdjustment -LastWallClock ([ref]$lastClockWallTime) -MonotonicClock $clockStopwatch)) {
            Write-Log "System 🕓 clock changed forward/backward before command ⚡ execution. Discarding the old 📝 command timeline and rebuilding 🔂 repetition $r."
			Send-TelegramMessage -message "System 🕓 clock changed forward/backward before command ⚡ execution. Discarding the old 📝 command timeline and rebuilding 🔂 repetition $r."
            $clockResetRequested = $true
        }
        if ($clockResetRequested) { break }

        # Provera pauze pre pokretanja komande
        while ($global:scriptPaused) {
            Write-Log "⚛️ AutoPilot is ⏸️ PAUSED before executing the command. ⌛ Waiting for /resume..."
			Send-TelegramMessage -message "⚛️ AutoPilot is ⏸️ PAUSED before executing the command. ⌛ Waiting for /resume..."
			Sync-PauseStateFromFlag   # 👈 Pause from FLAG
				# 🔹 Temperature - da se proveruva temperatura i dok e pauzirano
                $now = Get-Date
                if (($now - $lastTempCheckTime).TotalSeconds -ge $TempCheckInterval) {
                    Check-TemperatureAndNotify
                    $lastTempCheckTime = $now
                }
                # 🔹 Temperature
			Start-Sleep -Seconds 5
            Process-ManualCommands -lastUpdateId ([ref]$lastTelegramUpdateId)
            if ($global:scriptStopped) { break 2 }
            if (Test-ClockAdjustment -LastWallClock ([ref]$lastClockWallTime) -MonotonicClock $clockStopwatch) {
                Write-Log "System 🕓 clock changed forward/backward while ⏸️ paused before command ⚡ execution. Discarding the old 📝 command timeline and rebuilding 🔂 repetition $r."
				Send-TelegramMessage -message "System 🕓 clock changed forward/backward while ⏸️ paused before command ⚡ execution. Discarding the old 📝 command timeline and rebuilding 🔂 repetition $r."
                $clockResetRequested = $true
                break
            }
        }
        if ($clockResetRequested) { break }
        if ($global:scriptStopped) { break }
		# ⏱️ Marker reached: all commands done and 24h passed -> new cycle.
        if ([object]::ReferenceEquals($cmd, $cycleEndMarker)) {
            Write-Log "⏱️ 24h cycle finished. Starting new cycle."
            break
        }
		# 🧹 Collect this overdue command and continue with the next one.
		if ($cmd.ExecTime -lt (Get-Date).AddMinutes(-5)) {
			$staleCleanupItems += [PSCustomObject]@{
				Command    = [string]$cmd.Command
				ScriptPath = [string]$cmd.ScriptPath
				ExecTime   = $cmd.ExecTime
			}
			continue
		}
		
        # Avtomatski RESTART SHUTDOWN RESTART-SCRIPT ako ne se izvrsi nekoja komanda !!!
		Write-Log "Invocation $($cmd.ScriptPath) -AutoRunOps $($cmd.Command)"
        $scriptName = Split-Path $cmd.ScriptPath -Leaf
		
		# Start skriptata vo background kako Job
			$job = Start-Job -ScriptBlock {
			param($path, $command)
			& "C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe" -ExecutionPolicy Bypass -File $path -AutoRunOps $command -Silent
		    } -ArgumentList $cmd.ScriptPath, $cmd.Command

			$timeout = 355 # vo sekundi vremeto potrebno za da se izvrsi KOMANDA (Auto Manuelna).
			$jobCompleted = $job | Wait-Job -Timeout $timeout
			if ($jobCompleted) {
				try {
					$output = Receive-Job -Job $job
					Write-Log "📝 Result: $output"
					Send-AutoTelegramMessage -Message "➡️ Result from $($cmd.Command) ($scriptName):`n$output"
				} catch {
					Write-Log "⚠️ Error retrieving result from job: $_"
					Send-TelegramMessage -message "⚠️ Error executing command $text ($scriptName)."
				}
			} 
			    else {
			# Timeout - komanda se zaglavi
			$currentTime = Get-Date -Format "HH:mm"
			$hour = (Get-Date).Hour
			Write-Log "⚙️ Command $($cmd.Command) ($scriptName) is 🚧 stuck. Action is being executed according to schedule ($currentTime)."
            Write-Host "⚙️ Command $text ($scriptName) is 🚧 stuck. Action is being executed according to schedule ($currentTime)." -ForegroundColor Blue

			# 1. RESTART SCRIPT  Avtomatski restart na skripta vo 17:00 - 00:00
			if (($hour -ge 07 -and $hour -lt 09) -or ($hour -ge 11 -and $hour -lt 12) -or ($hour -ge 15 -and $hour -lt 19)) {
				Write-Log "(($hour -ge 07 -and $hour -lt 09) -or ($hour -ge 11 -and $hour -lt 12) -or ($hour -ge 15 -and $hour -lt 19)): RESTART of AutoPilot"
				Write-StuckCommandDisplayStatus -Command ([string]$cmd.Command) -ScriptName $scriptName -Action RestartAutoPilot
				Send-TelegramMessage -message "⚙️ Command $($cmd.Command) ($scriptName) is 🚧 stuck. The AutioPilot is 🔄 Restarting..."
				Start-Process -WindowStyle Hidden -FilePath "powershell.exe" -ArgumentList "-ExecutionPolicy Bypass -File `"$PSCommandPath`""
				Stop-WorkerScripts
				Stop-Process -Id $PID
			}
			
			# 2. Vo site drugi slucai, pobaraj odgovor
			Write-StuckCommandDisplayStatus -Command ([string]$cmd.Command) -ScriptName $scriptName -Action AwaitingConfirmation -DisplaySeconds 330
			Send-TelegramMessage -message "⚙️ Command $($cmd.Command) ($scriptName) is 🚧 stuck. Should an automatic 🔄 Restart or ⛔ Shutdown of the PC be executed? Reply with 'Y' or 'N' within the next 5 minutes… Choosing 'N' will cancel the automatic command (🔄 Restart or ⛔ Shutdown) and only the AutoPilot will be 🔄 Restarted."
			
			# Cekaj odgovor do 5 minuti (300 sekundi)
			$startTime = Get-Date
			$response = $null
			
			do {
				Start-Sleep -Seconds 5
				try {
					$updates = Get-Updates
					foreach ($update in $updates) {
						$msgText = ($update.message.text).Trim()
						if ($msgText -cmatch '^[YN]$') {
							$response = $msgText
							break
						} else {
							Send-TelegramMessage -message "⚠️ Incorrectly response. Reply with Y or N."
						}
					}
				} catch {
					Write-Log "Error checking Telegram response: $_"
				}
			}
			while (([datetime]::Now - $startTime).TotalSeconds -lt 300 -and -not $response)

			# Ako nema odgovor vo 5 minuti, default 'Y'
			if (-not $response) {
				$response = 'Y'
				Write-Log "No response within the time limit. Defaulting to 'Y'"
			}
			
			# Odluči akcija spored odgovor
			if ($response -eq 'Y') {
				# RESTART PC 09:00 - 10:00, 13:00 - 15:00, 21:00 - 23:00
				if (($hour -ge 09 -and $hour -lt 10) -or ($hour -ge 13 -and $hour -lt 15) -or ($hour -ge 21 -and $hour -lt 23)) {
					Write-Log "(($hour -ge 09 -and $hour -lt 10) -or ($hour -ge 13 -and $hour -lt 15) -or ($hour -ge 21 -and $hour -lt 23)): RESTART of PC" 
					Write-StuckCommandDisplayStatus -Command ([string]$cmd.Command) -ScriptName $scriptName -Action RestartPC
					Send-TelegramMessage -message "PC RESTART 🔄 is being Executed..."
					Invoke-Expression $restartCmd
				}
				# SHUTDOWN PC за сите други опсези
				elseif (($hour -ge 00 -and $hour -lt 24)) { #(($hour -ge 15 -and $hour -lt 23) -or ($hour -ge 23 -and $hour -lt 24) -or ($hour -ge 0 -and $hour -lt 6)) Full Code 
					Write-Log "00:00 - 24:00: SHUTDOWN of PC"
					Write-StuckCommandDisplayStatus -Command ([string]$cmd.Command) -ScriptName $scriptName -Action ShutdownPC
					Send-TelegramMessage -message "PC SHUTDOWN ⛔ is being Executed..."
					Invoke-Expression $shutdownCmd
				}
				else {
					Write-Log "Unknown time range. No action is taken."
					Send-TelegramMessage -message "⚠️ Unknown time range. No action is taken."
				}
			}

			# DEFAULT RESTART SCRIPT
			elseif ($response -eq 'N') {
				Write-Log "The User replied 'N'. Only the AutoPilot is Restarting."
				Write-StuckCommandDisplayStatus -Command ([string]$cmd.Command) -ScriptName $scriptName -Action CancelledRestart
				Send-TelegramMessage -message "The Automatic Command is ❌ Stopped. Only the AutoPilot is 🔄 Restarting..."
				Start-Process -WindowStyle Hidden -FilePath "powershell.exe" -ArgumentList "-ExecutionPolicy Bypass -File `"$PSCommandPath`""
				Stop-WorkerScripts
				Stop-Process -Id $PID
			}
           
		    # Resetiraj Telegram offset
            try {
                $lastUpdates = Get-Updates
                if ($lastUpdates.Count -gt 0) {
                    $maxUpdateId = ($lastUpdates | Sort-Object update_id -Descending | Select-Object -First 1).update_id
                    $nextOffset = $maxUpdateId + 1
                    $resetUri = "https://api.telegram.org/bot$telegramBotToken/getUpdates?offset=$nextOffset"
                    Invoke-RestMethod -Uri $resetUri -Method Get -TimeoutSec $global:TgTimeoutSec -ErrorAction SilentlyContinue
                    Write-Log "Telegram offset resetiran na $nextOffset"
                }
            } catch {
                Write-Log "Failed attempt to reset Telegram offset: $_"
					}
			}	

        # Čekaj delay posle izvršenja komande
        Start-Sleep -Seconds $cmd.DelaySeconds
        Process-ManualCommands -lastUpdateId ([ref]$lastTelegramUpdateId)
        # Detect clock changes that happened while the command was running or
        # during its existing post-command delay; keep all command logic intact.
        if (Test-ClockAdjustment -LastWallClock ([ref]$lastClockWallTime) -MonotonicClock $clockStopwatch) {
            Write-Log "System 🕓 clock changed forward/backward during command ⚡ execution. Discarding the old 📝 command timeline and rebuilding 🔂 repetition $r."
			Send-TelegramMessage -message "System 🕓 clock changed forward/backward during command ⚡ execution. Discarding the old 📝 command timeline and rebuilding 🔂 repetition $r."
            $clockResetRequested = $true
            break
        }
    }
	
	# 🧹 Cleaner end code
	if ($staleCleanupItems.Count -gt 0) {
    Send-StaleCleanupSummary -Items $staleCleanupItems
    $staleCleanupItems = @()
    }
	
    # Rebuild the same repetition from the current clock without incrementing $r.
    if ($clockResetRequested) {
        Write-Log "Old 📝 schedule discarded after a 🕓 clock adjustment; rebuilding 🔂 repetition $r from the current 🕒 time."
		Send-TelegramMessage -message "Old 📝 schedule discarded after a 🕓 clock adjustment; rebuilding 🔂 repetition $r from the current 🕒 time."
        continue
    }
	$completedLabel = if ($maxRuns -eq 0) { "LOOP" } else { "$r of $maxRuns" }
	Write-Log "🔂 Repetition number $completedLabel Completed." -Display
    if ($AutoPilotTelegramEnabled) {
		$repeatLabel = if ($maxRuns -eq 0) { "LOOP" } else { "Repetition $r of $maxRuns" }
		Send-TelegramMessage -message "🔂 $repeatLabel Completed."
	}

    $r++
}

# ================= COMPLETED =================
$global:runStatus = "Finished"
$global:finishReason = "Completed"
@{
    runId          = $global:runId
    status         = $global:runStatus
    reason         = $global:finishReason
    skippedDay     = $global:skippedDay
    totalCompleted = ($r - 1)
    cycle          = ($r - 1)
    total          = if ($maxRuns -eq 0) { "LOOP" } else { $maxRuns }
    timestamp      = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
} | ConvertTo-Json -Depth 5 | Set-Content "$PSScriptRoot\JSON\autopilot_state.json"
# ==============================================
Write-Host "" 
Write-Log "=== 🏁 END OF AUTOPILOT ===" -Display
Write-Host ""
if ($AutoPilotTelegramEnabled) {
    $endTime = Get-Date -Format "📆 yyyy-MM-dd 🕒 HH:mm:ss"
    $duration = ((Get-Date) - $scriptStartTime).ToString("hh\:mm\:ss")
    $message = "🏁 AutoPilot has Finished...`n🕒 End: $endTime`n⏳ Execution time: $duration`n🔂 Repetitions: $($r - 1)"
	Write-Host "🏁 AutoPilot has Finished...`n🕒 End: $endTime`n⏳ Execution time: $duration`n🔂 Repetitions: $($r - 1)" -ForegroundColor DarkGreen
	Write-Host ""
    Send-TelegramMessage -message $message
}
# ⛔ Stop All Worker Scripts
Stop-WorkerScripts
# Za da ostane skriptata 35 sekundi pred da se zatvori:
Write-Host " ⚠️ AutoPilot will Close in 35 seconds ..." -ForegroundColor Red
Write-Host ""
Write-Host " 🔰 AutoPilot by Ivance" -ForegroundColor Blue
Write-Host "===============================" -ForegroundColor Cyan
Start-Sleep -Seconds 35
############################################################################################################################################################################################ 888 AutoPilot Script.

#  Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass

#  Set-ExecutionPolicy -Scope Process -ExecutionPolicy Restricted

#  Set-ExecutionPolicy -Scope LocalMachine -ExecutionPolicy Restricted 

#  Set-ExecutionPolicy -Scope CurrentUser -ExecutionPolicy RemoteSigned

#  Set-ExecutionPolicy Restricted -Scope CurrentUser -Force  (Full Locked)

#  Set-ExecutionPolicy Restricted -Scope LocalMachine  (Full Locked)