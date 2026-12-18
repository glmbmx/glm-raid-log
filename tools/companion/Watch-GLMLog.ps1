# GLM Log companion watcher (Windows PowerShell)
# Watches WoWCombatLog.txt. When the file stops growing for $StableSeconds
# (i.e. you stopped logging / left the instance), it copies the log to a
# timestamped file in $OutFolder and, if $UploadUrl is set, POSTs it there.
# WoW addons cannot upload files or use the internet, so this desktop
# companion is the auto-upload half of the system.
#
# Usage:
#   powershell -ExecutionPolicy Bypass -File Watch-GLMLog.ps1
# Edit the three settings below first.

$WowLogsFolder = "C:\Program Files (x86)\World of Warcraft\_forever_\Logs"
$OutFolder     = "$env:USERPROFILE\Documents\GLMLogs"
$UploadUrl     = ""   # optional: platform upload endpoint, e.g. https://example.com/upload
$StableSeconds = 20

$logFile = Join-Path $WowLogsFolder "WoWCombatLog.txt"
if (-not (Test-Path $OutFolder)) { New-Item -ItemType Directory -Path $OutFolder | Out-Null }
Write-Host "Watching $logFile"
Write-Host "Finished logs will be copied to $OutFolder. Press Ctrl+C to stop."

$lastSize = -1
$stableSince = $null
$lastCopiedSize = -1

while ($true) {
    Start-Sleep -Seconds 2
    if (-not (Test-Path $logFile)) { continue }
    $size = (Get-Item $logFile).Length
    if ($size -ne $lastSize) {
        $lastSize = $size
        $stableSince = Get-Date
        continue
    }
    if ($size -gt 0 -and $size -ne $lastCopiedSize -and $stableSince -and
        ((Get-Date) - $stableSince).TotalSeconds -ge $StableSeconds) {
        $stamp = Get-Date -Format "yyyyMMdd-HHmmss"
        $dest = Join-Path $OutFolder "WoWCombatLog-$stamp.txt"
        Copy-Item $logFile $dest -Force
        $lastCopiedSize = $size
        Write-Host "[$stamp] Log finished ($size bytes) -> $dest"
        if ($UploadUrl) {
            try {
                Invoke-RestMethod -Uri $UploadUrl -Method Post -Form @{ file = Get-Item $dest } | Out-Null
                Write-Host "Uploaded to $UploadUrl"
            } catch {
                Write-Host "Upload failed: $($_.Exception.Message). File is saved at $dest"
            }
        } else {
            Write-Host "No UploadUrl set: drag this file into the GLM platform upload box."
        }
    }
}
