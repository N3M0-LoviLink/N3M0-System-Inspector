#requires -Version 5.1
<#
N3M0 System Inspector
Version: 1.0b
Platform: Windows 10 / Windows PowerShell 5.1
UI: Hybrid (dashboard + event console)
Cleanup policy: Manual confirmation only
Registry monitoring and baseline restoration are available only after explicit user confirmation.
#>

[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

# Relaunch elevated when needed. The application is read-only in v1.0,
# but elevation improves visibility into machine-wide settings.
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
$isAdmin = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

if (-not $isAdmin) {
    $answer = [System.Windows.Forms.MessageBox]::Show(
        'Для полной диагностики рекомендуется запуск от имени администратора.' +
        "`r`n`r`nПерезапустить программу с повышенными правами?",
        'N3M0 System Inspector',
        [System.Windows.Forms.MessageBoxButtons]::YesNo,
        [System.Windows.Forms.MessageBoxIcon]::Question
    )
    if ($answer -eq [System.Windows.Forms.DialogResult]::Yes) {
        Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`""
        )
        exit
    }
}

$script:AppRoot = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'N3M0\SystemInspector'
$script:ReportRoot = Join-Path $script:AppRoot 'Reports'
$script:LogRoot = Join-Path $script:AppRoot 'Logs'
$script:RegistryRoot = Join-Path $script:AppRoot 'RegistrySnapshots'
$script:RegistryBackupRoot = Join-Path $script:RegistryRoot 'Backups'
New-Item -ItemType Directory -Path $script:ReportRoot, $script:LogRoot, $script:RegistryRoot, $script:RegistryBackupRoot -Force | Out-Null
$script:RegistryBaselinePath = Join-Path $script:RegistryRoot 'baseline.json'
$script:RegistryChanges = @()
$script:RegistryLastReported = @{}

$script:CurrentJob = $null
$script:CurrentScanName = ''
$script:CurrentOutput = New-Object System.Collections.Generic.List[string]
$script:FindingCount = 0
$script:LastReport = ''
$script:SelectedFinding = $null

# Palette
$C = @{
    Background = [Drawing.Color]::FromArgb(17, 24, 32)
    Panel      = [Drawing.Color]::FromArgb(26, 37, 49)
    Panel2     = [Drawing.Color]::FromArgb(33, 47, 61)
    Border     = [Drawing.Color]::FromArgb(54, 72, 88)
    Text       = [Drawing.Color]::FromArgb(229, 236, 242)
    Muted      = [Drawing.Color]::FromArgb(155, 172, 187)
    Accent     = [Drawing.Color]::FromArgb(73, 214, 160)
    Warning    = [Drawing.Color]::FromArgb(230, 184, 92)
    Danger     = [Drawing.Color]::FromArgb(230, 105, 105)
    Blue       = [Drawing.Color]::FromArgb(91, 166, 230)
}

function Write-AppLog {
    param([string]$Message, [string]$Level = 'INFO')
    $line = '[{0}] [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    Add-Content -LiteralPath (Join-Path $script:LogRoot 'application.log') -Value $line -Encoding UTF8
    if ($script:LogBox -and -not $script:LogBox.IsDisposed) {
        $script:LogBox.AppendText($line + [Environment]::NewLine)
        $script:LogBox.SelectionStart = $script:LogBox.TextLength
        $script:LogBox.ScrollToCaret()
    }
}

function New-Label {
    param([string]$Text, [int]$X, [int]$Y, [int]$W = 200, [int]$H = 25,
          [int]$Size = 10, [Drawing.Color]$Color = $C.Text, [bool]$Bold = $false)
    $l = New-Object Windows.Forms.Label
    $l.Text = $Text
    $l.Location = [Drawing.Point]::new($X, $Y)
    $l.Size = [Drawing.Size]::new($W, $H)
    $l.ForeColor = $Color
    $l.BackColor = [Drawing.Color]::Transparent
    $style = if ($Bold) { [Drawing.FontStyle]::Bold } else { [Drawing.FontStyle]::Regular }
    $l.Font = [Drawing.Font]::new('Segoe UI', $Size, $style)
    return $l
}

function New-Button {
    param([string]$Text, [int]$X, [int]$Y, [int]$W = 150, [int]$H = 34)
    $b = New-Object Windows.Forms.Button
    $b.Text = $Text
    $b.Location = [Drawing.Point]::new($X, $Y)
    $b.Size = [Drawing.Size]::new($W, $H)
    $b.FlatStyle = [Windows.Forms.FlatStyle]::Flat
    $b.FlatAppearance.BorderColor = $C.Border
    $b.BackColor = $C.Panel2
    $b.ForeColor = $C.Text
    $b.Font = [Drawing.Font]::new('Segoe UI', 9)
    $b.Cursor = [Windows.Forms.Cursors]::Hand
    return $b
}

function New-Panel {
    param([int]$X, [int]$Y, [int]$W, [int]$H)
    $p = New-Object Windows.Forms.Panel
    $p.Location = [Drawing.Point]::new($X, $Y)
    $p.Size = [Drawing.Size]::new($W, $H)
    $p.BackColor = $C.Panel
    return $p
}

function Start-InspectorScan {
    param([string]$Name, [scriptblock]$Work)

    if ($script:CurrentJob -and $script:CurrentJob.State -eq 'Running') {
        [Windows.Forms.MessageBox]::Show(
            'Дождитесь завершения текущей проверки.',
            'Проверка уже выполняется',
            [Windows.Forms.MessageBoxButtons]::OK,
            [Windows.Forms.MessageBoxIcon]::Information
        ) | Out-Null
        return
    }

    $script:CurrentScanName = $Name
    $script:CurrentOutput.Clear()
    $script:FindingCount = 0
    $script:Progress.Value = 5
    $script:StatusLabel.Text = "Выполняется: $Name"
    $script:StatusLabel.ForeColor = $C.Warning
    $script:StartAllButton.Enabled = $false
    $script:CancelButton.Enabled = $true
    Write-AppLog "Начата проверка: $Name"

    $script:CurrentJob = Start-Job -ScriptBlock $Work
    $script:PollTimer.Start()
}

function Complete-InspectorScan {
    $job = $script:CurrentJob
    if (-not $job) { return }

    try {
        $results = Receive-Job -Job $job -ErrorAction SilentlyContinue
        foreach ($item in $results) {
            $line = [string]$item
            $script:CurrentOutput.Add($line)
            if ($line -match '^\[(FINDING|ATTENTION|SUSPICIOUS)\]') { $script:FindingCount++ }
        }

        $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
        $safeName = ($script:CurrentScanName -replace '[^a-zA-Z0-9А-Яа-я_-]', '_')
        $path = Join-Path $script:ReportRoot ("{0}_{1}.txt" -f $safeName, $stamp)
        @(
            'N3M0 SYSTEM INSPECTOR'
            'Version: 1.0b'
            "Проверка: $($script:CurrentScanName)"
            "Дата: $(Get-Date)"
            "Компьютер: $env:COMPUTERNAME"
            "Пользователь: $env:USERNAME"
            'Режим: диагностика и контроль; изменения только по ручному подтверждению'
            ''
            $script:CurrentOutput
        ) | Out-File -LiteralPath $path -Encoding UTF8

        $script:LastReport = $path
        $script:ReportPathLabel.Text = "Последний отчёт: $path"
        $script:StatusLabel.Text = "Завершено: $($script:CurrentScanName)"
        $script:StatusLabel.ForeColor = $C.Accent
        $script:Progress.Value = 100
        & $script:writeAppLogFn "Проверка завершена. Найдено маркеров внимания: $($script:FindingCount). Отчёт: $path"
        $script:ResultBox.Lines = @($script:CurrentOutput)
        $script:ResultCountLabel.Text = "Строк отчёта: $($script:CurrentOutput.Count)    Маркеров внимания: $($script:FindingCount)"
        & $script:refreshReportsFn
    }
    catch {
        & $script:writeAppLogFn "Ошибка обработки результата: $($_.Exception.Message)" 'ERROR'
        $script:StatusLabel.Text = 'Ошибка обработки результата'
        $script:StatusLabel.ForeColor = $C.Danger
    }
    finally {
        Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
        $script:CurrentJob = $null
        $script:PollTimer.Stop()
        $script:StartAllButton.Enabled = $true
        $script:CancelButton.Enabled = $false
    }
}

function Refresh-Reports {
    if (-not $script:ReportsList) { return }
    $script:ReportsList.Items.Clear()
    Get-ChildItem -LiteralPath $script:ReportRoot -Filter '*.txt' -File |
        Sort-Object LastWriteTime -Descending |
        ForEach-Object {
            $item = New-Object Windows.Forms.ListViewItem($_.Name)
            [void]$item.SubItems.Add($_.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss'))
            [void]$item.SubItems.Add(('{0:N0} KB' -f ($_.Length / 1KB)))
            $item.Tag = $_.FullName
            [void]$script:ReportsList.Items.Add($item)
        }
}

# --- Scan workers: all return plain text records to the GUI ---

$ScanStartup = {
    $ErrorActionPreference = 'SilentlyContinue'
    $keys = @(
        'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run',
        'HKCU:\Software\Microsoft\Windows\CurrentVersion\RunOnce',
        'HKLM:\Software\Microsoft\Windows\CurrentVersion\Run',
        'HKLM:\Software\Microsoft\Windows\CurrentVersion\RunOnce',
        'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Run',
        'HKLM:\Software\Microsoft\Windows\CurrentVersion\Policies\Explorer\Run',
        'HKCU:\Software\Microsoft\Windows\CurrentVersion\Policies\Explorer\Run'
    )
    '[INFO] Проверка записей автозагрузки реестра'
    foreach ($key in $keys) {
        if (Test-Path $key) {
            $props = Get-ItemProperty -LiteralPath $key
            foreach ($p in $props.PSObject.Properties) {
                if ($p.Name -notmatch '^PS') {
                    "[ITEM] $key | $($p.Name) | $($p.Value)"
                    $cmd = [Environment]::ExpandEnvironmentVariables([string]$p.Value)
                    if ($cmd -match '(?i)(cmd\.exe|powershell|pwsh|wscript|cscript|mshta|\.bat|\.vbs|\.ps1)') {
                        "[FINDING] Запись автозагрузки запускает интерпретатор или сценарий: $($p.Name) => $cmd"
                    }
                    if ($cmd -match '^\s*"([^"]+\.exe)"') {
                        $target = $Matches[1]
                        if (-not (Test-Path -LiteralPath $target)) {
                            "[FINDING] Возможна устаревшая ссылка на файл: $target"
                        }
                    }
                }
            }
        }
    }

    '[INFO] Проверка папок автозагрузки'
    $folders = @(
        [Environment]::GetFolderPath('Startup'),
        [Environment]::GetFolderPath('CommonStartup')
    )
    foreach ($folder in $folders) {
        "[INFO] Папка: $folder"
        if (Test-Path -LiteralPath $folder) {
            Get-ChildItem -LiteralPath $folder -Force | ForEach-Object {
                "[ITEM] $($_.FullName)"
                if ($_.Extension -match '(?i)^\.(bat|cmd|vbs|ps1|js|wsf)$') {
                    "[FINDING] Сценарий в папке автозагрузки: $($_.FullName)"
                }
            }
        }
    }

    '[INFO] Сводка Win32_StartupCommand'
    try {
        Get-CimInstance Win32_StartupCommand -OperationTimeoutSec 15 |
            ForEach-Object { "[ITEM] $($_.Name) | $($_.Location) | $($_.User) | $($_.Command)" }
    } catch { "[WARN] Не удалось получить Win32_StartupCommand: $($_.Exception.Message)" }
}

$ScanRegistry = {
    $ErrorActionPreference = 'Continue'
    '[INFO] Реестр 2.0: классификация записей без изменения системы'
    '[INFO] Уровни: ИНФОРМАЦИОННЫЙ / ТРЕБУЕТ ВНИМАНИЯ / ПОДОЗРИТЕЛЬНЫЙ ПРИЗНАК'

    # Known autorun locations are assessed separately from the broad key inventory.
    $autorunKeys = @(
        'Registry::HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Run',
        'Registry::HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\RunOnce',
        'Registry::HKEY_LOCAL_MACHINE\Software\Microsoft\Windows\CurrentVersion\Run',
        'Registry::HKEY_LOCAL_MACHINE\Software\Microsoft\Windows\CurrentVersion\RunOnce',
        'Registry::HKEY_LOCAL_MACHINE\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Run',
        'Registry::HKEY_LOCAL_MACHINE\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\RunOnce',
        'Registry::HKEY_LOCAL_MACHINE\Software\Microsoft\Windows\CurrentVersion\Policies\Explorer\Run',
        'Registry::HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Policies\Explorer\Run'
    )
    $suspiciousCount = 0
    $attentionCount = 0
    $infoCount = 0

    foreach ($path in $autorunKeys) {
        if (-not (Test-Path -LiteralPath $path)) { continue }
        try {
            $item = Get-Item -LiteralPath $path -ErrorAction Stop
            foreach ($name in $item.GetValueNames()) {
                if ([string]::IsNullOrWhiteSpace($name)) { continue }
                $raw = [string]$item.GetValue($name)
                $expanded = [Environment]::ExpandEnvironmentVariables($raw)
                $riskReason = $null
                $candidate = $null
                if ($expanded -match '^\s*"([^"]+\.exe)"') { $candidate = $Matches[1] }
                elseif ($expanded -match '^\s*([^\s]+\.exe)(?:\s|$)') { $candidate = $Matches[1] }

                # Heuristics flag combinations commonly worth review, not proof of malware.
                if ($expanded -match '(?i)(-enc(odedcommand)?\s+[A-Za-z0-9+/=]{20,}|-windowstyle\s+hidden|\bhidden\s+-command\b)') {
                    $riskReason = 'команда содержит скрытый или закодированный запуск PowerShell'
                } elseif ($expanded -match '(?i)\bmshta(?:\.exe)?\s+https?://') {
                    $riskReason = 'запуск MSHTA с удалённым интернет-адресом'
                } elseif ($expanded -match '(?i)\bregsvr32(?:\.exe)?\s+.*https?://') {
                    $riskReason = 'запуск Regsvr32 с удалённым интернет-адресом'
                } elseif ($expanded -match '(?i)\brundll32(?:\.exe)?\s+javascript:') {
                    $riskReason = 'использование Rundll32 для выполнения JavaScript'
                } elseif ($candidate -and $candidate -match '(?i)\\(AppData\\Local\\Temp|Windows\\Temp|Users\\Public)\\') {
                    $riskReason = 'исполняемый файл автозапуска расположен во временном или общем пользовательском каталоге'
                }

                if ($riskReason) {
                    $suspiciousCount++
                    "[SUSPICIOUS] Подозрительный признак | $path | $name | $raw | Причина: $riskReason. Это индикатор для ручной проверки, не доказательство заражения."
                    continue
                }

                # Missing executable references are attention items, not malicious findings.
                if ($candidate -and -not (Test-Path -LiteralPath $candidate)) {
                    $attentionCount++
                    "[ATTENTION] Возможна устаревшая ссылка автозагрузки | $path | $name | Файл не найден: $candidate"
                } else {
                    "[ITEM] Автозагрузка реестра | $path | $name | $raw"
                }
            }
        } catch {
            "[WARN] Не удалось проверить точку автозагрузки $path : $($_.Exception.Message)"
        }
    }

    # Uninstall entries can remain after an application has been removed.
    $uninstallRoots = @(
        'Registry::HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Uninstall',
        'Registry::HKEY_LOCAL_MACHINE\Software\Microsoft\Windows\CurrentVersion\Uninstall',
        'Registry::HKEY_LOCAL_MACHINE\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
    )
    foreach ($root in $uninstallRoots) {
        if (-not (Test-Path -LiteralPath $root)) { continue }
        try {
            Get-ChildItem -LiteralPath $root -ErrorAction Stop | ForEach-Object {
                $app = Get-ItemProperty -LiteralPath $_.PSPath -ErrorAction Stop
                $displayName = [string]$app.DisplayName
                if ([string]::IsNullOrWhiteSpace($displayName)) { return }
                $pathCandidates = @()
                if ($app.InstallLocation) { $pathCandidates += [string]$app.InstallLocation }
                if ($app.DisplayIcon) {
                    $icon = [string]$app.DisplayIcon -replace ',\s*-?\d+\s*$', ''
                    $pathCandidates += $icon.Trim('"')
                }
                $missing = @($pathCandidates | Where-Object { $_ -and -not (Test-Path -LiteralPath $_) })
                if ($missing.Count -gt 0 -and $pathCandidates.Count -gt 0) {
                    $attentionCount++
                    "[ATTENTION] Возможный остаток записи удалённой программы | $displayName | $($_.PSPath) | Не найден путь: $($missing -join '; ')"
                }
            }
        } catch {
            "[WARN] Не удалось проверить раздел удаления программ $root : $($_.Exception.Message)"
        }
    }

    # Broad inventory: empty leaf keys are informational only.
    $roots = @(
        'HKCU:\Software',
        'HKLM:\Software\Microsoft',
        'HKLM:\Software\WOW6432Node'
    )
    foreach ($root in $roots) {
        "[INFO] Обход разделов: $root"
        if (-not (Test-Path -LiteralPath $root)) { continue }
        $stack = New-Object System.Collections.Stack
        $stack.Push((Get-Item -LiteralPath $root))
        $checked = 0
        while ($stack.Count -gt 0) {
            $key = $stack.Pop()
            $checked++
            try {
                $children = @(Get-ChildItem -LiteralPath $key.PSPath -ErrorAction Stop)
                $values = @($key.GetValueNames())
                if ($children.Count -eq 0 -and $values.Count -eq 0) {
                    $infoCount++
                    "[INFO-REGISTRY] Информационный уровень: пустой конечный раздел, сам по себе не является проблемой | $($key.Name)"
                }
                foreach ($child in $children) { $stack.Push($child) }
            } catch {
                if ($checked -le 10) { "[WARN] Нет доступа к разделу: $($key.Name)" }
            }
            if (($checked % 250) -eq 0) { "[INFO] $root — проверено разделов: $checked" }
            if ($checked -ge 12000) {
                "[WARN] Достигнут лимит 12000 разделов для $root; обход остановлен для защиты от долгой проверки."
                break
            }
        }
        "[INFO] Завершён обход $root. Проверено разделов: $checked"
    }

    "[INFO] Итог Реестр 2.0: подозрительных признаков — $suspiciousCount; записей, требующих внимания — $attentionCount; информационных пустых разделов — $infoCount."
    '[INFO] Ни одна запись не изменена и не удалена.'
}

$ScanTasks = {
    $ErrorActionPreference = 'SilentlyContinue'
    '[INFO] Проверка заданий планировщика'
    try {
        $tasks = Get-ScheduledTask
        "[INFO] Всего получено заданий: $($tasks.Count)"
        foreach ($task in $tasks) {
            foreach ($action in $task.Actions) {
                $exe = [string]$action.Execute
                $args = [string]$action.Arguments
                "[ITEM] $($task.TaskPath)$($task.TaskName) | $($task.State) | $exe $args"
                if (($exe + ' ' + $args) -match '(?i)(cmd\.exe|powershell|pwsh|wscript|cscript|mshta|\.bat|\.vbs|\.ps1)') {
                    "[FINDING] Задание использует командный интерпретатор или сценарий: $($task.TaskPath)$($task.TaskName) => $exe $args"
                }
            }
        }
    } catch { "[WARN] Ошибка чтения планировщика: $($_.Exception.Message)" }
}

$ScanServices = {
    $ErrorActionPreference = 'SilentlyContinue'
    '[INFO] Проверка служб'
    try {
        Get-CimInstance Win32_Service -OperationTimeoutSec 20 | ForEach-Object {
            if ($_.PathName -match '(?i)(cmd\.exe|powershell|pwsh|wscript|cscript|mshta)') {
                "[FINDING] Служба запускает интерпретатор: $($_.Name) | $($_.State) | $($_.PathName)"
            }
        }
        '[INFO] Проверка служб завершена'
    } catch { "[WARN] Не удалось получить список служб: $($_.Exception.Message)" }
}

$ScanLogs = {
    $ErrorActionPreference = 'SilentlyContinue'
    $since = (Get-Date).AddDays(-7)
    '[INFO] События планировщика за последние 7 дней'
    try {
        Get-WinEvent -FilterHashtable @{
            LogName = 'Microsoft-Windows-TaskScheduler/Operational'
            StartTime = $since
        } -MaxEvents 250 | ForEach-Object {
            "[EVENT] $($_.TimeCreated) | ID $($_.Id) | $($_.Message -replace '\s+', ' ')"
        }
    } catch { "[WARN] Журнал планировщика недоступен или пуст" }

    '[INFO] Ошибки системного журнала за последние 7 дней'
    try {
        Get-WinEvent -FilterHashtable @{
            LogName = 'System'
            Level = 2
            StartTime = $since
        } -MaxEvents 60 | ForEach-Object {
            "[EVENT] $($_.TimeCreated) | $($_.ProviderName) | ID $($_.Id) | $($_.Message -replace '\s+', ' ')"
        }
    } catch { "[WARN] Не удалось прочитать системный журнал" }
}

$ScanWinlogon = {
    $ErrorActionPreference = 'SilentlyContinue'
    '[INFO] Параметры Winlogon'
    $path = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
    try {
        $v = Get-ItemProperty -LiteralPath $path
        "[ITEM] Shell = $($v.Shell)"
        "[ITEM] Userinit = $($v.Userinit)"
        if ($v.Shell -ne 'explorer.exe') {
            "[FINDING] Необычное значение Shell Winlogon: $($v.Shell)"
        }
        if ($v.Userinit -notmatch 'userinit\.exe') {
            "[FINDING] Проверьте значение Userinit Winlogon: $($v.Userinit)"
        }
    } catch { "[WARN] Не удалось прочитать Winlogon" }

    '[INFO] Параметры IFEO Debugger для распространённых оболочек'
    $ifeo = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options'
    foreach ($name in @('cmd.exe','powershell.exe','pwsh.exe','wscript.exe','cscript.exe')) {
        $p = Join-Path $ifeo $name
        if (Test-Path $p) {
            $debugger = (Get-ItemProperty -LiteralPath $p).Debugger
            if ($debugger) { "[FINDING] IFEO Debugger: $name => $debugger" }
        }
    }
}

# --- Registry monitor: snapshots, comparison, and reversible manual restoration ---
$script:RegistryMonitorRoots = @(
    'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run',
    'HKCU:\Software\Microsoft\Windows\CurrentVersion\RunOnce',
    'HKLM:\Software\Microsoft\Windows\CurrentVersion\Run',
    'HKLM:\Software\Microsoft\Windows\CurrentVersion\RunOnce',
    'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Run',
    'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\RunOnce',
    'HKLM:\Software\Microsoft\Windows NT\CurrentVersion\Winlogon',
    'HKLM:\Software\Microsoft\Windows NT\CurrentVersion\Image File Execution Options',
    'HKLM:\SYSTEM\CurrentControlSet\Services'
)

function ConvertTo-StoredRegistryValue {
    param($Value, [Microsoft.Win32.RegistryValueKind]$Kind)
    if ($Kind -eq [Microsoft.Win32.RegistryValueKind]::Binary -or $Kind -eq [Microsoft.Win32.RegistryValueKind]::None) {
        return [Convert]::ToBase64String([byte[]]$Value)
    }
    if ($Kind -eq [Microsoft.Win32.RegistryValueKind]::MultiString) { return ,@([string[]]$Value) }
    return $Value
}

function ConvertFrom-StoredRegistryValue {
    param($Value, [Microsoft.Win32.RegistryValueKind]$Kind)
    if ($Kind -eq [Microsoft.Win32.RegistryValueKind]::Binary -or $Kind -eq [Microsoft.Win32.RegistryValueKind]::None) {
        return ,([Convert]::FromBase64String([string]$Value))
    }
    if ($Kind -eq [Microsoft.Win32.RegistryValueKind]::MultiString) { return ,([string[]]@($Value)) }
    if ($Kind -eq [Microsoft.Win32.RegistryValueKind]::DWord) { return [int]$Value }
    if ($Kind -eq [Microsoft.Win32.RegistryValueKind]::QWord) { return [long]$Value }
    return [string]$Value
}

function Get-RegistryMonitorPaths {
    $paths = New-Object System.Collections.Generic.List[string]
    foreach ($root in $script:RegistryMonitorRoots) {
        if (-not (Test-Path -LiteralPath $root)) { continue }
        $paths.Add($root)
        if ($root -like '*Image File Execution Options' -or $root -like '*\Services') {
            try {
                Get-ChildItem -LiteralPath $root -ErrorAction Stop | ForEach-Object { $paths.Add((Join-Path $root $_.PSChildName)) }
            } catch { $script:RegistrySnapshotWarningCount++; & $script:writeAppLogFn "Не удалось перечислить подразделы $root : $($_.Exception.Message)" 'WARN' }
        }
    }
    return @($paths | Select-Object -Unique)
}

function Get-RegistrySnapshotData {
    $script:RegistrySnapshotWarningCount = 0
    $records = New-Object System.Collections.Generic.List[object]
    foreach ($path in (& $script:getRegistryMonitorPathsFn)) {
        try {
            $key = Get-Item -LiteralPath $path -ErrorAction Stop
            foreach ($valueName in $key.GetValueNames()) {
                $kind = $key.GetValueKind($valueName)
                $value = $key.GetValue($valueName, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
                $records.Add([pscustomobject]@{
                    KeyPath = [string]$path
                    ValueName = [string]$valueName
                    ValueKind = [string]$kind
                    Value = (& $script:convertToStoredRegistryValueFn -Value $value -Kind $kind)
                })
            }
        } catch { $script:RegistrySnapshotWarningCount++; & $script:writeAppLogFn "Ошибка чтения ключа $path : $($_.Exception.Message)" 'WARN' }
    }
    return [pscustomobject]@{
        Product = 'N3M0 System Inspector'
        Version = '1.0b'
        Computer = $env:COMPUTERNAME
        CapturedAt = (Get-Date).ToString('o')
        WarningCount = $script:RegistrySnapshotWarningCount
        Records = @($records.ToArray())
    }
}

function Save-RegistryBaseline {
    if (Test-Path -LiteralPath $script:RegistryBaselinePath) {
        $answer = [Windows.Forms.MessageBox]::Show(
            'Контрольный снимок уже существует. Создать новый снимок и заменить текущую точку сравнения? Предыдущий снимок будет сохранён отдельно.',
            'Обновление контрольного снимка', [Windows.Forms.MessageBoxButtons]::YesNo,
            [Windows.Forms.MessageBoxIcon]::Warning
        )
        if ($answer -ne [Windows.Forms.DialogResult]::Yes) { return }
        $archive = Join-Path $script:RegistryRoot ('baseline_' + (Get-Date -Format 'yyyyMMdd_HHmmss') + '.json')
        Copy-Item -LiteralPath $script:RegistryBaselinePath -Destination $archive -Force
    }
    $snapshot = & $script:getRegistrySnapshotDataFn
    if ($snapshot.WarningCount -gt 0) {
        [Windows.Forms.MessageBox]::Show("Снимок не сохранён: при чтении обнаружено ошибок: $($snapshot.WarningCount). Запустите программу от имени администратора или проверьте доступ к реестру.", 'Неполный снимок', [Windows.Forms.MessageBoxButtons]::OK, [Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
        return
    }
    $json = $snapshot | ConvertTo-Json -Depth 12
    Set-Content -LiteralPath $script:RegistryBaselinePath -Value $json -Encoding UTF8
    $script:RegistryChanges = @()
$script:RegistryLastReported = @{}
    if ($script:RegistryChangesList) { $script:RegistryChangesList.Items.Clear() }
    $script:RegistryBaselineStatus.Text = "Снимок сохранён: $($snapshot.CapturedAt) | записей: $(@($snapshot.Records).Count)"
    & $script:writeAppLogFn "Создан контрольный снимок реестра. Записей: $(@($snapshot.Records).Count)"
    [Windows.Forms.MessageBox]::Show('Контрольный снимок создан. Он будет использоваться как исходное состояние для сравнения.', 'N3M0 System Inspector', 'OK', 'Information') | Out-Null
}

function Compare-RegistryWithBaseline {
    if (-not (Test-Path -LiteralPath $script:RegistryBaselinePath)) {
        [Windows.Forms.MessageBox]::Show('Сначала создайте контрольный снимок реестра.', 'Нет контрольного снимка', 'OK', 'Information') | Out-Null
        return
    }
    try {
        $baseline = Get-Content -LiteralPath $script:RegistryBaselinePath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ([string]$baseline.Computer -ne [string]$env:COMPUTERNAME) { throw 'Контрольный снимок создан на другом компьютере. Создайте новый снимок на этом устройстве.' }
        $current = & $script:getRegistrySnapshotDataFn
        if ($current.WarningCount -gt 0) { throw "Текущее состояние прочитано не полностью: ошибок чтения $($current.WarningCount). Сравнение остановлено, чтобы не показать ложные удаления." }
        $oldMap = @{}
        $newMap = @{}
        foreach ($r in @($baseline.Records)) { $oldMap[(([string]$r.KeyPath) + '|' + ([string]$r.ValueName)).ToLowerInvariant()] = $r }
        foreach ($r in @($current.Records)) { $newMap[(([string]$r.KeyPath) + '|' + ([string]$r.ValueName)).ToLowerInvariant()] = $r }
        $allKeys = @($oldMap.Keys + $newMap.Keys | Select-Object -Unique)
        $changes = New-Object System.Collections.Generic.List[object]
        foreach ($k in $allKeys) {
            $old = $oldMap[$k]; $new = $newMap[$k]
            if (-not $old) { $kind = 'Добавлено'; $sample = $new; $detail = 'Значение появилось после создания снимка.' }
            elseif (-not $new) { $kind = 'Удалено'; $sample = $old; $detail = 'Значение присутствовало в снимке, но сейчас отсутствует.' }
            elseif (([string]$old.ValueKind -ne [string]$new.ValueKind) -or ((ConvertTo-Json -InputObject $old.Value -Compress -Depth 8) -ne (ConvertTo-Json -InputObject $new.Value -Compress -Depth 8))) {
                $kind = 'Изменено'; $sample = $new; $detail = 'Тип или данные значения отличаются от контрольного снимка.'
            } else { continue }
            $changes.Add([pscustomobject]@{
                ChangeType = $kind
                KeyPath = [string]$sample.KeyPath
                ValueName = [string]$sample.ValueName
                Detail = $detail
                Baseline = $old
                Current = $new
            })
        }
        $script:RegistryChanges = @($changes.ToArray())
        $script:RegistryChangesList.Items.Clear()
        foreach ($change in $script:RegistryChanges) {
            $item = New-Object Windows.Forms.ListViewItem($change.ChangeType)
            [void]$item.SubItems.Add($change.KeyPath)
            [void]$item.SubItems.Add($(if ([string]::IsNullOrEmpty($change.ValueName)) {'(По умолчанию)'} else {$change.ValueName}))
            [void]$item.SubItems.Add($change.Detail)
            $item.Tag = $change
            [void]$script:RegistryChangesList.Items.Add($item)
        }
        if ($script:RegistryWatchTimer -and $script:RegistryWatchTimer.Enabled) {
            $seenNow = @{}
            foreach ($change in $script:RegistryChanges) {
                $currentJson = if ($null -ne $change.Current) { ConvertTo-Json -InputObject $change.Current -Compress -Depth 8 } else { 'null' }
                $fingerprint = (($change.KeyPath + '|' + $change.ValueName + '|' + $change.ChangeType + '|' + $currentJson).ToLowerInvariant())
                $seenNow[$fingerprint] = $true
                if (-not $script:RegistryLastReported.ContainsKey($fingerprint)) {
                    & $script:writeAppLogFn "НАБЛЮДЕНИЕ: $($change.ChangeType) | $($change.KeyPath) | $($change.ValueName)" 'WARN'
                }
            }
            $script:RegistryLastReported = $seenNow
        }
        $script:RegistryBaselineStatus.Text = "Сравнение: $($current.CapturedAt) | изменений: $($script:RegistryChanges.Count)"
        & $script:writeAppLogFn "Сравнение реестра завершено. Обнаружено изменений: $($script:RegistryChanges.Count)"
        if ($script:RegistryChanges.Count -eq 0) {
            [Windows.Forms.MessageBox]::Show('Изменений в отслеживаемых параметрах не обнаружено.', 'Сравнение завершено', 'OK', 'Information') | Out-Null
        }
    } catch {
        & $script:writeAppLogFn "Ошибка сравнения реестра: $($_.Exception.Message)" 'ERROR'
        [Windows.Forms.MessageBox]::Show("Не удалось сравнить снимки: $($_.Exception.Message)", 'Ошибка', 'OK', 'Error') | Out-Null
    }
}


function Open-RegistryKeyForWrite {
    param([Parameter(Mandatory=$true)][string]$ProviderPath)
    $normalized = $ProviderPath -replace '^Registry::',''
    if ($normalized -match '^HKCU:\\?(.*)$') {
        $base = [Microsoft.Win32.Registry]::CurrentUser
        $subPath = $Matches[1]
    } elseif ($normalized -match '^HKLM:\\?(.*)$') {
        $base = [Microsoft.Win32.Registry]::LocalMachine
        $subPath = $Matches[1]
    } else {
        throw "Запись в этот корень реестра не разрешена: $ProviderPath"
    }
    if ([string]::IsNullOrWhiteSpace($subPath)) { return $base }
    $key = $base.OpenSubKey($subPath, $true)
    if ($null -eq $key) { throw "Не удалось открыть раздел реестра для записи: $ProviderPath" }
    return $key
}

function Set-RegistryValueWritable {
    param(
        [Parameter(Mandatory=$true)][string]$KeyPath,
        [Parameter(Mandatory=$true)][AllowEmptyString()][string]$ValueName,
        [Parameter(Mandatory=$true)]$Value,
        [Parameter(Mandatory=$true)][Microsoft.Win32.RegistryValueKind]$Kind
    )
    $key = & $script:openRegistryKeyForWriteFn -ProviderPath $KeyPath
    try { $key.SetValue($ValueName, $Value, $Kind) }
    finally { if ($key -and $key -ne [Microsoft.Win32.Registry]::CurrentUser -and $key -ne [Microsoft.Win32.Registry]::LocalMachine) { $key.Dispose() } }
}

function Remove-RegistryValueWritable {
    param(
        [Parameter(Mandatory=$true)][string]$KeyPath,
        [Parameter(Mandatory=$true)][AllowEmptyString()][string]$ValueName
    )
    $key = & $script:openRegistryKeyForWriteFn -ProviderPath $KeyPath
    try { $key.DeleteValue($ValueName, $false) }
    finally { if ($key -and $key -ne [Microsoft.Win32.Registry]::CurrentUser -and $key -ne [Microsoft.Win32.Registry]::LocalMachine) { $key.Dispose() } }
}

function Restore-SelectedRegistryValue {
    if (-not $script:RegistryChangesList -or $script:RegistryChangesList.SelectedItems.Count -eq 0) {
        [Windows.Forms.MessageBox]::Show('Выберите изменение в списке.', 'Ничего не выбрано', 'OK', 'Information') | Out-Null
        return
    }
    $change = $script:RegistryChangesList.SelectedItems[0].Tag
    # Automatic restoration is deliberately restricted to autorun, Winlogon and IFEO values.
    # Service registry entries are monitored but are not changed by this action.
    $repairRoots = @(
        'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run',
        'HKCU:\Software\Microsoft\Windows\CurrentVersion\RunOnce',
        'HKLM:\Software\Microsoft\Windows\CurrentVersion\Run',
        'HKLM:\Software\Microsoft\Windows\CurrentVersion\RunOnce',
        'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Run',
        'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\RunOnce',
        'HKLM:\Software\Microsoft\Windows NT\CurrentVersion\Winlogon',
        'HKLM:\Software\Microsoft\Windows NT\CurrentVersion\Image File Execution Options'
    )
    $allowed = $false
    foreach ($root in $repairRoots) {
        if ($change.KeyPath -ieq $root -or ($root -like '*Image File Execution Options' -and $change.KeyPath.StartsWith($root + '\',[StringComparison]::OrdinalIgnoreCase))) { $allowed = $true; break }
    }
    if (-not $allowed) {
        [Windows.Forms.MessageBox]::Show('Этот параметр относится к службам или другой системной области. В данной версии он доступен только для наблюдения; автоматическое восстановление для него отключено.', 'Исправление ограничено', 'OK', 'Warning') | Out-Null
        return
    }
    $valueDisplay = if ([string]::IsNullOrEmpty($change.ValueName)) {'(По умолчанию)'} else {$change.ValueName}
    $actionText = if ($null -eq $change.Baseline) { 'Удалить значение, добавленное после контрольного снимка' } else { 'Восстановить значение из контрольного снимка' }
    $confirm = [Windows.Forms.MessageBox]::Show(
        "$actionText`r`n`r`nРаздел: $($change.KeyPath)`r`nПараметр: $valueDisplay`r`n`r`nПеред изменением будет сохранена резервная копия текущего значения. Продолжить?",
        'Подтверждение исправления', [Windows.Forms.MessageBoxButtons]::YesNo, [Windows.Forms.MessageBoxIcon]::Warning
    )
    if ($confirm -ne [Windows.Forms.DialogResult]::Yes) { return }
    try {
        $keyExists = Test-Path -LiteralPath $change.KeyPath
        $currentRecord = $null
        if ($keyExists) {
            $key = Get-Item -LiteralPath $change.KeyPath -ErrorAction Stop
            if ($key.GetValueNames() -contains [string]$change.ValueName) {
                $kindNow = $key.GetValueKind([string]$change.ValueName)
                $valueNow = $key.GetValue([string]$change.ValueName, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
                $currentRecord = [pscustomobject]@{ KeyPath=$change.KeyPath; ValueName=$change.ValueName; ValueKind=[string]$kindNow; Value=(& $script:convertToStoredRegistryValueFn $valueNow $kindNow) }
            }
        }
        $backup = [pscustomobject]@{ SavedAt=(Get-Date).ToString('o'); Computer=$env:COMPUTERNAME; KeyPath=$change.KeyPath; ValueName=$change.ValueName; Record=$currentRecord }
        $backupPath = Join-Path $script:RegistryBackupRoot ('before_restore_' + (Get-Date -Format 'yyyyMMdd_HHmmss_fff') + '.json')
        $backup | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $backupPath -Encoding UTF8

        if ($null -eq $change.Baseline) {
            if ($keyExists) { & $script:removeRegistryValueWritableFn -KeyPath ([string]$change.KeyPath) -ValueName ([string]$change.ValueName) }
        } else {
            if (-not $keyExists) { New-Item -Path $change.KeyPath -Force -ErrorAction Stop | Out-Null }
            $restoreKind = [Microsoft.Win32.RegistryValueKind]([Enum]::Parse([Microsoft.Win32.RegistryValueKind], [string]$change.Baseline.ValueKind))
            $restoreValue = & $script:convertFromStoredRegistryValueFn -Value $change.Baseline.Value -Kind $restoreKind
            & $script:setRegistryValueWritableFn -KeyPath ([string]$change.KeyPath) -ValueName ([string]$change.ValueName) -Value $restoreValue -Kind $restoreKind
        }
        & $script:writeAppLogFn "Выполнено ручное восстановление: $($change.KeyPath) | $valueDisplay | резервная копия: $backupPath" 'WARN'
        [Windows.Forms.MessageBox]::Show("Операция выполнена. Резервная копия сохранена:`r`n$backupPath`r`n`r`nПовторите сравнение, чтобы проверить результат.", 'Исправление выполнено', 'OK', 'Information') | Out-Null
        & $script:compareRegistryWithBaselineFn
    } catch {
        & $script:writeAppLogFn "Ошибка ручного восстановления $($change.KeyPath)\$valueDisplay : $($_.Exception.Message)" 'ERROR'
        [Windows.Forms.MessageBox]::Show("Не удалось выполнить исправление: $($_.Exception.Message)", 'Ошибка исправления', 'OK', 'Error') | Out-Null
    }
}

function Start-RegistryWatch {
    if (-not (Test-Path -LiteralPath $script:RegistryBaselinePath)) {
        [Windows.Forms.MessageBox]::Show('Сначала создайте контрольный снимок.', 'Нет контрольного снимка', [Windows.Forms.MessageBoxButtons]::OK, [Windows.Forms.MessageBoxIcon]::Information) | Out-Null
        return
    }
    $script:RegistryLastReported = @{}
    $script:RegistryWatchTimer.Start()
    $script:RegistryWatchStatus.Text = 'Наблюдение включено. Проверка выполняется раз в 60 секунд.'
    $script:RegistryWatchStatus.ForeColor = $C.Accent
    & $script:writeAppLogFn 'Включено наблюдение за изменениями отслеживаемых веток реестра.'
    & $script:compareRegistryWithBaselineFn
}

function Stop-RegistryWatch {
    if ($script:RegistryWatchTimer) { $script:RegistryWatchTimer.Stop() }
    $script:RegistryWatchStatus.Text = 'Наблюдение остановлено.'
    $script:RegistryWatchStatus.ForeColor = $C.Muted
    & $script:writeAppLogFn 'Наблюдение за реестром остановлено.'
}

function Undo-LastRegistryRepair {
    $lastBackup = Get-ChildItem -LiteralPath $script:RegistryBackupRoot -Filter 'before_restore_*.json' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $lastBackup) {
        [Windows.Forms.MessageBox]::Show('Резервные копии исправлений пока отсутствуют.', 'Нет резервной копии', [Windows.Forms.MessageBoxButtons]::OK, [Windows.Forms.MessageBoxIcon]::Information) | Out-Null
        return
    }
    $backup = Get-Content -LiteralPath $lastBackup.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
    if ([string]$backup.Computer -ne [string]$env:COMPUTERNAME) {
        [Windows.Forms.MessageBox]::Show('Резервная копия создана на другом компьютере. Откат запрещён.', 'Несовпадение компьютера', [Windows.Forms.MessageBoxButtons]::OK, [Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
        return
    }
    $undoAllowed = $false
    $undoRoots = @(
        'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run',
        'HKCU:\Software\Microsoft\Windows\CurrentVersion\RunOnce',
        'HKLM:\Software\Microsoft\Windows\CurrentVersion\Run',
        'HKLM:\Software\Microsoft\Windows\CurrentVersion\RunOnce',
        'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Run',
        'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\RunOnce',
        'HKLM:\Software\Microsoft\Windows NT\CurrentVersion\Winlogon',
        'HKLM:\Software\Microsoft\Windows NT\CurrentVersion\Image File Execution Options'
    )
    foreach ($root in $undoRoots) {
        if ($backup.KeyPath -ieq $root -or ($root -like '*Image File Execution Options' -and $backup.KeyPath.StartsWith($root + '\',[StringComparison]::OrdinalIgnoreCase))) { $undoAllowed = $true; break }
    }
    if (-not $undoAllowed) {
        [Windows.Forms.MessageBox]::Show('Эта резервная копия не относится к разрешённым областям восстановления. Откат запрещён.', 'Откат ограничен', [Windows.Forms.MessageBoxButtons]::OK, [Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
        return
    }
    $answer = [Windows.Forms.MessageBox]::Show("Откатить последнее исправление?`r`n`r`nРаздел: $($backup.KeyPath)`r`nПараметр: $($backup.ValueName)`r`nРезервная копия: $($lastBackup.FullName)", 'Подтверждение отката', [Windows.Forms.MessageBoxButtons]::YesNo, [Windows.Forms.MessageBoxIcon]::Warning)
    if ($answer -ne [Windows.Forms.DialogResult]::Yes) { return }
    try {
        if ($null -eq $backup.Record) {
            if (Test-Path -LiteralPath $backup.KeyPath) { & $script:removeRegistryValueWritableFn -KeyPath ([string]$backup.KeyPath) -ValueName ([string]$backup.ValueName) }
        } else {
            if (-not (Test-Path -LiteralPath $backup.KeyPath)) { New-Item -Path $backup.KeyPath -Force -ErrorAction Stop | Out-Null }
            $kind = [Microsoft.Win32.RegistryValueKind]([Enum]::Parse([Microsoft.Win32.RegistryValueKind], [string]$backup.Record.ValueKind))
            $value = & $script:convertFromStoredRegistryValueFn -Value $backup.Record.Value -Kind $kind
            & $script:setRegistryValueWritableFn -KeyPath ([string]$backup.KeyPath) -ValueName ([string]$backup.ValueName) -Value $value -Kind $kind
        }
        & $script:writeAppLogFn "Выполнен откат последнего исправления из $($lastBackup.FullName)" 'WARN'
        [Windows.Forms.MessageBox]::Show('Последнее исправление отменено. Выполните повторное сравнение.', 'Откат выполнен', [Windows.Forms.MessageBoxButtons]::OK, [Windows.Forms.MessageBoxIcon]::Information) | Out-Null
        & $script:compareRegistryWithBaselineFn
    } catch {
        & $script:writeAppLogFn "Ошибка отката: $($_.Exception.Message)" 'ERROR'
        [Windows.Forms.MessageBox]::Show("Не удалось выполнить откат: $($_.Exception.Message)", 'Ошибка отката', [Windows.Forms.MessageBoxButtons]::OK, [Windows.Forms.MessageBoxIcon]::Error) | Out-Null
    }
}

function Refresh-RegistryBackups {
    if (-not $script:RegistryBackupsList) { return }
    $script:RegistryBackupsList.Items.Clear()
    $files = Get-ChildItem -LiteralPath $script:RegistryBackupRoot -Filter 'before_restore_*.json' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending
    foreach ($file in $files) {
        $keyPath = ''
        $valueName = ''
        try {
            $data = Get-Content -LiteralPath $file.FullName -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
            $keyPath = [string]$data.KeyPath
            $valueName = [string]$data.ValueName
        } catch {
            $keyPath = '(Не удалось прочитать описание)'
        }
        $item = New-Object Windows.Forms.ListViewItem($file.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss'))
        [void]$item.SubItems.Add($file.Name)
        [void]$item.SubItems.Add($keyPath)
        [void]$item.SubItems.Add($(if ($valueName) { $valueName } else { '(По умолчанию)' }))
        $item.Tag = $file.FullName
        [void]$script:RegistryBackupsList.Items.Add($item)
    }
    if ($script:RegistryBackupStatus) {
        $script:RegistryBackupStatus.Text = "Резервных копий: $($files.Count). Папка: $script:RegistryBackupRoot"
    }
}

function Remove-SelectedRegistryBackup {
    if (-not $script:RegistryBackupsList -or $script:RegistryBackupsList.SelectedItems.Count -eq 0) {
        [Windows.Forms.MessageBox]::Show('Выберите резервную копию для удаления.', 'Ничего не выбрано', 'OK', 'Information') | Out-Null
        return
    }
    $item = $script:RegistryBackupsList.SelectedItems[0]
    $path = [string]$item.Tag
    $root = [IO.Path]::GetFullPath($script:RegistryBackupRoot)
    $full = [IO.Path]::GetFullPath($path)
    if (-not $full.StartsWith($root + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase) -or [IO.Path]::GetExtension($full) -ne '.json') {
        [Windows.Forms.MessageBox]::Show('Удаление отменено: недопустимый путь к файлу.', 'Проверка безопасности', 'OK', 'Warning') | Out-Null
        return
    }
    $answer = [Windows.Forms.MessageBox]::Show("Удалить выбранную резервную копию?`r`n`r`n$($item.SubItems[1].Text)`r`n$($item.SubItems[2].Text)`r`n`r`nУдаление необратимо. Убедитесь, что копия больше не нужна для отката.", 'Подтверждение удаления', [Windows.Forms.MessageBoxButtons]::YesNo, [Windows.Forms.MessageBoxIcon]::Warning)
    if ($answer -ne [Windows.Forms.DialogResult]::Yes) { return }
    try {
        Remove-Item -LiteralPath $full -Force -ErrorAction Stop
        & $script:writeAppLogFn "Пользователь удалил резервную копию: $full" 'WARN'
        & $script:refreshRegistryBackupsFn
    } catch {
        [Windows.Forms.MessageBox]::Show("Не удалось удалить резервную копию: $($_.Exception.Message)", 'Ошибка удаления', 'OK', 'Error') | Out-Null
        & $script:writeAppLogFn "Ошибка удаления резервной копии $full : $($_.Exception.Message)" 'ERROR'
    }
}

# Capture helper function bodies before registering WinForms event handlers.
# WinForms callbacks can execute in a dynamic module where ordinary function
# name resolution does not see functions declared in the main script scope.
$script:startInspectorScanFn = ${function:Start-InspectorScan}
$script:completeInspectorScanFn = ${function:Complete-InspectorScan}
$script:refreshReportsFn = ${function:Refresh-Reports}
$script:writeAppLogFn = ${function:Write-AppLog}
$script:convertToStoredRegistryValueFn = ${function:ConvertTo-StoredRegistryValue}
$script:convertFromStoredRegistryValueFn = ${function:ConvertFrom-StoredRegistryValue}
$script:openRegistryKeyForWriteFn = ${function:Open-RegistryKeyForWrite}
$script:setRegistryValueWritableFn = ${function:Set-RegistryValueWritable}
$script:removeRegistryValueWritableFn = ${function:Remove-RegistryValueWritable}
$script:getRegistryMonitorPathsFn = ${function:Get-RegistryMonitorPaths}
$script:getRegistrySnapshotDataFn = ${function:Get-RegistrySnapshotData}
$script:saveRegistryBaselineFn = ${function:Save-RegistryBaseline}
$script:compareRegistryWithBaselineFn = ${function:Compare-RegistryWithBaseline}
$script:restoreSelectedRegistryValueFn = ${function:Restore-SelectedRegistryValue}
$script:startRegistryWatchFn = ${function:Start-RegistryWatch}
$script:stopRegistryWatchFn = ${function:Stop-RegistryWatch}
$script:undoLastRegistryRepairFn = ${function:Undo-LastRegistryRepair}
$script:refreshRegistryBackupsFn = ${function:Refresh-RegistryBackups}
$script:removeSelectedRegistryBackupFn = ${function:Remove-SelectedRegistryBackup}

# --- Main window ---
$form = New-Object Windows.Forms.Form
$form.Text = 'N3M0 System Inspector'
$form.Size = [Drawing.Size]::new(1120, 780)
$form.MinimumSize = [Drawing.Size]::new(1000, 700)
$form.StartPosition = 'CenterScreen'
$form.BackColor = $C.Background
$form.ForeColor = $C.Text
$form.Font = [Drawing.Font]::new('Segoe UI', 9)
$form.KeyPreview = $true

$header = New-Panel 0 0 1100 76
$header.Dock = 'Top'
$header.BackColor = $C.Panel
$form.Controls.Add($header)

$brand = New-Label 'N3M0' 22 12 100 30 18 $C.Accent $true
$header.Controls.Add($brand)
$name = New-Label 'SYSTEM INSPECTOR' 112 15 330 28 16 $C.Text $true
$header.Controls.Add($name)
$tagline = New-Label 'WINDOWS DIAGNOSTICS  /  by N3M0' 114 43 360 20 8 $C.Muted
$header.Controls.Add($tagline)
$version = New-Label 'VERSION 1.0b' 900 25 150 22 9 $C.Muted
$version.TextAlign = 'MiddleRight'
$header.Controls.Add($version)

$footer = New-Panel 0 0 1100 34
$footer.Dock = 'Bottom'
$footer.BackColor = $C.Panel
$form.Controls.Add($footer)
$footer.Controls.Add((New-Label 'N3M0  |  Локальная диагностика Windows  |  Изменения системы выполняются только вручную' 14 7 900 20 8 $C.Muted))

$tabs = New-Object Windows.Forms.TabControl
$tabs.Dock = 'Fill'
$tabs.Padding = [Drawing.Point]::new(14, 6)
$tabs.Font = [Drawing.Font]::new('Segoe UI', 9)
$form.Controls.Add($tabs)
$tabs.BringToFront()

function Add-Tab {
    param([string]$Title)
    $page = New-Object Windows.Forms.TabPage
    $page.Text = $Title
    $page.BackColor = $C.Background
    $page.ForeColor = $C.Text
    [void]$tabs.TabPages.Add($page)
    return $page
}

# Dashboard
$dash = Add-Tab 'Обзор'
$dash.Controls.Add((New-Label 'ЦЕНТР ДИАГНОСТИКИ' 22 20 400 30 16 $C.Text $true))
$dash.Controls.Add((New-Label 'Выберите проверку. Программа работает в режиме чтения и сохраняет отчёты локально.' 24 55 900 24 9 $C.Muted))

$sysPanel = New-Panel 22 98 330 142
$dash.Controls.Add($sysPanel)
$sysPanel.Controls.Add((New-Label 'КОМПЬЮТЕР' 16 12 250 20 9 $C.Accent $true))
$osCaption = (Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue).Caption
$sysPanel.Controls.Add((New-Label $env:COMPUTERNAME 16 40 290 25 13 $C.Text $true))
$sysPanel.Controls.Add((New-Label ([string]$osCaption) 16 72 300 38 9 $C.Muted))
$sysPanel.Controls.Add((New-Label ("Права администратора: " + $(if ($isAdmin) {'да'} else {'нет'})) 16 112 300 20 9 $(if ($isAdmin) {$C.Accent} else {$C.Warning})))

$statePanel = New-Panel 370 98 330 142
$dash.Controls.Add($statePanel)
$statePanel.Controls.Add((New-Label 'СОСТОЯНИЕ ПРОВЕРКИ' 16 12 250 20 9 $C.Accent $true))
$script:StatusLabel = New-Label 'Ожидание команды' 16 43 290 25 12 $C.Text $true
$statePanel.Controls.Add($script:StatusLabel)
$script:Progress = New-Object Windows.Forms.ProgressBar
$script:Progress.Location = [Drawing.Point]::new(16, 82)
$script:Progress.Size = [Drawing.Size]::new(292, 16)
$script:Progress.Style = 'Continuous'
$statePanel.Controls.Add($script:Progress)
$script:ResultCountLabel = New-Label 'Пока нет результатов' 16 108 290 20 8 $C.Muted
$statePanel.Controls.Add($script:ResultCountLabel)

$actionPanel = New-Panel 718 98 350 142
$dash.Controls.Add($actionPanel)
$actionPanel.Controls.Add((New-Label 'БЫСТРЫЕ ДЕЙСТВИЯ' 16 12 250 20 9 $C.Accent $true))
$script:StartAllButton = New-Button 'Полная диагностика' 16 44 150 36
$actionPanel.Controls.Add($script:StartAllButton)
$script:CancelButton = New-Button 'Остановить' 180 44 140 36
$script:CancelButton.Enabled = $false
$actionPanel.Controls.Add($script:CancelButton)
$openReports = New-Button 'Открыть папку отчётов' 16 91 304 32
$actionPanel.Controls.Add($openReports)

$dash.Controls.Add((New-Label 'ЖУРНАЛ СОБЫТИЙ' 22 265 300 24 10 $C.Text $true))
$script:LogBox = New-Object Windows.Forms.RichTextBox
$script:LogBox.Location = [Drawing.Point]::new(22, 294)
$script:LogBox.Size = [Drawing.Size]::new(1045, 345)
$script:LogBox.Anchor = 'Top, Bottom, Left, Right'
$script:LogBox.BackColor = [Drawing.Color]::FromArgb(10, 15, 21)
$script:LogBox.ForeColor = $C.Accent
$script:LogBox.BorderStyle = 'FixedSingle'
$script:LogBox.Font = [Drawing.Font]::new('Consolas', 9)