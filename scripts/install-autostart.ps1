# Автозапуск StoryAudit без прав администратора.
#
# Кладёт в папку автозагрузки пользователя ярлык-обёртку, которая при входе в
# систему запускает скрытый супервизор (scripts\boot.ps1). Супервизор поднимает
# PostgreSQL, API, воркер и туннель, проверяет их раз в минуту и делает бэкап.
#
# Почему не Планировщик: Register-ScheduledTask с любым типом входа отдаёт
# «Отказано в доступе» без прав администратора (проверено). С правами админа
# можно дополнительно завести задачи на старт системы — см. раздел в HANDOFF.
#
# Использование:
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\install-autostart.ps1
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\install-autostart.ps1 -Status
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\install-autostart.ps1 -Uninstall

param(
    [switch]$Uninstall,
    [switch]$Status
)

$root = "C:\work\narrative_audit"
$startup = [Environment]::GetFolderPath("Startup")
$shortcutPath = Join-Path $startup "StoryAudit.lnk"
$vbsPath = Join-Path $root "scripts\run-supervisor.vbs"

function Show-Status {
    if (Test-Path $shortcutPath) {
        Write-Host "Автозапуск: установлен ($shortcutPath)"
    } else {
        Write-Host "Автозапуск: НЕ установлен"
    }

    $supervisors = @(Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -and $_.CommandLine -match 'boot\.ps1' })
    Write-Host ("Супервизор: " + $(if ($supervisors.Count -gt 0) { "работает (pid " + ($supervisors.ProcessId -join ", ") + ")" } else { "не запущен" }))

    $statusFile = Join-Path $root "logs\watchdog-status.json"
    if (Test-Path $statusFile) {
        Write-Host "Последняя проверка:"
        Get-Content $statusFile | Write-Host
    }
    $logFile = Join-Path $root "logs\supervisor.log"
    if (Test-Path $logFile) {
        Write-Host "Последние строки журнала:"
        Get-Content $logFile -Tail 5 | Write-Host
    }
}

if ($Status) {
    Show-Status
    exit 0
}

if ($Uninstall) {
    if (Test-Path $shortcutPath) {
        Remove-Item $shortcutPath -Force
        Write-Host "Автозапуск снят: $shortcutPath"
    } else {
        Write-Host "Автозапуск и не был установлен"
    }
    if (Test-Path $vbsPath) { Remove-Item $vbsPath -Force }
    Write-Host "Супервизор останется работать до перезагрузки или пока его не остановят вручную."
    exit 0
}

# Обёртка: запускает PowerShell скрыто (0) и не ждёт его (False)
$vbs = @'
Set shell = CreateObject("WScript.Shell")
shell.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File ""C:\work\narrative_audit\scripts\boot.ps1""", 0, False
'@
Set-Content -Path $vbsPath -Value $vbs -Encoding ascii

$shell = New-Object -ComObject WScript.Shell
$shortcut = $shell.CreateShortcut($shortcutPath)
$shortcut.TargetPath = "$env:SystemRoot\System32\wscript.exe"
$shortcut.Arguments = '"' + $vbsPath + '"'
$shortcut.WorkingDirectory = $root
$shortcut.WindowStyle = 7
$shortcut.Description = "StoryAudit: PostgreSQL, API, воркер, туннель и сторож"
$shortcut.Save()

Write-Host "Автозапуск установлен: $shortcutPath"
Write-Host "Обёртка: $vbsPath"
Write-Host ""
Show-Status
Write-Host ""
Write-Host "Запустить супервизор сейчас:"
Write-Host "  Start-Process wscript.exe -ArgumentList '$vbsPath'"
