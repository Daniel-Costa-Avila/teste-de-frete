<#
Watchdog do servidor Teste de Frete.

Mantem o Flask e, quando instalado, o tunel Cloudflare ativos. O watchdog
tambem sobrevive a reinicios do Windows quando registrado pelo
instalar_inicializacao_automatica.ps1.
#>

$ErrorActionPreference = "SilentlyContinue"
$ProjectDir = Split-Path -Parent $PSScriptRoot
$Python = Join-Path $ProjectDir ".venv\Scripts\python.exe"
$Script = Join-Path $ProjectDir "_run_server.py"
$LogFile = Join-Path $ProjectDir "scripts\servidor.log"
$StateFile = Join-Path $ProjectDir "scripts\watchdog-state.json"
$EnvFile = Join-Path $ProjectDir ".env"
$Cloudflared = Join-Path $env:LOCALAPPDATA "cloudflared\cloudflared.exe"
$TunnelConfig = Join-Path $ProjectDir "scripts\cloudflared_config.yml"
$TunnelName = "busca-frete"
$MutexName = "TesteDeFrete-Servidor-Watchdog"
$FailureLimit = 3
$PollSeconds = 10

$Host_ = $env:HOST
$Port = $env:PORT
$Debug = $env:DEBUG
if (Test-Path $EnvFile) {
    foreach ($line in Get-Content $EnvFile) {
        if ($line -match '^\s*HOST\s*=\s*(.+?)\s*$' -and -not $Host_) { $Host_ = $Matches[1].Trim('"''') }
        if ($line -match '^\s*PORT\s*=\s*(.+?)\s*$' -and -not $Port) { $Port = $Matches[1].Trim('"''') }
        if ($line -match '^\s*DEBUG\s*=\s*(.+?)\s*$' -and -not $Debug) { $Debug = $Matches[1].Trim('"''') }
    }
}
if (-not $Host_) { $Host_ = "127.0.0.1" }
if (-not $Port) { $Port = "5000" }
if (-not $Debug) { $Debug = "0" }
$env:HOST = $Host_
$env:PORT = $Port
$env:DEBUG = $Debug
$HealthHost = if ($Host_ -eq "0.0.0.0") { "127.0.0.1" } else { $Host_ }
$HealthUrl = "http://$HealthHost`:$Port/health"

function Write-Log([string]$Message) {
    $line = "[{0}] {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ssK"), $Message
    Add-Content -Path $LogFile -Value $line
    Write-Host $line
}

function Write-State([string]$Status, [string]$Reason, [int]$ServerPid = 0, [int]$TunnelPid = 0) {
    try {
        $state = [ordered]@{
            updated_at = (Get-Date).ToUniversalTime().ToString("o")
            status = $Status
            reason = $Reason
            health_url = $HealthUrl
            server_pid = $ServerPid
            tunnel_pid = $TunnelPid
        }
        $tmp = "$StateFile.tmp"
        $state | ConvertTo-Json | Set-Content -Path $tmp -Encoding UTF8
        Move-Item -LiteralPath $tmp -Destination $StateFile -Force
    } catch {}
}

function Test-ServerHealthy {
    try {
        $resp = Invoke-WebRequest -Uri $HealthUrl -TimeoutSec 5 -UseBasicParsing
        return $resp.StatusCode -eq 200 -and $resp.Content -match '"ok"\s*:\s*true'
    } catch { return $false }
}

function Wait-ServerHealthy([int]$TimeoutSeconds = 30) {
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    do {
        if (Test-ServerHealthy) { return $true }
        Start-Sleep -Seconds 2
    } while ((Get-Date) -lt $deadline)
    return $false
}

function Get-ExistingServer {
    try {
        $process = Get-CimInstance Win32_Process -Filter "Name='python.exe'" |
            Where-Object { $_.CommandLine -like "*$Script*" } | Select-Object -First 1
        if ($process) { return Get-Process -Id $process.ProcessId -ErrorAction SilentlyContinue }
    } catch {}
    return $null
}

function Start-ServerProcess {
    $existing = Get-ExistingServer
    if ($existing -and (Test-ServerHealthy)) {
        Write-Log "Servidor ja estava em execucao (PID $($existing.Id)); reutilizando."
        return $existing
    }
    if ($existing) {
        Write-Log "Servidor existente (PID $($existing.Id)) nao atende $HealthUrl; encerrando para aplicar a configuracao atual."
        Stop-Process -Id $existing.Id -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 2
    }
    Write-Log "Iniciando servidor..."
    return Start-Process -FilePath $Python -ArgumentList "`"$Script`"" `
        -WorkingDirectory $ProjectDir -WindowStyle Hidden `
        -RedirectStandardOutput (Join-Path $ProjectDir "scripts\servidor.out.log") `
        -RedirectStandardError (Join-Path $ProjectDir "scripts\servidor.err.log") -PassThru
}

function Get-RunningTunnel {
    try {
        $found = Get-CimInstance Win32_Process -Filter "Name='cloudflared.exe'" |
            Where-Object { $_.CommandLine -like "*$TunnelName*" } | Select-Object -First 1
        if ($found) { return Get-Process -Id $found.ProcessId -ErrorAction SilentlyContinue }
    } catch {}
    return $null
}

function Start-TunnelProcess {
    if (-not (Test-Path $Cloudflared)) {
        Write-Log "cloudflared nao encontrado; tunel publico nao sera iniciado."
        return $null
    }
    Write-Log "Iniciando tunel '$TunnelName'..."
    $argStr = '--config "{0}" tunnel run {1}' -f $TunnelConfig, $TunnelName
    return Start-Process -FilePath $Cloudflared -ArgumentList $argStr `
        -WorkingDirectory $ProjectDir -WindowStyle Hidden `
        -RedirectStandardOutput (Join-Path $ProjectDir "scripts\cloudflared.out.log") `
        -RedirectStandardError (Join-Path $ProjectDir "scripts\cloudflared.err.log") -PassThru
}

$mutex = New-Object System.Threading.Mutex($false, $MutexName)
if (-not $mutex.WaitOne(0)) {
    Write-Log "Outra instancia do watchdog ja esta ativa; encerrando esta instancia."
    exit 0
}

try {
    Write-Log "===== Watchdog iniciado ====="
    Write-State "starting" "watchdog_started"
    $proc = Start-ServerProcess
    if (Wait-ServerHealthy) {
        Write-Log "Servidor online em $HealthUrl (PID $($proc.Id))."
        Write-State "healthy" "health_check_ok" $proc.Id 0
    } else {
        Write-Log "Servidor nao ficou saudavel apos a inicializacao; sera reavaliado pelo loop."
        Write-State "degraded" "startup_health_timeout" $proc.Id 0
    }

    $tunnel = Get-RunningTunnel
    if (-not $tunnel) { $tunnel = Start-TunnelProcess }
    elseif ($tunnel) { Write-Log "Tunel '$TunnelName' ja estava rodando (PID $($tunnel.Id))." }

    $healthFailures = 0
    while ($true) {
        Start-Sleep -Seconds $PollSeconds
        $tunnelAlive = $tunnel -and (Get-Process -Id $tunnel.Id -ErrorAction SilentlyContinue)
        if (-not $tunnelAlive) {
            $tunnel = Get-RunningTunnel
            if (-not $tunnel) { $tunnel = Start-TunnelProcess }
        }

        $processAlive = $proc -and (Get-Process -Id $proc.Id -ErrorAction SilentlyContinue)
        if (-not $processAlive) {
            Write-Log "Processo do servidor caiu. Reiniciando..."
            Write-State "recovering" "process_exit" 0 $(if ($tunnel) { $tunnel.Id } else { 0 })
            $proc = Start-ServerProcess
            $healthFailures = 0
            if (Wait-ServerHealthy) {
                Write-Log "Servidor reativado com sucesso (PID $($proc.Id))."
                Write-State "healthy" "recovered_after_process_exit" $proc.Id $(if ($tunnel) { $tunnel.Id } else { 0 })
            }
            continue
        }

        if (Test-ServerHealthy) {
            if ($healthFailures -gt 0) { Write-Log "Saude restaurada apos $healthFailures falha(s)." }
            $healthFailures = 0
            Write-State "healthy" "health_check_ok" $proc.Id $(if ($tunnel) { $tunnel.Id } else { 0 })
            continue
        }

        $healthFailures++
        Write-Log "Falha de saude $healthFailures/$FailureLimit em $HealthUrl."
        if ($healthFailures -lt $FailureLimit) { continue }

        Write-Log "Servidor nao respondeu em $FailureLimit verificacoes; reiniciando PID $($proc.Id)."
        Write-State "recovering" "health_check_failed" $proc.Id $(if ($tunnel) { $tunnel.Id } else { 0 })
        Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 2
        $proc = Start-ServerProcess
        $healthFailures = 0
        if (Wait-ServerHealthy) {
            Write-Log "Servidor reativado apos falha de saude (PID $($proc.Id))."
            Write-State "healthy" "recovered_after_health_failure" $proc.Id $(if ($tunnel) { $tunnel.Id } else { 0 })
        } else {
            Write-State "degraded" "recovery_health_timeout" $proc.Id $(if ($tunnel) { $tunnel.Id } else { 0 })
        }
    }
} finally {
    try { $mutex.ReleaseMutex() } catch {}
    $mutex.Dispose()
}
