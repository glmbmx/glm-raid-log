# GLM Auto-Uploader (Windows PowerShell) - background upload, no manual paste.
#
# What it does, while running in the background:
#   1. Watches WoWCombatLog.txt. When logging stops (file stable), it
#      fingerprints the run, copies the log + loot entries into the
#      platform git repo under data/inbox/<accountName>/<fingerprint>/,
#      commits and pushes. The platform dedupes by fingerprint, so if
#      several raiders upload the same run it shows one canonical run.
#   2. Optionally posts a summary to a Discord webhook.
#
# Credentials: this script contains NO secret. Git push uses each
# raider's own GitHub login (Git Credential Manager caches it after the
# first push), so every guildie uploads under their own account.
# Do NOT embed a shared token in a distributed copy: anyone could
# extract it and write to the repo as the guild.
#
# Setup (once per raider):
#   1. Install Git for Windows, clone the platform repo.
#   2. Copy glm-uploader.config.example.json to glm-uploader.config.json
#      next to this script and edit the paths + accountName.
#   3. Run: powershell -ExecutionPolicy Bypass -File GLM-AutoUploader.ps1
#      First push may pop a GitHub login window; after that it is silent.

$ConfigPath = Join-Path $PSScriptRoot "glm-uploader.config.json"
if (-not (Test-Path $ConfigPath)) {
    Write-Host "Missing glm-uploader.config.json - copy the example and edit it."
    exit 1
}
$cfg = Get-Content $ConfigPath -Raw | ConvertFrom-Json
Write-Host "GLM Auto-Uploader running as $($cfg.accountName). Watching $($cfg.wowLogsFolder) for WoWCombatLog*.txt"
Write-Host "Press Ctrl+C to stop."

function Get-RunFingerprint($path) {
    # Fingerprint from first/last timestamps + encounter names in the log.
    # Same run logged by different raiders shares zone, date and boss
    # sequence; the platform also checks participant overlap before merging.
    $head = Get-Content $path -TotalCount 5
    $encounters = Select-String -Path $path -Pattern "ENCOUNTER_START" |
        ForEach-Object { if ($_.Line -match '"([^"]+)"') { $matches[1] } } |
        Select-Object -Unique
    $firstStamp = if ($head[0] -match '^(\d+/\d+)') { $matches[1] } else { "unknown" }
    $raw = "$firstStamp|" + ($encounters -join ",")
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $hash = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($raw))) -replace "-",""
    return @{ id = $hash.Substring(0,16).ToLower(); encounters = @($encounters); firstStamp = $firstStamp }
}

$lastSize = -1; $stableSince = $null; $lastUploadedSize = -1
while ($true) {
    Start-Sleep -Seconds 2
    # WoW Forever writes timestamped logs: WoWCombatLog-MMDDYY_HHMMSS.txt
    $logItem = Get-ChildItem $cfg.wowLogsFolder -Filter "WoWCombatLog*.txt" -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $logItem) { continue }
    $logFile = $logItem.FullName
    $size = $logItem.Length
    if ($size -ne $lastSize) { $lastSize = $size; $stableSince = Get-Date; continue }
    if ($size -le 0 -or $size -eq $lastUploadedSize -or -not $stableSince) { continue }
    if (((Get-Date) - $stableSince).TotalSeconds -lt $cfg.stableSeconds) { continue }

    $fp = Get-RunFingerprint $logFile
    $destDir = Join-Path $cfg.repoPath "data\inbox\$($cfg.accountName)\$($fp.id)"
    $existingMeta = Join-Path $destDir "run.json"
    if (Test-Path $existingMeta) {
        try { $old = Get-Content $existingMeta -Raw | ConvertFrom-Json
              if ($old.logBytes -eq $size) { $lastUploadedSize = $size
                  Write-Host "Run $($fp.id) already uploaded, skipping."; continue } } catch {}
    }
    New-Item -ItemType Directory -Path $destDir -Force | Out-Null
    Copy-Item $logFile (Join-Path $destDir "WoWCombatLog.txt") -Force

    $lootCount = 0
    if ($cfg.savedVariablesPath -and (Test-Path $cfg.savedVariablesPath)) {
        $content = Get-Content $cfg.savedVariablesPath -Raw
        $entries = [regex]::Matches($content, '"(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\|[^"]+)"') |
            ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique
        if ($entries) {
            $rows = @("datetime,zone,player,item_id,item_name,quality")
            foreach ($e in $entries) {
                $p = $e -split "\|"
                $rows += ('"{0}","{1}","{2}",{3},"{4}",{5}' -f $p[0],$p[1],$p[2],$p[3],$p[4],$p[5])
            }
            $rows | Set-Content (Join-Path $destDir "loot.csv") -Encoding UTF8
            $lootCount = $entries.Count
        }
    }

    $meta = @{
        account = $cfg.accountName
        fingerprint = $fp.id
        encounters = $fp.encounters
        uploadedAt = (Get-Date).ToString("yyyy-MM-ddTHH:mm:ss")
        logBytes = $size
        lootEntries = $lootCount
    } | ConvertTo-Json
    $meta | Set-Content (Join-Path $destDir "run.json") -Encoding UTF8

    # Maintain data/manifest.json so the site needs no GitHub API call
    $manifestPath = Join-Path $cfg.repoPath "data\manifest.json"
    $manifest = @{ runs=@(); loot=@() }
    if (Test-Path $manifestPath) { try { $manifest = Get-Content $manifestPath -Raw | ConvertFrom-Json } catch {} }
    $runs = @($manifest.runs | Where-Object { $_.fingerprint -ne $fp.id -or $_.account -ne $cfg.accountName })
    $lootRows = @($manifest.loot)
    if ($entries) { foreach ($e in $entries) { $p=$e -split "\|"
        $lootRows += [pscustomobject]@{dt=$p[0];zone=$p[1];player=$p[2];id=$p[3];name=$p[4];q=$p[5]} } }
    $lootRows = @($lootRows | Sort-Object dt,player,id -Unique)
    $runs += [pscustomobject]@{ account=$cfg.accountName; fingerprint=$fp.id; encounters=$fp.encounters; uploadedAt=(Get-Date).ToString("yyyy-MM-ddTHH:mm:ss"); logBytes=$size; lootEntries=$lootCount; path="data/inbox/$($cfg.accountName)/$($fp.id)/WoWCombatLog.txt" }
    @{ runs=$runs; loot=$lootRows } | ConvertTo-Json -Depth 5 | Set-Content $manifestPath -Encoding UTF8

    Push-Location $cfg.repoPath
    git pull --rebase --quiet
    git add "data/inbox/$($cfg.accountName)/$($fp.id)" "data/manifest.json"
    git commit --quiet -m "run $($fp.id) by $($cfg.accountName)"
    git push --quiet
    $pushOk = ($LASTEXITCODE -eq 0)
    Pop-Location
    $lastUploadedSize = $size
    Write-Host "Run $($fp.id) uploaded by $($cfg.accountName) (push ok: $pushOk, loot entries: $lootCount)"

    if ($cfg.discordWebhookUrl) {
        $bosses = if ($fp.encounters) { $fp.encounters -join ", " } else { "dungeon run" }
        $body = @{ content = "GLM run uploaded by $($cfg.accountName): $bosses | loot entries: $lootCount | run $($fp.id)" } |
            ConvertTo-Json
        try { Invoke-RestMethod -Uri $cfg.discordWebhookUrl -Method Post -Body $body -ContentType "application/json" | Out-Null }
        catch { Write-Host "Discord notify failed: $($_.Exception.Message)" }
    }
}
