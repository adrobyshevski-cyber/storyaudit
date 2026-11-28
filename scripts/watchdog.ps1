# Сторож стека StoryAudit: раз в 5 минут проверяет API, воркер и туннель.
#
# Что делает:
#   1. cloudflared: нет процесса — запускает; больше одного — оставляет один,
#      лишние останавливает (раньше после ручных запусков висело три коннектора);
#   2. API: /health/ready не отвечает — перезапускает стек (stop → start);
#   3. воркер: процесса app.worker нет — перезапускает стек (именно его падение
#      оставляло аудиты в статусе «в очереди»);
#   4. пишет историю в logs/watchdog.log и сводку в logs/watchdog-status.json;
#   5. если в .env.production есть TELEGRAM_BOT_TOKEN/TELEGRAM_CHAT_ID —
#      присылает уведомление о перезапуске.
#
# Запуск: powershell -NoProfile -ExecutionPolicy Bypass -File scripts\watchdog.ps1
# Ставится в планировщик скриптом scripts\install-autostart.ps1.

param(
    [switch]$Quiet
)

$root = "C:\work\narrative_audit"
$logs = Join-Path $root "logs"
$logFile = Join-Path $logs "watchdog.log"
$statusFile = Join-Path $logs "watchdog-status.json"
$markerFile = Join-Path $logs "watchdog-restart.marker"
$envFile = Join-Path $root ".env.production"
$pg = "C:\work\pgsql"

# Обновлённый бинарь кладём рядом с проектом; если его нет — берём системный.
$cloudflaredCandidates = @(
    "C:\work\bin\cloudflared.exe",
    "C:\Program Files (x86)\cloudflared\cloudflared.exe"
)

New-Item -ItemType Directory -Force -Path $logs | Out-Null

function Write-Log {
    param([string]$Message)
    $line = "{0} {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Message
    $line | Out-File -FilePath $logFile -Append -Encoding utf8
    if (-not $Quiet) { Write-Host $line }
}

function Get-EnvValue {
    param([string]$Name)
    if (-not (Test-Path $envFile)) { return "" }
    $match = Select-String -Path $envFile -Pattern "^$Name=(.+)$" | Select-Object -Last 1
    if ($match) { return $match.Matches.Groups[1].Value.Trim().Trim('"') }
    return ""
}

function Send-Telegram {
    param([string]$Text)
    $token = Get-EnvValue "TELEGRAM_BOT_TOKEN"
    $chat = Get-EnvValue "TELEGRAM_CHAT_ID"
    if (-not $token -or -not $chat) { return }
    try {
        $body = @{ chat_id = $chat; text = $Text; parse_mode = "HTML"; disable_web_page_preview = $true } |
            ConvertTo-Json -Compress
        Invoke-RestMethod -Uri "https://api.telegram.org/bot$token/sendMessage" -Method Post `
            -ContentType "application/json; charset=utf-8" `
            -Body ([System.Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 10 | Out-Null
    } catch {
        Write-Log ("Telegram недоступен: " + $_.Exception.Message)
    }
}

function Get-PythonProcesses {
    param([string]$Pattern)
    @(Get-CimInstance Win32_Process -Filter "Name = 'python.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -and $_.CommandLine -match $Pattern })
}

function Test-Api {
    for ($i = 0; $i -lt 2; $i++) {
        try {
            $response = Invoke-WebRequest -Uri "http://127.0.0.1:8000/health/ready" -UseBasicParsing -TimeoutSec 5
            if ($response.StatusCode -eq 200) { return $true }
        } catch {
            if ($i -lt 1) { Start-Sleep -Seconds 3 }
        }
    }
    return $false
}

function Repair-Stack {
    param([string]$Reason)
    $now = Get-Date
    if (Test-Path $markerFile) {
        $last = (Get-Item $markerFile).LastWriteTime
        if (($now - $last).TotalSeconds -lt 90) {
            Write-Log "Пропускаю перезапуск ($Reason): предыдущий был $([int]($now - $last).TotalSeconds) c назад"
            return
        }
    }
    Set-Content -Path $markerFile -Value $now.ToString("o")
    Write-Log "Перезапуск стека: $Reason"
    Send-Telegram ("<b>StoryAudit</b>: перезапуск стека`nПричина: " + $Reason)

    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $root "scripts\stop-dev.ps1") 2>&1 |
        Out-File -FilePath $logFile -Append -Encoding utf8
    Start-Sleep -Seconds 3
    Start-Process -FilePath "powershell.exe" -WindowStyle Hidden -ArgumentList @(
        "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", (Join-Path $root "scripts\start-public.ps1")
    )
    Start-Sleep -Seconds 30
}

# --- 1. туннель -------------------------------------------------------------
$cloudflared = $cloudflaredCandidates | Where-Object { Test-Path $_ } | Select-Object -First 1
$tunnels = @(Get-CimInstance Win32_Process -Filter "Name = 'cloudflared.exe'" -ErrorAction SilentlyContinue)

if (-not $cloudflared) {
    Write-Log "cloudflared не найден — проверьте установку"
} elseif ($tunnels.Count -eq 0) {
    Write-Log "Туннель не запущен — поднимаю"
    # Через планировщик: cloudflared, запущенный из консоли, умирает вместе с ней.
    Start-Process -FilePath $cloudflared -ArgumentList @("tunnel", "run", "storyaudit") -WindowStyle Hidden
    Send-Telegram "<b>StoryAudit</b>: туннель не работал, поднял заново"
    Start-Sleep -Seconds 8
} elseif ($tunnels.Count -gt 1) {
    $keep = $tunnels | Sort-Object CreationDate -Descending | Select-Object -First 1
    $extra = $tunnels | Where-Object { $_.ProcessId -ne $keep.ProcessId }
    foreach ($process in $extra) {
        Stop-Process -Id $process.ProcessId -Force -ErrorAction SilentlyContinue
    }
    Write-Log ("Лишние коннекторы туннеля остановлены: " + (($extra | ForEach-Object { $_.ProcessId }) -join ", ") + "; оставлен " + $keep.ProcessId)
}

# --- 2-3. API и воркер ------------------------------------------------------
$apiOk = Test-Api
$workers = Get-PythonProcesses "app\.worker"

if (-not $apiOk) {
    Repair-Stack "API не отвечает на /health/ready"
    $apiOk = Test-Api
} elseif ($workers.Count -eq 0) {
    Repair-Stack "нет процесса app.worker"
}

$workersAfter = Get-PythonProcesses "app\.worker"
$tunnelsAfter = @(Get-CimInstance Win32_Process -Filter "Name = 'cloudflared.exe'" -ErrorAction SilentlyContinue)

$status = [ordered]@{
    checked_at     = (Get-Date).ToString("o")
    api_ready      = $apiOk
    worker_count   = $workersAfter.Count
    tunnel_count   = $tunnelsAfter.Count
    cloudflared    = $cloudflared
}
$status | ConvertTo-Json | Out-File -FilePath $statusFile -Encoding utf8

if (-not $apiOk -or $workersAfter.Count -eq 0 -or $tunnelsAfter.Count -eq 0) {
    Write-Log ("Проблема после проверки: api=" + $apiOk + " worker=" + $workersAfter.Count + " tunnel=" + $tunnelsAfter.Count)
    exit 1
}
if (-not $Quiet) { Write-Log "OK: api=200 worker=$($workersAfter.Count) tunnel=$($tunnelsAfter.Count)" }
exit 0
