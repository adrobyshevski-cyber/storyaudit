# Супервизор стека StoryAudit: запускается при входе в систему и держит всё живым.
#
# Почему не Планировщик: регистрация задач (даже S4U/Interactive) требует прав
# администратора, а на этой машине их нет. Папка Startup и процесс-супервизор
# дают то же поведение без UAC: старт при входе в систему и перезапуск упавшего
# раз в минуту. Минус один: если машина перезагрузится и никто не войдёт в
# систему, стек не поднимется — это лечится только задачей от админа или VPS.
#
# Что делает:
#   1. при старте: PostgreSQL (если не отвечает) → start-public.ps1 → туннель;
#   2. раз в минуту: scripts\watchdog.ps1 -Quiet (API, воркер, туннель);
#   3. раз в сутки после 03:30: scripts\backup-db.ps1;
#   4. всё пишет в logs\supervisor.log.
#
# Проверить вручную: powershell -NoProfile -ExecutionPolicy Bypass -File scripts\boot.ps1
# Установить в автозапуск: scripts\install-autostart.ps1

param(
    [int]$IntervalSeconds = 45
)

$root = "C:\work\narrative_audit"
$logs = Join-Path $root "logs"
$logFile = Join-Path $logs "supervisor.log"
$pg = "C:\work\pgsql"
New-Item -ItemType Directory -Force -Path $logs | Out-Null

function Write-Log {
    param([string]$Message)
    $line = "{0} {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Message
    $line | Out-File -FilePath $logFile -Append -Encoding utf8
}

function Test-Postgres {
    & "$pg\bin\pg_isready.exe" -h 127.0.0.1 -p 5432 -q | Out-Null
    return $LASTEXITCODE -eq 0
}

function Start-Postgres {
    # pg_ctl из консоли падает с 0xC0000142 — только через Start-Process
    Start-Process -FilePath "$pg\bin\pg_ctl.exe" `
        -ArgumentList @("-D", "C:\work\pgdata", "-l", "C:\work\pg.log", "-o", '"-p 5432"', "start") `
        -WindowStyle Hidden
    for ($i = 0; $i -lt 20; $i++) {
        Start-Sleep -Seconds 1
        if (Test-Postgres) { return $true }
    }
    return $false
}

Write-Log "Супервизор запущен (pid $PID)"

if (-not (Test-Postgres)) {
    Write-Log "PostgreSQL не отвечает — запускаю"
    if (Start-Postgres) { Write-Log "PostgreSQL поднят" } else { Write-Log "PostgreSQL поднять не удалось" }
}

# Вывод дочернего процесса направляем в отдельный файл, а не в конвейер:
# дочерние процессы держат унаследованный handle, и конвейер ждал бы их вечно
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $root "scripts\start-public.ps1") *>> (Join-Path $logs "bootstrap.log")

$lastBackupDate = (Get-Date).Date.AddDays(-1)
$failures = 0

while ($true) {
    Start-Sleep -Seconds $IntervalSeconds
    try {
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $root "scripts\watchdog.ps1") -Quiet *>> (Join-Path $logs "watchdog-run.log")
        if ($LASTEXITCODE -ne 0) {
            $failures += 1
            Write-Log "Проверка не прошла (подряд $failures)"
        } else {
            $failures = 0
        }
    } catch {
        Write-Log ("Ошибка проверки: " + $_.Exception.Message)
    }

    $now = Get-Date
    if ($now.Hour -eq 3 -and $now.Minute -ge 30 -and $lastBackupDate -ne $now.Date) {
        Write-Log "Ежедневный бэкап базы"
        try {
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $root "scripts\backup-db.ps1") 2>&1 |
                Out-File -FilePath $logFile -Append -Encoding utf8
            $lastBackupDate = $now.Date
        } catch {
            Write-Log ("Бэкап не удался: " + $_.Exception.Message)
        }
    }
}
