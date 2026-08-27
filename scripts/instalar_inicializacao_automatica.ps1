<#
Registra o watchdog do servidor "Teste de Frete" no Agendador de Tarefas do Windows,
para que ele inicie automaticamente no logon do usuario, no boot do Windows e,
adicionalmente, sempre que o sistema registrar uma queda/desligamento inesperado
(Event ID 41 ou 6008), alem do proprio Task Scheduler reiniciar a tarefa caso ela pare.

Execute este script uma unica vez (pode precisar rodar como Administrador).
#>

$ErrorActionPreference = "Stop"

$ProjectDir = Split-Path -Parent $PSScriptRoot
$BatPath    = Join-Path $ProjectDir "scripts\iniciar_servidor.bat"
$TaskName   = "TesteDeFrete-Servidor"

$action = New-ScheduledTaskAction -Execute $BatPath -WorkingDirectory $ProjectDir

$trigger1 = New-ScheduledTaskTrigger -AtLogOn
$trigger2 = New-ScheduledTaskTrigger -AtStartup

# Gatilho extra: reage a eventos do Windows que indicam queda de energia/desligamento
# inesperado (Kernel-Power ID 41) ou reinicio apos desligamento nao limpo (EventLog ID 6008).
$eventTriggerClass = Get-CimClass -ClassName MSFT_TaskEventTrigger -Namespace Root/Microsoft/Windows/TaskScheduler
$trigger3 = New-CimInstance -CimClass $eventTriggerClass -ClientOnly
$trigger3.Subscription = @'
<QueryList><Query Id="0" Path="System"><Select Path="System">*[System[(EventID=41 or EventID=6008)]]</Select></Query></QueryList>
'@
$trigger3.Enabled = $true

$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -StartWhenAvailable `
    -RestartCount 999 `
    -RestartInterval (New-TimeSpan -Minutes 1) `
    -ExecutionTimeLimit (New-TimeSpan -Days 0) `
    -MultipleInstances IgnoreNew

$principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Limited

Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue

Register-ScheduledTask -TaskName $TaskName `
    -Action $action `
    -Trigger @($trigger1, $trigger2, $trigger3) `
    -Settings $settings `
    -Principal $principal `
    -Description "Mantem o servidor Teste de Frete rodando automaticamente, com auto-reinicio via watchdog e reacao a quedas/desligamentos inesperados do sistema."

Write-Host "Tarefa '$TaskName' registrada com sucesso."
Write-Host "O servidor ira iniciar automaticamente no proximo logon/boot."
Write-Host ""
Write-Host "Para iniciar agora sem reiniciar o computador, rode:"
Write-Host "  Start-ScheduledTask -TaskName '$TaskName'"
Write-Host ""
Write-Host "Verifique a tarefa com:"
Write-Host "  Get-ScheduledTask -TaskName '$TaskName' | Get-ScheduledTaskInfo"
Write-Host "Estado do watchdog:"
Write-Host "  Get-Content '$ProjectDir\scripts\watchdog-state.json'"
