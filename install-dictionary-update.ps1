# Schedules the daily dictionary update: once a day update_dictionary_terms.py adds the
# names you keep dictating to %APPDATA%\LocalSTT\dictionary.json and drops the ones it
# added that you no longer use. It runs in WSL, which needs python3.
#
#   .\install-dictionary-update.ps1            schedule it (daily at 13:00)
#   .\install-dictionary-update.ps1 -Remove    turn it off
#
# A day the computer was off or you were signed out runs as soon as you are back.
param(
    [string]$Distro = '',
    [string]$At = '13:00',
    [switch]$Remove
)
$ErrorActionPreference = 'Stop'
$name = 'LocalSTT dictionary update'

if ($Remove) {
    if (Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $name -Confirm:$false
        "Removed the scheduled task '$name'. dictionary.json keeps its terms."
    } else {
        "The scheduled task '$name' was not there."
    }
    return
}

$vbs = Join-Path $PSScriptRoot 'update-dictionary.vbs'
if (-not (Test-Path -LiteralPath $vbs)) { throw "Missing $vbs" }
$arguments = '"' + $vbs + '"'
if ($Distro) { $arguments += ' ' + $Distro }
$action = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument $arguments -WorkingDirectory $PSScriptRoot
$trigger = New-ScheduledTaskTrigger -Daily -At $At
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -ExecutionTimeLimit (New-TimeSpan -Minutes 15) -MultipleInstances IgnoreNew
$principal = New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) `
    -LogonType Interactive -RunLevel Limited
Register-ScheduledTask -TaskName $name -Action $action -Trigger $trigger -Settings $settings -Principal $principal `
    -Description 'Adds the names you keep dictating to LocalSTT''s dictionary.json. See update_dictionary_terms.py.' -Force | Out-Null
"Scheduled '$name' daily at $At (a missed day runs when you are next signed in)."
"Changes are logged to $env:APPDATA\LocalSTT\dictionary-changes.log"
"Turn it off: .\install-dictionary-update.ps1 -Remove"
