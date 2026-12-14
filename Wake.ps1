param(
    [Parameter(Mandatory = $true, Position = 0)]
    [double]$Hours,

    [Parameter(Mandatory = $true, Position = 1)]
    [string]$Command
)

$RunAt = (Get-Date).AddHours($Hours)
$TaskName = "Wake Powershell " + [guid]::NewGuid().ToString("N")

Register-ScheduledTask `
    -TaskName $TaskName `
    -Action (
        New-ScheduledTaskAction `
            -Execute "powershell.exe" `
            -Argument (
                "-NoProfile -ExecutionPolicy Bypass -EncodedCommand " +
                [Convert]::ToBase64String( [Text.Encoding]::Unicode.GetBytes($Command) )
            )
    ) `
    -Trigger (New-ScheduledTaskTrigger -Once -At $RunAt) `
    -Settings (New-ScheduledTaskSettingsSet -WakeToRun -StartWhenAvailable) `
    -Force | Out-Null

Write-Host ""
Write-Host "Task created."
Write-Host "Name:    $TaskName"
Write-Host "Runs at: $RunAt"
Write-Host "In:      $Hours hr."
Write-Host "Command: $Command"