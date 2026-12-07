param(
    [int]$SampleIntervalSeconds = $null,
    [string]$DllPath = "$PSScriptRoot\Dll\LibreHardwareMonitorLib.dll"
)

# === Path do JSON config ===
$configPath = "$PSScriptRoot\JSON\settings.json"

# === Load config safely ===
$config = $null
if (Test-Path $configPath) {
    try {
        $config = Get-Content $configPath -Raw | ConvertFrom-Json
    } catch {
        Write-Warning "Error parsing settings.json. Using default values."
        $config = $null
    }
} else {
    Write-Warning "settings.json not found. Using default values."
}

# === SampleIntervalSeconds (JSON → default) ===
if (-not $SampleIntervalSeconds) {
    if (
        $config -and
        $config.HardwareMonitor -and
        $config.HardwareMonitor.SampleIntervalSeconds -and
        ($config.HardwareMonitor.SampleIntervalSeconds -is [int]) -and
        ($config.HardwareMonitor.SampleIntervalSeconds -gt 0)
    ) {
        $SampleIntervalSeconds = $config.HardwareMonitor.SampleIntervalSeconds
    } else {
        $SampleIntervalSeconds = 300
    }
}

# Проверка за админ
If (-NOT ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole] "Administrator")) {
    Write-Warning "The script must be run as Administrator!"
    if (-not $Silent) { Pause }
    Exit
}

# === Funktion for Temp ===
function Get-Temperatures {
	param(
		[string]$DllPath = "$PSScriptRoot\Dll\LibreHardwareMonitorLib.dll"
	)

	if (-not ("LibreHardwareMonitor.Hardware.Computer" -as [type])) {
		try {
			Add-Type -Path $DllPath
		} catch {
			return "Error: Cannot load the DLL file at the specified path $DllPath."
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
$hwNameCount = @{}   # колку уреди со исто име се сретнати (за 2+ идентични уреди, на пр. два исти диска)

foreach ($hardware in $computer.Hardware) {
	$hardware.Update()
	$hwTypeStr = $hardware.HardwareType.ToString()
	$hwKey = [string]$hardware.Name; $hwNameCount[$hwKey] = 1 + [int]$hwNameCount[$hwKey]

	foreach ($sensor in $hardware.Sensors) {
		if ($sensor.SensorType -eq [LibreHardwareMonitor.Hardware.SensorType]::Temperature) {
			if ($null -eq $sensor.Value -or $sensor.Name -match "Distance to TjMax") {
				if ($null -eq $sensor.Value) { $null = $failures.Add("$($hardware.Name) - $($sensor.Name)") }
				continue
			}

			if ($hwTypeStr -eq "Motherboard") { $motherboardTempFound = $true }
			if ($hwTypeStr -eq "GpuAmd" -or $hwTypeStr -eq "GpuNvidia") { $gpuTempFound = $true }

			$obj = [PSCustomObject]@{
				HardwareType = $hwTypeStr
				HardwareName = $hardware.Name
				HardwareIndex = $hwNameCount[$hwKey]
				Sensor       = $sensor.Name
				TemperatureC = $sensor.Value
			}
			$null = $result.Add($obj)
		}
	}
}

$computer.Close()
return $result
}

# === Funktion for Power (Watt) - CPU i GPU ===
function Get-PowerWatts {
	param(
		[string]$DllPath = "$PSScriptRoot\Dll\LibreHardwareMonitorLib.dll"
	)

	if (-not ("LibreHardwareMonitor.Hardware.Computer" -as [type])) {
		try {
			Add-Type -Path $DllPath
		} catch {
			return @{}
		}
	}

	# Интегрирани AMD/Intel GPU (нивната потрошувачка е веќе внатре во CPU Package, не се брои двојно); NVIDIA GPU секогаш се мерат
	$integratedGpuPattern = '\bUHD\b|\bIris\b|HD Graphics|Radeon\(TM\) Graphics|Radeon Graphics|\b\d{3}M\b|Vega \d+ Graphics'

	$computer = New-Object LibreHardwareMonitor.Hardware.Computer
	$computer.IsCpuEnabled = $true
	$computer.IsGpuEnabled = $true
	$computer.Open()

	$watts = [ordered]@{}
	try {
		# Power сензорите се пресметуваат од разлика меѓу две читања, затоа 2 x Update() со пауза
		foreach ($hardware in $computer.Hardware) { $hardware.Update() }
		Start-Sleep -Seconds 2
		foreach ($hardware in $computer.Hardware) { $hardware.Update() }

		foreach ($hardware in $computer.Hardware) {
			$hwTypeStr = $hardware.HardwareType.ToString()
			$powerSensor = $null

			if ($hwTypeStr -eq "Cpu") {
				$prefix = "CPU"
				$powerSensor = $hardware.Sensors | Where-Object {
					$_.SensorType -eq [LibreHardwareMonitor.Hardware.SensorType]::Power -and $_.Name -match 'Package'
				} | Select-Object -First 1
			}
			elseif ($hwTypeStr -in @("GpuNvidia","GpuAmd","GpuIntel")) {
				if ($hwTypeStr -ne "GpuNvidia" -and $hardware.Name -match $integratedGpuPattern) { continue }
				$prefix = "GPU"
				$gpuPowerSensors = @($hardware.Sensors | Where-Object { $_.SensorType -eq [LibreHardwareMonitor.Hardware.SensorType]::Power })
				$powerSensor = $gpuPowerSensors | Where-Object { $_.Name -eq 'GPU Package' } | Select-Object -First 1
				if (-not $powerSensor) {
					$powerSensor = $gpuPowerSensors | Where-Object { $_.Name -eq 'GPU Power' } | Select-Object -First 1
				}
			}
			else { continue }

			if (-not $powerSensor) { continue }

			# Уникатно име на колона (и за 2+ CPU / 2+ GPU, дури и со исто име)
			$cleanName = $hardware.Name -replace '\s','_' -replace '[^a-zA-Z0-9_]',''
			$key = "${prefix}_${cleanName}_Power"
			$n = 2
			while ($watts.Contains($key)) { $key = "${prefix}_${cleanName}_${n}_Power"; $n++ }

			$watts[$key] = if ($null -eq $powerSensor.Value) { $null } else { [math]::Round([double]$powerSensor.Value, 2) }
		}
	}
	finally {
		$computer.Close()
	}
	return $watts
}

# === Popup предупредувања за поместување на часот (модерен WPF прозорец) ===
# Ја гради скриптата за прозорецот: $Mode = 'ok' (само OK) или 'yesno' (Yes/No); пораката оди како Base64
function Get-ModernPopupScript {
	param([string]$Mode, [string]$Text)
	$template = @'
Add-Type -AssemblyName PresentationFramework
$mode = '__MODE__'
$message = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('__MSG__'))
$xaml = '<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml" WindowStyle="None" AllowsTransparency="True" Background="Transparent" ResizeMode="NoResize" SizeToContent="Height" Width="500" WindowStartupLocation="CenterScreen" Topmost="True" FontFamily="Segoe UI" Title="SystemMonitorWorker - Time Warning">
<Window.Resources>
<Style x:Key="PopupButton" TargetType="Button">
<Setter Property="Foreground" Value="#FFFFFFFF"/>
<Setter Property="FontSize" Value="13"/>
<Setter Property="FontWeight" Value="SemiBold"/>
<Setter Property="Cursor" Value="Hand"/>
<Setter Property="Margin" Value="10,0,0,0"/>
<Setter Property="Padding" Value="18,9"/>
<Setter Property="Template">
<Setter.Value>
<ControlTemplate TargetType="Button">
<Border x:Name="bd" Background="{TemplateBinding Background}" CornerRadius="8" Padding="{TemplateBinding Padding}">
<ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
</Border>
<ControlTemplate.Triggers>
<Trigger Property="IsMouseOver" Value="True"><Setter TargetName="bd" Property="Opacity" Value="0.85"/></Trigger>
<Trigger Property="IsPressed" Value="True"><Setter TargetName="bd" Property="Opacity" Value="0.7"/></Trigger>
</ControlTemplate.Triggers>
</ControlTemplate>
</Setter.Value>
</Setter>
</Style>
</Window.Resources>
<Border Margin="18" CornerRadius="14" Background="#FF1F2430" BorderBrush="#FF343B4D" BorderThickness="1">
<Border.Effect><DropShadowEffect BlurRadius="26" ShadowDepth="0" Opacity="0.6" Color="Black"/></Border.Effect>
<StackPanel>
<Border Height="5" CornerRadius="14,14,0,0" Background="#FFF5A524"/>
<StackPanel Orientation="Horizontal" Margin="26,22,26,8">
<Border Width="42" Height="42" CornerRadius="21" Background="#33F5A524">
<TextBlock Text="&#x26A0;" FontFamily="Segoe UI Symbol" FontSize="22" Foreground="#FFF5A524" HorizontalAlignment="Center" VerticalAlignment="Center"/>
</Border>
<StackPanel Margin="14,0,0,0" VerticalAlignment="Center">
<TextBlock x:Name="TitleText" Text="Time Warning" FontSize="19" FontWeight="Bold" Foreground="#FFFFFFFF"/>
<TextBlock Text="SystemMonitorWorker" FontSize="11" Foreground="#FF8B93A7"/>
</StackPanel>
</StackPanel>
<TextBlock x:Name="MsgText" Margin="26,8,26,22" TextWrapping="Wrap" FontSize="13.5" LineHeight="20" Foreground="#FFD5DAE6"/>
<StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="26,0,26,22">
<Button x:Name="BtnNo" Content="No, stop the worker" Style="{StaticResource PopupButton}" Background="#FF3A4156"/>
<Button x:Name="BtnYes" Content="Yes, create new state.json" Style="{StaticResource PopupButton}" Background="#FFF5A524" Foreground="#FF1F2430"/>
<Button x:Name="BtnOk" Content="OK" Style="{StaticResource PopupButton}" Background="#FFF5A524" Foreground="#FF1F2430" MinWidth="90"/>
</StackPanel>
</StackPanel>
</Border>
</Window>'
$win = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader ([xml]$xaml)))
$win.FindName('MsgText').Text = $message
$btnYes = $win.FindName('BtnYes'); $btnNo = $win.FindName('BtnNo'); $btnOk = $win.FindName('BtnOk')
$global:popupResult = 11
if ($mode -eq 'yesno') {
    $btnOk.Visibility = 'Collapsed'
    $win.FindName('TitleText').Text = 'Time Warning - action required'
} else {
    $btnYes.Visibility = 'Collapsed'
    $btnNo.Visibility = 'Collapsed'
}
$btnYes.Add_Click({ $global:popupResult = 10; $win.Close() })
$btnNo.Add_Click({ $global:popupResult = 11; $win.Close() })
$btnOk.Add_Click({ $win.Close() })
$win.Add_KeyDown({ if ($_.Key -eq 'Escape') { $win.Close() } })
$win.Add_MouseLeftButtonDown({ try { $win.DragMove() } catch {} })
$null = $win.ShowDialog()
exit $global:popupResult
'@
	$msgB64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Text))
	return $template.Replace('__MODE__', $Mode).Replace('__MSG__', $msgB64)
}

# Информативен popup (само OK), во посебен процес: останува и откако Worker-от ќе се исклучи
function Show-TimeWarningPopup {
	param([string]$Text)
	try {
		$encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes((Get-ModernPopupScript -Mode 'ok' -Text $Text)))
		Start-Process -FilePath "powershell.exe" -ArgumentList @("-NoProfile","-STA","-ExecutionPolicy","Bypass","-WindowStyle","Hidden","-EncodedCommand",$encoded) -WindowStyle Hidden | Out-Null
	} catch {
		Add-Content -Path $Global:LogFile -Value "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] Warning: popup could not be shown: $($_.Exception.Message)"
	}
}

# Popup со избор Yes/No; чека на одговор. Враќа $true ако корисникот избрал Yes (state.json да се креира на ново), инаку $false
function Show-StateResetPrompt {
	param([string]$Text)
	try {
		if (-not [Environment]::UserInteractive) { return $false }
		$encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes((Get-ModernPopupScript -Mode 'yesno' -Text $Text)))
		$proc = Start-Process -FilePath "powershell.exe" -ArgumentList @("-NoProfile","-STA","-ExecutionPolicy","Bypass","-WindowStyle","Hidden","-EncodedCommand",$encoded) -WindowStyle Hidden -Wait -PassThru
		return ($proc.ExitCode -eq 10)
	} catch {
		Add-Content -Path $Global:LogFile -Value "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] Warning: popup could not be shown: $($_.Exception.Message)"
		return $false
	}
}

# === CSV помошни функции (нови уреди) ===
# Имиња на колони од заглавието (прв ред) на CSV
function Get-CsvHeader {
	param([string]$Path)
	@((Get-Content -Path $Path -TotalCount 1) -split ',' | ForEach-Object { $_.Trim().Trim('"') } | Where-Object { $_ })
}

# Колони што ги нема во заглавието (нов уред) се додаваат на крајот; стариот запис останува (за новите колони е празно). Враќа додадени колони
function Sync-CsvColumns {
	param([string]$Path, [string[]]$Columns)
	$ErrorActionPreference = 'Stop'   # грешките да се фатат во catch на Sync-DeviceColumns и да се запишат во логот
	if (-not (Test-Path $Path) -or ((Get-Item $Path).Length -eq 0)) { return }
	$existing = @(Get-CsvHeader -Path $Path)
	$missing = @($Columns | Where-Object { $_ -and ($existing -notcontains $_) })
	if ($missing.Count -eq 0) { return }
	$rows = @(Import-Csv -Path $Path)
	if ($rows.Count -eq 0) { Remove-Item -Path $Path -Force; return }   # само заглавие, без податоци: следниот запис го создава на ново
	foreach ($r in $rows) { foreach ($m in $missing) { $r | Add-Member -NotePropertyName $m -NotePropertyValue "" } }
	$rows | Export-Csv -Path "$Path.tmp" -NoTypeInformation -Force
	Move-Item -Path "$Path.tmp" -Destination $Path -Force
	return $missing
}

# Проверка за нови уреди (нови колони) во CSV: обичниот CSV САМО на старт на worker-от; *_all.csv при запис на дневниот просек
function Sync-DeviceColumns {
	param([string]$Csv, $Obj)
	try {
		$added = @(Sync-CsvColumns -Path $Csv -Columns @($Obj.PSObject.Properties.Name | Where-Object { $_ -ne 'Timestamp' }))
		if ($added.Count -gt 0) { Add-Content -Path $Global:LogFile -Value "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] New device detected. Column(s) added to $(Split-Path $Csv -Leaf): $($added -join ', ')" }
	} catch {
		Add-Content -Path $Global:LogFile -Value "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] Warning: could not add new device columns to $(Split-Path $Csv -Leaf): $($_.Exception.Message)"
	}
}

# Патека до AutoPilot.ps1
$autoPilotPath = Join-Path $PSScriptRoot "Autopilot.ps1"

# Cooldown од 500 секунди за CPU-friendly проверка
$autoCheckCooldown = 0
$autoPilotActive = $true

# Иницијализација на лог пред првата порака 
$timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
$Global:monitoringLogsFolder = "$PSScriptRoot\Autopilot_Data\Monitoring_Logs"
if (-not (Test-Path $Global:monitoringLogsFolder)) { New-Item -Path $Global:monitoringLogsFolder -ItemType Directory | Out-Null }
$Global:LogFile = "$Global:monitoringLogsFolder\monitoring_$(Get-Date -Format 'yyyy-MM-dd').txt"
if (-not (Test-Path $Global:LogFile)) { New-Item -Path $Global:LogFile -ItemType File | Out-Null }

Add-Content -Path $Global:LogFile -Value "[${timestamp}] Monitoring has STARTED."

# --- Детекција на поместување на часот (Stopwatch не зависи од системскиот часовник) ---
$Global:PrevWall = $null
$Global:PrevMono = 0
$Global:MonoClock = [System.Diagnostics.Stopwatch]::StartNew()

# --- Проверка за нови уреди: само еднаш, на старт на worker-от ---
$Global:DevicesChecked = $false
$Global:PowerDevicesChecked = $false
$Global:GpuTempMulti = $null   # 1 или 2+ GPU за температура: се одредува на старт (прв циклус)

# === GLAVEN LOOP ===
while ($true) {
    $cycleWatch = [System.Diagnostics.Stopwatch]::StartNew()   # почеток на циклусот (за точен интервал; не зависи од системскиот часовник)
# --- Проверка дали AutoPilot.ps1 е активен (секои 500 секунди) ---
    if ($autoCheckCooldown -le 0) {
        $autoPilotActive = $false
        try {
            # земи ги сите powershell процеси
            $processes = Get-Process -Name "powershell" -ErrorAction SilentlyContinue
            foreach ($p in $processes) {
                try {
                    $procInfo = Get-CimInstance Win32_Process -Filter "ProcessId = $($p.Id)"
                    if ($procInfo -and $procInfo.CommandLine -and
                        ($procInfo.CommandLine -match [regex]::Escape($autoPilotPath))) {

                        $autoPilotActive = $true
                        break
                    }
                } catch {
                    # Ignore единични грешки
                }
            }
        }
        catch {
            $autoPilotActive = $false
        }
        # следната проверка по 500 секунди
        $autoCheckCooldown = 500
    }
    # --- Ако AutoPilot не работи → Stop Monitoring ---
    if (-not $autoPilotActive) {

        $timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
        # секогаш пиши во истиот stop.flag
        $monitoringStopFlag = Join-Path $Global:monitoringLogsFolder "monitoring_stop.flag"
        Set-Content -Path $monitoringStopFlag -Value $timestamp -Encoding UTF8
        Write-Host "AutoPilot.ps1 not Active. Monitoring will Stop in $timestamp."
        Add-Content -Path $Global:LogFile -Value "[${timestamp}] AutoPilot.ps1 not Active. Monitoring STOPPED. Time: $timestamp"
        Add-Content -Path $Global:LogFile -Value "[${timestamp}] SystemMonitorWorker is Stopping because AutoPilot is not Running. Time: $timestamp"
        break
    }
    # намали cooldown според Sample interval
    $autoCheckCooldown -= $SampleIntervalSeconds

    # --- Поместување на часот: до 60 мин (напред/назад) само лог; повеќе од 60 мин назад: лог + popup + исклучување ---
    $wallNow = Get-Date
    if ($null -ne $Global:PrevWall) {
        # разлика меѓу часовникот и Stopwatch од претходниот циклус = колку е поместен часот
        $driftMin = (($wallNow - $Global:PrevWall).TotalSeconds - ($Global:MonoClock.Elapsed.TotalSeconds - $Global:PrevMono)) / 60
        if ([math]::Abs($driftMin) -gt 1) {
            $driftDir = if ($driftMin -lt 0) { "BACK" } else { "FORWARD" }
            $driftText = "System time moved $driftDir by about $([math]::Abs([math]::Round($driftMin,1))) minutes."
            $driftStamp = $wallNow.ToString('yyyy-MM-dd HH:mm:ss')
            if ($driftMin -lt -70) {
                $driftText += " More than 60 minutes back - the worker is stopping."
                Add-Content -Path $Global:LogFile -Value "[$driftStamp] Warning: $driftText"
                Show-TimeWarningPopup -Text "$driftText On the next start you will be offered to create a new state.json if the date is behind it."
                break
            }
            elseif ($driftMin -gt -70 -and $driftMin -lt 70) {
                $driftText += " Within 60 minutes (e.g. daylight saving) - continuing normally."
            }
            else {
                $driftText += " Continuing normally."
            }
            Add-Content -Path $Global:LogFile -Value "[$driftStamp] Warning: $driftText"
        }
    }
    $Global:PrevWall = $wallNow
    $Global:PrevMono = $Global:MonoClock.Elapsed.TotalSeconds
	
# --- Update hardware sensors using Get-Temperatures function ---
$tempData = Get-Temperatures -DllPath $DllPath

$cpuTempVal = $gpuTempVal = $mbTempVal = $null
$diskTemps = @{}
$gpuTemps = [ordered]@{}   # GPU температури по уред (за 2+ GPU)

foreach ($item in $tempData) {
	if ($null -eq $item.TemperatureC) { continue }  # прескокни ако нема вредност (0 е валидна вредност)

	$tempRounded = [math]::Round([double]$item.TemperatureC, 2)  # заокружи на 1 децимала

	$devName = if ($item.HardwareIndex -gt 1) { "$($item.HardwareName) $($item.HardwareIndex)" } else { [string]$item.HardwareName }   # 2+ исти уреди: " 2", " 3"...
	switch ($item.HardwareType) {
		"Cpu"         { $cpuTempVal = $tempRounded }
		"GpuAmd"      { $gpuTempVal = $tempRounded; $gpuTemps[$devName] = $tempRounded }
		"GpuNvidia"   { $gpuTempVal = $tempRounded; $gpuTemps[$devName] = $tempRounded }
		"Motherboard" { $mbTempVal  = $tempRounded }
		"Storage"     { $diskTemps[$devName] = $tempRounded }
	}
}

# --- CPU / RAM Load ---
$osInfo = Get-WmiObject Win32_OperatingSystem
$ramUsage = $osInfo.TotalVisibleMemorySize - $osInfo.FreePhysicalMemory
$ramUsagePercent = [math]::Round(($ramUsage / $osInfo.TotalVisibleMemorySize) * 100, 2)

# Uzimanje trenutnog CPU Load
$cpuLoad = (Get-Counter '\Processor(_Total)\% Processor Time').CounterSamples.CookedValue

	############################ CODE MONITORING CSV FAJLOVI ############################
	$timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
	$dataFolder = "$PSScriptRoot\Data"
	if (-not (Test-Path $dataFolder)) { New-Item -Path $dataFolder -ItemType Directory | Out-Null }

	# --- Патеки на CSV и JSON ---
	$tempCsv     = "$dataFolder\temperatures.csv"
	$loadCsv     = "$dataFolder\load.csv"
	$diskCsv     = "$dataFolder\disk.csv"
	$tempAllCsv  = "$dataFolder\temperatures_all.csv"
	$loadAllCsv  = "$dataFolder\load_all.csv"
	$diskAllCsv  = "$dataFolder\disk_all.csv"
	$powerCsv    = "$dataFolder\power.csv"
	$powerAllCsv = "$dataFolder\power_all.csv"
	$stateFile   = "$dataFolder\state.json"

	# --- Вчитување на состојба од JSON ---
	if (Test-Path $stateFile) {
		try {
			$state = Get-Content $stateFile | ConvertFrom-Json
			$Global:LastDailyAverageDate = [datetime]$state.LastDailyAverageDate
			$Global:LastCleanupDate = [datetime]$state.LastCleanupDate
		}
		catch {
			Write-Warning "Corrupted *state.json* file detected. Resetting the file..."
			try { Remove-Item $stateFile -Force -ErrorAction SilentlyContinue } catch {}

			# Постави default состојби ако JSON е оштетен
			$Global:LastDailyAverageDate = (Get-Date).AddDays(-1)
			$Global:LastCleanupDate = (Get-Date).AddDays(-35)

			# Логирај само ако навистина е детектиран оштетен фајл
			if ($Global:LogFile) {
				Add-Content -Path $Global:LogFile -Value "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] Warning: *state.json* it was corrupted and has been Reset."
			}
		}
	}
	else {
		# Ако фајлот не постои — иницијализирај нова состојба
		$Global:LastDailyAverageDate = (Get-Date).AddDays(-1)
		$Global:LastCleanupDate = (Get-Date).AddDays(-35)
	}

	$today = (Get-Date).Date
	$currentDateStr = (Get-Date -Format 'yyyy-MM-dd')

	# --- Иницијализација на лог фолдер ---
	$Global:monitoringLogsFolder = "$PSScriptRoot\Autopilot_Data\Monitoring_Logs"
	if (-not (Test-Path $Global:monitoringLogsFolder)) { New-Item -Path $Global:monitoringLogsFolder -ItemType Directory | Out-Null }

	# --- Дефинирање на дневен лог ---
	if (-not $Global:monitoringDate -or $Global:monitoringDate -ne $currentDateStr) {
		$Global:monitoringDate = $currentDateStr
		$Global:LogFile = "$Global:monitoringLogsFolder\monitoring_$Global:monitoringDate.txt"
		Add-Content -Path $Global:LogFile -Value "[$timestamp] New day detected. Creating a new log file."
	}
	if (-not (Test-Path $Global:LogFile)) { New-Item -Path $Global:LogFile -ItemType File | Out-Null }

	# --- Helper: функција за дневен просек ---
	function Write-DailyAverage($src, $dest, $cols, $date) {
		if (-not (Test-Path $src)) { return }

		# --- Заштита од дупликат: ако за тој датум веќе има ред во *_all.csv, не запишувај повторно ---
		if (Test-Path $dest) {
			$dateStr = $date.ToString('yyyy-MM-dd')
			if (Import-Csv $dest | Where-Object { $_.Date -eq $dateStr }) { return }
		}
		$data = Import-Csv $src | Where-Object { $_.Timestamp -and $_.Timestamp.Trim() -ne "" } |
				Where-Object { try { ([datetime]$_.Timestamp).Date -eq $date } catch { $false } }
		if ($data.Count -eq 0) { return }

		$avg = [ordered]@{ Date = $date.ToString('yyyy-MM-dd') }
		foreach ($c in $cols) {
			if ($data[0].PSObject.Properties[$c]) {
				$vals = $data | ForEach-Object { 
					$val = $_.$c
					if ($val -match '^-?\d+(\.\d+)?$') { [double]$val } 
				} | Where-Object { $_ -ne $null }
				$avg[$c + "_Avg"] = if ($vals.Count -gt 0) { [math]::Round(($vals | Measure-Object -Average).Average, 2) } else { "" }
			} else { $avg[$c + "_Avg"] = "" }
		}
		$avgRow = [pscustomobject]$avg
		Sync-DeviceColumns -Csv $dest -Obj $avgRow   # нови колони од обичниот CSV (ако ги има) се додаваат; ако нема, старата логика
		$avgRow | Export-Csv -Path $dest -NoTypeInformation -Append:$true -Force
		return $true
	}

	# --- Helper: дневен просек за Power ---
	function Write-PowerDailyAverage($src, $dest, $date) {
		if (-not (Test-Path $src)) { return }

		# --- Заштита од дупликат (само за power): ако за тој датум веќе има ред во power_all.csv, не запишувај повторно ---
		if (Test-Path $dest) {
			$dateStr = $date.ToString('yyyy-MM-dd')
			if (Import-Csv $dest | Where-Object { $_.Date -eq $dateStr }) { return }
		}

		$data = Import-Csv $src | Where-Object { $_.Timestamp -and $_.Timestamp.Trim() -ne "" } |
				Where-Object { try { ([datetime]$_.Timestamp).Date -eq $date } catch { $false } }
		$data = @($data | Where-Object { $null -ne $_ })
		if ($data.Count -eq 0) { return }

		$cols = @($data[0].PSObject.Properties.Name | Where-Object { $_ -match '_Power$' })

		$avg = [ordered]@{ Date = $date.ToString('yyyy-MM-dd') }
		foreach ($c in $cols) {
			$vals = @($data | ForEach-Object {
				$val = $_.$c
				if ($val -match '^-?\d+(\.\d+)?$') { [double]$val }
			} | Where-Object { $_ -ne $null })
			$avg[$c + "_Avg"] = if (@($vals).Count -gt 0) { [math]::Round(($vals | Measure-Object -Average).Average, 2) } else { "" }
		}

		$avgRow = [pscustomobject]$avg
		Sync-DeviceColumns -Csv $dest -Obj $avgRow   # нови колони од обичниот CSV (ако ги има) се додаваат; ако нема, старата логика
		$avgRow | Export-Csv -Path $dest -NoTypeInformation -Append:$true -Force
		return $true
	}

	# --- Проверка за назадно време, само логирање ---
	if ($today -lt $Global:LastDailyAverageDate.Date) {
		Add-Content -Path $Global:LogFile -Value "[$timestamp] Warning: Retrograde data detected ($today). Stopping the calculation of the daily average."
		# --- Popup: часот е зад датумот во state.json; опција state.json да се креира на ново ---
		$resetText = "System time ($($today.ToString('yyyy-MM-dd'))) is behind the last saved date in state.json ($($Global:LastDailyAverageDate.ToString('yyyy-MM-dd'))), so the worker will not run.`n`nCreate a NEW state.json so the worker can run?`n`nYes = create a new state.json and continue`nNo = stop the worker"
		if (Show-StateResetPrompt -Text $resetText) {
			try { Remove-Item $stateFile -Force -ErrorAction SilentlyContinue } catch {}
			$Global:LastDailyAverageDate = (Get-Date).AddDays(-1)
			$Global:LastCleanupDate = (Get-Date).AddDays(-35)
			Add-Content -Path $Global:LogFile -Value "[$timestamp] Info: state.json was recreated by user choice. The worker continues."
		}
		else {
			Add-Content -Path $Global:LogFile -Value "[$timestamp] Info: state.json was not recreated. The worker stops."
			return
		}
	}

	# --- Start poraka (ednokratno) ---
	$monitoringLogsFolder = "$PSScriptRoot\Autopilot_Data\Monitoring_Logs"
	$monitoringStartFlag = Join-Path $monitoringLogsFolder "monitoring_start.flag"
	# Проверка дали worker процесот е активен (WMI се извршува само ако start flag не постои, и само над powershell.exe процесите)
	if (-not (Test-Path $monitoringStartFlag)) {
		$workerRunning = Get-WmiObject Win32_Process -Filter "Name = 'powershell.exe'" | Where-Object {
			$_.Name -eq "powershell.exe" -and $_.CommandLine -match "SystemMonitorWorker\.ps1"
		}
		# Креирај start flag само ако процесот не работи и flag не постои
		if (-not $workerRunning) {
			$timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
			# Зачувај timestamp во лог
			Add-Content -Path $Global:LogFile -Value "[$timestamp] Monitoring Started at $timestamp"
			# Зачувај timestamp во start flag (секогаш истиот фајл)
			Set-Content -Path $monitoringStartFlag -Value $timestamp -Encoding UTF8
		}
	}

	# === ГЛАВНА ЛОГИКА: собирање на податоци ===
		# --- Температури ---
		$tempObj = [PSCustomObject]@{
			Timestamp = $timestamp
			CPU_Temp  = $cpuTempVal
			GPU_Temp  = $gpuTempVal
			MB_Temp   = $mbTempVal
		}
		# --- GPU температури: 1 GPU = колона GPU_Temp (како досега); 2+ GPU = посебна колона за секој GPU. Одлуката и колоните се одредуваат САМО на старт (прв циклус) ---
		if ($null -eq $Global:GpuTempMulti) {
			$Global:GpuColMap = [ordered]@{}   # GPU име -> име на колона
			foreach ($gpuName in $gpuTemps.Keys) { $Global:GpuColMap[$gpuName] = "GPU_$($gpuName -replace '\s','_' -replace '[^a-zA-Z0-9_]','')_Temp" }
			$Global:GpuTempMulti = ($Global:GpuColMap.Count -gt 1)
			$Global:GpuTempCols = @("GPU_Temp")
			if ($Global:GpuTempMulti) {
				$Global:GpuTempCols = @($Global:GpuColMap.Values)
				# ако CSV веќе има стара колона GPU_Temp (од 1 GPU), и за неа продолжува да се пресметува дневен просек
				if ((Test-Path $tempCsv) -and ((Get-CsvHeader -Path $tempCsv) -contains 'GPU_Temp')) { $Global:GpuTempCols += 'GPU_Temp' }
			}
		}
		$gpuTempCols = $Global:GpuTempCols
		if ($Global:GpuTempMulti) {
			$tempObj.PSObject.Properties.Remove('GPU_Temp')
			foreach ($gpuName in $Global:GpuColMap.Keys) {
				if ($gpuTemps.Contains($gpuName)) { $tempObj | Add-Member -NotePropertyName $Global:GpuColMap[$gpuName] -NotePropertyValue $gpuTemps[$gpuName] -Force }
			}
		}

		foreach ($diskName in $diskTemps.Keys) {
			$cleanName = $diskName -replace '\s','_' -replace '[^a-zA-Z0-9_]',''
			$tempObj | Add-Member -NotePropertyName "Disk_${cleanName}_Temp" -NotePropertyValue $diskTemps[$diskName]
		}

		# Disk Load
		$diskLoads = @{}
		# Земаме само внатрешни дискови (исклучуваме USB и надворешни)
		$disks = Get-CimInstance Win32_DiskDrive | Where-Object { $_.InterfaceType -ne "USB" -and $_.MediaType -match "Fixed" }
		Get-Counter -Counter "\PhysicalDisk(*)\% Disk Time" | Select-Object -ExpandProperty CounterSamples | ForEach-Object {
			$instance = $_.InstanceName
			if ($instance -ne "_Total") {
				$diskIndex = ($instance -split ' ')[0]
				$disk = $disks | Where-Object { $_.Index -eq [int]$diskIndex }
				if ($disk) {
					$diskName = $disk.Model -replace '\s','_' -replace '[^a-zA-Z0-9_]',''
					# 2+ диска со ист модел: секој добива посебна колона (_2, _3...) според Index на дискот
					$diskModelRank = @($disks | Where-Object { $_.Model -eq $disk.Model -and [int]$_.Index -lt [int]$disk.Index }).Count + 1
					if ($diskModelRank -gt 1) { $diskName = "${diskName}_${diskModelRank}" }

					# Безбедносна проверка на вредноста
					if ([double]::IsNaN($_.CookedValue) -or $_.CookedValue -lt 0) {
						$loadPercent = 0
					} else {
						$loadPercent = [math]::Min([math]::Max($_.CookedValue,0),100)
					}

					$diskLoads[$diskName] = [math]::Round($loadPercent,2)
				}
			}
		}

		# --- GPU Load Universal ---
		$gpuLoads = @{}
		# --- NVIDIA GPU ---
		try {
			$nvidiaOutput = & nvidia-smi --query-gpu=name,utilization.gpu --format=csv,noheader,nounits 2>$null
			if ($nvidiaOutput) {
				foreach ($line in $nvidiaOutput) {
					$parts = $line -split ','
					if ($parts.Count -ge 2) {
						$gpuName = "GPU_" + ($parts[0].Trim() -replace '\s','_' -replace '[^a-zA-Z0-9_]','')
						# 2+ GPU со исто име: секој добива посебна колона (_2, _3...)
						$gpuBaseName = $gpuName; $gpuLoadN = 2
						while ($gpuLoads.ContainsKey($gpuName)) { $gpuName = "${gpuBaseName}_${gpuLoadN}"; $gpuLoadN++ }
						$gpuLoad = [math]::Round([double]$parts[1],2)
						$gpuLoads[$gpuName] = $gpuLoad
					}
				}
			}
		} catch {
			Write-Verbose "NVIDIA GPU load failed."
		}
		# --- Унифициран повик за GPU counters (AMD + Intel) ---
		$gpuCounters = @()
		try {
			$gpuCounters = Get-Counter "\GPU Engine(*)\Utilization Percentage" -ErrorAction SilentlyContinue |
						   Select-Object -ExpandProperty CounterSamples
		} catch {
			Write-Verbose "GPU Engine sensors are unavailable."
		}
		
		if ($gpuCounters.Count -gt 0) {
			# --- AMD GPU (Radeon) ---
			try {
				foreach ($c in $gpuCounters) {
					if ($c.InstanceName -ne "_Total" -and $c.InstanceName -match "AMD|Radeon") {
						$gpuName = "GPU_" + ($c.InstanceName -replace '\s','_' -replace '[^a-zA-Z0-9_]','')
						$gpuLoad = [math]::Round([math]::Min([math]::Max($c.CookedValue,0),100),2)
						$gpuLoads[$gpuName] = $gpuLoad
					}
				}
			} catch {
				Write-Verbose "AMD GPU load failed."
			}

			# --- Интегрирани GPU (Intel или AMD iGPU) ---
			try {
				$gpuMaxLoad = @{}

				foreach ($c in $gpuCounters) {
					if ($c.InstanceName -ne "_Total" -and $c.CookedValue -ne $null) {
						if ($c.InstanceName -match "Intel") {
							$gpuName = "GPU_Intel"
						} elseif ($c.InstanceName -match "AMD") {
							$gpuName = "GPU_AMD_IGPU"
						} else {
							$gpuName = "GPU_Integrated"
						}

						# Се чува само највисока вредност по GPU
						$val = [math]::Min([math]::Max($c.CookedValue,0),100)
						if ($gpuMaxLoad.ContainsKey($gpuName)) {
							if ($val -gt $gpuMaxLoad[$gpuName]) { $gpuMaxLoad[$gpuName] = $val }
						} else {
							$gpuMaxLoad[$gpuName] = $val
						}
					}
				}

				foreach ($gpuName in $gpuMaxLoad.Keys) {
					$gpuLoads[$gpuName] = [math]::Round($gpuMaxLoad[$gpuName],2)
				}
			} catch {
				Write-Verbose "Integrated GPU load failed."
			}
		}

		# Ако нема пронајдени GPU load вредности
		if ($gpuLoads.Count -eq 0) {
			Write-Verbose "No GPU load data available from any source."
		}

		# --- Load CSV --- 
		$loadObj = [PSCustomObject]@{
			Timestamp = $timestamp
			CPU_Load = [math]::Round($cpuLoad,2)
			RAM_Usage_Percent = $ramUsagePercent
		}

		# Додавање на GPU load колони
		foreach ($gpu in $gpuLoads.Keys) {
			$loadObj | Add-Member -NotePropertyName $gpu -NotePropertyValue $gpuLoads[$gpu]
		}

		# --- Disk CSV ---
		$diskObj = [PSCustomObject]@{ Timestamp = $timestamp }
		foreach ($diskName in $diskLoads.Keys) {
			$diskObj | Add-Member -NotePropertyName "Disk_${diskName}_Load" -NotePropertyValue $diskLoads[$diskName]
		}

		# --- Запиши податоци ---
		# --- Нови уреди (GPU/диск): проверка САМО на старт на worker-от (прв циклус) ---
		if (-not $Global:DevicesChecked) {
			$Global:DevicesChecked = $true
			Sync-DeviceColumns -Csv $tempCsv -Obj $tempObj
			Sync-DeviceColumns -Csv $loadCsv -Obj $loadObj
			Sync-DeviceColumns -Csv $diskCsv -Obj $diskObj
		}
		$tempObj | Export-Csv -Path $tempCsv -NoTypeInformation -Append:$true -Force
		$loadObj | Export-Csv -Path $loadCsv -NoTypeInformation -Append:$true -Force
		$diskObj | Export-Csv -Path $diskCsv -NoTypeInformation -Append:$true -Force

		# --- Power (Watt) CPU/GPU: се мери 30 секунди по load/temp/disk, за мерењето на load/temp/disk да не влијае на Watt ---
		Start-Sleep -Seconds 30
		$powerData = Get-PowerWatts -DllPath $DllPath
		$powerTimestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
		$powerHasValue = $false
		if ($powerData -and $powerData.Count -gt 0) {
			foreach ($k in $powerData.Keys) { if ($null -ne $powerData[$k]) { $powerHasValue = $true } }
		}
		if ($powerHasValue) {
			$powerObj = [PSCustomObject]@{ Timestamp = $powerTimestamp }
			foreach ($key in $powerData.Keys) {
				$powerVal = $powerData[$key]
				if ($null -eq $powerVal) { $powerVal = "" }   # сензор без вредност: колоната останува (празна)
				$powerObj | Add-Member -NotePropertyName $key -NotePropertyValue $powerVal
			}
			# --- Нови уреди (CPU/GPU): проверка САМО на старт (првото успешно мерење по старт) ---
			if (-not $Global:PowerDevicesChecked) {
				$Global:PowerDevicesChecked = $true
				Sync-DeviceColumns -Csv $powerCsv -Obj $powerObj
			}
			$powerObj | Export-Csv -Path $powerCsv -NoTypeInformation -Append:$true -Force
			$Global:PowerNoSensorLogged = $false   # сензорите се достапни: следното исчезнување повторно се логира
		} elseif (-not $Global:PowerNoSensorLogged) {
			# предупредувањето се запишува само еднаш (не на секој циклус)
			Add-Content -Path $Global:LogFile -Value "[$powerTimestamp] Warning: CPU/GPU power sensors not available. Power not recorded."
			$Global:PowerNoSensorLogged = $true
		}

		# --- Дневни просеци ---
		if ($today -gt $Global:LastDailyAverageDate.Date) {
			$prevDay = $Global:LastDailyAverageDate.Date
			$tempColumns = @("CPU_Temp") + $gpuTempCols + @("MB_Temp") + @($diskTemps.Keys | ForEach-Object { "Disk_$($_ -replace '\s','_' -replace '[^a-zA-Z0-9_]','')_Temp" })
			$loadColumns = @("CPU_Load","RAM_Usage_Percent")
	    
		# --- Додај ги сите GPU колони динамички ---
		if ($gpuLoads.Count -gt 0) {
			$gpuColumns = $gpuLoads.Keys
			$loadColumns += $gpuColumns
		}
			$diskColumns = $diskLoads.Keys | ForEach-Object { "Disk_${_}_Load" }

			$avgResults = @()
			$avgResults += Write-DailyAverage $tempCsv $tempAllCsv $tempColumns $prevDay
			$avgResults += Write-DailyAverage $loadCsv $loadAllCsv $loadColumns $prevDay
			$avgResults += Write-DailyAverage $diskCsv $diskAllCsv $diskColumns $prevDay
			$avgResults += Write-PowerDailyAverage $powerCsv $powerAllCsv $prevDay

			if ($avgResults -contains $true) {
				Add-Content -Path $Global:LogFile -Value "[$timestamp] Daily average recorded for $($prevDay.ToString('yyyy-MM-dd'))"
			} else {
				Add-Content -Path $Global:LogFile -Value "[$timestamp] Daily average for $($prevDay.ToString('yyyy-MM-dd')) was not written (already recorded or no data)."
			}
			$Global:LastDailyAverageDate = $today
		}

		# --- Чистење на стари податоци секои 35 дена ---
		if ((Get-Date) -gt $Global:LastCleanupDate.AddDays(35)) {
			foreach ($csvFile in @($tempCsv,$loadCsv,$diskCsv,$powerCsv)) {
				if (Test-Path $csvFile) {
					$data = Import-Csv $csvFile | Where-Object { $_.Timestamp -and $_.Timestamp.Trim() -ne "" }
					$dates = $data | ForEach-Object { try { ([datetime]$_.Timestamp).Date } catch { $null } } | Sort-Object -Unique
					if ($dates.Count -gt 32) {
						$keepDates = $dates | Select-Object -Last 32
						$newData = $data | Where-Object { try { $d = ([datetime]$_.Timestamp).Date; $keepDates -contains $d } catch { $false } }
						$newData | Export-Csv -Path $csvFile -NoTypeInformation -Force
						$deleted = $data.Count - $newData.Count
						Add-Content -Path $Global:LogFile -Value "[$timestamp] Deleting ${csvFile}: Deleted $deleted records retained to keep the last 31 unique calendar days."
					}
				}
			}
		$Global:LastCleanupDate = Get-Date
	}
	# --- Сними state ---
	$state = @{
		LastDailyAverageDate  = $Global:LastDailyAverageDate.ToString("yyyy-MM-dd")
		LastCleanupDate       = $Global:LastCleanupDate.ToString("yyyy-MM-dd")
	}
	$state | ConvertTo-Json | Set-Content $stateFile -Encoding UTF8
	Add-Content -Path $Global:LogFile -Value "[$timestamp] Monitoring is Running - Data saved in $(Get-Date -Format 'HH:mm:ss')"
	############################ END CODE MONITORING ############################

    # Циклусот трае точно $SampleIntervalSeconds: времето за мерење (вклучувајќи ги 30 сек до Watt) се одзема од паузата
    $remaining = $SampleIntervalSeconds - $cycleWatch.Elapsed.TotalSeconds
    if ($remaining -gt 0) { Start-Sleep -Milliseconds ([int]($remaining * 1000)) }
}

$timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
Add-Content -Path $Global:LogFile -Value "[$timestamp] Monitoring Stopped at $timestamp"

################################################################################ System Monitor Worker Script End.