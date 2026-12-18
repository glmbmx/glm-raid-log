# GLM loot exporter (Windows PowerShell)
# Reads the GLMLogButton addon's SavedVariables after a /reload or logout,
# extracts recorded loot entries, and writes a CSV ready to import into
# the GLM platform. If $UploadUrl is set, POSTs the CSV there instead.
#
# Usage:
#   powershell -ExecutionPolicy Bypass -File Export-GLMLoot.ps1
# Edit the settings below first. The SavedVariables path contains your
# account name: WTF\Account\<ACCOUNT>\SavedVariables\GLMLogButton.lua

$SavedVariables = "C:\Program Files (x86)\World of Warcraft\_forever_\WTF\Account\YOURACCOUNT\SavedVariables\GLMLogButton.lua"
$OutFolder      = "$env:USERPROFILE\Documents\GLMLogs"
$UploadUrl      = ""   # optional: platform loot import endpoint

if (-not (Test-Path $SavedVariables)) {
    Write-Host "SavedVariables not found: $SavedVariables"
    Write-Host "Fix the account name in this script, and /reload or log out in game first."
    exit 1
}
if (-not (Test-Path $OutFolder)) { New-Item -ItemType Directory -Path $OutFolder | Out-Null }

$content = Get-Content $SavedVariables -Raw
$entries = [regex]::Matches($content, '"(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\|[^"]+)"') |
    ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique

if (-not $entries) { Write-Host "No loot entries found."; exit 0 }

$stamp = Get-Date -Format "yyyyMMdd-HHmmss"
$csv = Join-Path $OutFolder "glm-loot-$stamp.csv"
$rows = @("datetime,zone,player,item_id,item_name,quality")
foreach ($e in $entries) {
    $p = $e -split "\|"
    $rows += ('"{0}","{1}","{2}",{3},"{4}",{5}' -f $p[0], $p[1], $p[2], $p[3], $p[4], $p[5])
}
$rows | Set-Content $csv -Encoding UTF8
Write-Host "$($entries.Count) loot entries -> $csv"

if ($UploadUrl) {
    try {
        Invoke-RestMethod -Uri $UploadUrl -Method Post -Form @{ file = Get-Item $csv } | Out-Null
        Write-Host "Uploaded to $UploadUrl"
    } catch {
        Write-Host "Upload failed: $($_.Exception.Message). CSV is saved at $csv"
    }
} else {
    Write-Host "No UploadUrl set: import this CSV in the GLM platform loot section."
}
Write-Host "After importing, run /glmlog loot clear in game so entries are not exported twice."
