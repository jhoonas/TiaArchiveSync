<#
Creates (or with -Remove deletes) the scheduled task "TiaArchiveSync" for the current user.
It runs TiaArchiveSync.ps1 without a window every few minutes and after logon, only while
the user is logged on (TIA Portal and OneDrive need the user's session).
#>
param(
    [int]$Minutes = 10,
    [switch]$Remove
)
$ErrorActionPreference = 'Stop'
$name = 'TiaArchiveSync'

if ($Remove) {
    if (Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $name -Confirm:$false
        Write-Host "Scheduled task '$name' removed."
    } else {
        Write-Host "There is no scheduled task '$name'."
    }
    return
}

$script = Join-Path $PSScriptRoot 'TiaArchiveSync.ps1'
if (-not (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'config.json'))) {
    throw "config.json is missing in $PSScriptRoot (copy config.example.json and edit it)."
}
$user = [Security.Principal.WindowsIdentity]::GetCurrent().Name

# conhost --headless runs PowerShell without showing a console window.
$action = New-ScheduledTaskAction -Execute "$env:WINDIR\System32\conhost.exe" `
    -Argument "--headless powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$script`"" `
    -WorkingDirectory $PSScriptRoot
$atLogon = New-ScheduledTaskTrigger -AtLogOn -User $user
$atLogon.Delay = 'PT5M'
$repeat = New-ScheduledTaskTrigger -Once -At (Get-Date).Date -RepetitionInterval (New-TimeSpan -Minutes $Minutes)
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
    -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours 12)
$principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited

Register-ScheduledTask -TaskName $name -Action $action -Trigger $atLogon, $repeat -Settings $settings `
    -Principal $principal -Force `
    -Description 'Exports new TIA Portal archives (.zap18) and commits them to git. See TiaArchiveSync\README.md.' | Out-Null
Write-Host "Scheduled task '$name' created: runs every $Minutes minutes and 5 minutes after logon, while you are logged on."
