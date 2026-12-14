# Windows controller side of fps-soak.py win-to-mac. Run in the current user's PowerShell after quitting
# Desk Remote from the tray. Restarts Desk Remote with DESK_SOAK_STATS so each player process copies its
# whitelisted statistics lines (no addresses) to this run's folder, optionally records PresentMon for
# Moonlight.exe, counts down the soak, and prints the folder to copy to the Mac.
param(
    [ValidateRange(60,3600)][int]$Seconds = 300,
    [ValidateSet('1080p60','1440p60','2160p60')][string]$Tier = '1080p60',
    [string]$PresentMon = '',
    [string]$App = (Join-Path $env:ProgramFiles 'Desk Remote\Desk Remote.exe')
)
$ErrorActionPreference = 'Stop'
$session = (Get-Process -Id $PID).SessionId
if (Get-Process -Name 'Desk Remote' -ErrorAction SilentlyContinue | Where-Object SessionId -eq $session) {
    throw 'Quit Desk Remote from the tray icon first, so it restarts with the soak setting.'
}
if (-not (Test-Path -LiteralPath $App)) { throw "Desk Remote not found: $App" }
$out = Join-Path $env:USERPROFILE ('desk-soak\' + (Get-Date -Format 'yyyyMMdd-HHmmss') + "-win-to-mac-$Tier")
New-Item -ItemType Directory -Path $out | Out-Null
$env:DESK_SOAK_STATS = $out
Start-Process -FilePath $App
Remove-Item Env:\DESK_SOAK_STATS

Write-Output "Soak folder: $out"
Write-Output "In Desk Remote set quality to $Tier (not Auto), connect to the Mac, and leave the player in front."
Write-Output 'Do not move the mouse or type into the player during the run.'

$log = $null
while (-not $log) {
    Start-Sleep -Milliseconds 500
    $log = Get-ChildItem -LiteralPath $out -Filter 'player-*.log' |
        Where-Object { Select-String -LiteralPath $_.FullName -SimpleMatch 'Received first video packet' -Quiet } |
        Select-Object -First 1
}
Write-Output 'First video packet seen. Soak started.'
$pm = $null
if ($PresentMon) {
    # PresentMon 2.x options. Needs an elevated shell or the Performance Log Users group.
    $pm = Start-Process -FilePath $PresentMon -PassThru -WindowStyle Minimized -ArgumentList @(
        '--process_name', 'Moonlight.exe', '--output_file', (Join-Path $out 'presentmon.csv'),
        '--timed', ($Seconds + 5), '--terminate_after_timed', '--stop_existing_session')
}
$clock = [Diagnostics.Stopwatch]::StartNew()
while ($clock.Elapsed.TotalSeconds -lt $Seconds) {
    $left = [int]($Seconds - $clock.Elapsed.TotalSeconds)
    Write-Progress -Activity "60 FPS soak $Tier" -Status "$left s left" -PercentComplete (100 * $clock.Elapsed.TotalSeconds / $Seconds)
    Start-Sleep -Seconds 1
}
Write-Progress -Activity "60 FPS soak $Tier" -Completed
[Console]::Beep()
Write-Output 'Time is up. Click the player window and press Ctrl+Alt+Shift+Q to end the stream.'
Write-Output '(The Desk Remote disconnect button stops the player without its final statistics.)'
$deadline = [Diagnostics.Stopwatch]::StartNew()
while (-not (Select-String -LiteralPath $log.FullName -SimpleMatch 'Global video stats' -Quiet)) {
    if ($deadline.Elapsed.TotalMinutes -gt 10) { Write-Warning 'No final statistics after 10 minutes.'; break }
    Start-Sleep -Seconds 1
}
Start-Sleep -Seconds 2
if ($pm -and -not $pm.HasExited) { $pm.WaitForExit(15000) | Out-Null }
Write-Output "Done. Copy this folder to the Mac and give its path to fps-soak.py:"
Write-Output $out
