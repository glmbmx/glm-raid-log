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
function Write-NoBom($path,$text){ [IO.File]::WriteAllText($path,$text,(New-Object Text.UTF8Encoding($false))) }

function Get-RunFingerprint($path) {
    # Fingerprint from first/last timestamps + encounter names in the log.
    # Same run logged by different raiders shares zone, date and boss
    # sequence; the platform also checks participant overlap before merging.
    $head = Get-Content $path -TotalCount 5
    $encounters = Select-String -Path $path -Pattern "ENCOUNTER_START" |
        ForEach-Object { if ($_.Line -match '"([^"]+)"') { $matches[1] } } |
        Select-Object -Unique
    $firstStamp = if ($head[0] -match '^(\d+/\d+)') { $matches[1] } else { "unknown" }
    $raw = "$($head[0])|" + ($encounters -join ",")
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $hash = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($raw))) -replace "-",""
    return @{ id = $hash.Substring(0,16).ToLower(); encounters = @($encounters); firstStamp = $firstStamp }
}


$lastLootCheck = $null
function Sync-Loot {
    if (-not $cfg.savedVariablesPath -or -not (Test-Path $cfg.savedVariablesPath)) { return }
    $mtime = (Get-Item $cfg.savedVariablesPath).LastWriteTime
    if ($script:lastLootCheck -and $mtime -le $script:lastLootCheck) { return }
    $script:lastLootCheck = $mtime
    $content = Get-Content $cfg.savedVariablesPath -Raw
    $entries = [regex]::Matches($content, '"(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\|[^"]+)"') |
        ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique
    if (-not $entries) { return }
    $manifestPath = Join-Path $cfg.repoPath "data\manifest.json"
    $manifest = @{ runs=@(); loot=@() }
    if (Test-Path $manifestPath) { try { $manifest = Get-Content $manifestPath -Raw | ConvertFrom-Json } catch {} }
    $lootRows = @($manifest.loot)
    $before = $lootRows.Count
    foreach ($e in $entries) { $p = $e -split "\|"
        $lootRows += [pscustomobject]@{dt=$p[0];zone=$p[1];player=$p[2];id=$p[3];name=$p[4];q=$p[5]} }
    $lootRows = @($lootRows | Sort-Object dt,player,id -Unique)
    if ($lootRows.Count -le $before) { return }
    Push-Location $cfg.repoPath
    git checkout -- data/manifest.json 2>$null
    git pull --rebase -X theirs --quiet
    $pulled = @{ runs=@(); loot=@() }
    if (Test-Path $manifestPath) { try { $pulled = Get-Content $manifestPath -Raw | ConvertFrom-Json } catch {} }
    $allLoot = @(@($pulled.loot) + $lootRows | Sort-Object dt,player,id -Unique)
    Write-NoBom $manifestPath (@{ runs=@($pulled.runs); loot=$allLoot } | ConvertTo-Json -Depth 5)
    git add "data/manifest.json"
    git commit --quiet -m "loot sync by $($cfg.accountName)"
    git push --quiet
    Pop-Location
    Write-Host "Loot synced: $($allLoot.Count) entries total."
}

$lastSize = -1; $stableSince = $null; $lastUploadedSize = -1
while ($true) {
    Start-Sleep -Seconds 2
    Sync-Loot
    # WoW Forever writes timestamped logs: WoWCombatLog-MMDDYY_HHMMSS.txt
    $logItem = Get-ChildItem $cfg.wowLogsFolder -Filter "WoWCombatLog*.txt" -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $logItem) { continue }
    $logFile = $logItem.FullName
    $size = $logItem.Length
    if ($size -ne $lastSize) { $lastSize = $size; $stableSince = Get-Date; continue }
    if ($size -le 0 -or $size -eq $lastUploadedSize -or -not $stableSince) { continue }
    if (((Get-Date) - $stableSince).TotalSeconds -lt $cfg.stableSeconds) { continue }

    # WoW appends to the same log file across sessions: upload only the
    # new segment since the last uploaded byte offset, never the whole file.
    $statePath = Join-Path $PSScriptRoot "glm-uploader.state.json"
    $state = @{}
    if (Test-Path $statePath) { try { (Get-Content $statePath -Raw | ConvertFrom-Json).PSObject.Properties | ForEach-Object { $state[$_.Name] = $_.Value } } catch {} }
    $offset = 0
    if ($state.ContainsKey($logItem.Name)) { $offset = [long]$state[$logItem.Name] }
    if ($offset -gt $size) { $offset = 0 }
    if ($size - $offset -lt 10240) { $lastUploadedSize = $size; continue }
    $segmentPath = Join-Path $env:TEMP "glm-segment.txt"
    $fs = [IO.File]::Open($logFile, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try { $fs.Seek($offset, [IO.SeekOrigin]::Begin) | Out-Null
          $out = [IO.File]::Create($segmentPath); $fs.CopyTo($out); $out.Close() } finally { $fs.Close() }
    if (-not (Select-String -Path $segmentPath -Pattern "ENCOUNTER_START" -Quiet)) {
        $state[$logItem.Name] = $size; $state | ConvertTo-Json | Set-Content $statePath -Encoding UTF8
        $lastUploadedSize = $size; continue }
    $zoneName = ""
    $zoneLine = Select-String -Path $segmentPath -Pattern 'ZONE_CHANGE,\d+,"([^"]+)",1' | Select-Object -Last 1
    if ($zoneLine -and $zoneLine.Line -match 'ZONE_CHANGE,\d+,"([^"]+)",1') { $zoneName = $matches[1] }
    $memberGuids = Select-String -Path $segmentPath -Pattern 'COMBATANT_INFO,(Player-[^,]+)' |
        ForEach-Object { if ($_.Line -match 'COMBATANT_INFO,(Player-[^,]+)') { $matches[1] } } | Sort-Object -Unique
    $members = @()
    foreach ($g in $memberGuids) {
        $hit = Select-String -Path $segmentPath -Pattern ([regex]::Escape($g) + ',"([^"]+)-PvP-US"') | Select-Object -First 1
        if ($hit -and $hit.Line -match ([regex]::Escape($g) + ',"([^"]+)-PvP-US"')) { $members += $matches[1] }
    }
    $fp = Get-RunFingerprint $segmentPath
    $destDir = Join-Path $cfg.repoPath "data\inbox\$($cfg.accountName)\$($fp.id)"
    $existingMeta = Join-Path $destDir "run.json"
    if (Test-Path $existingMeta) {
        $state[$logItem.Name] = $size; $state | ConvertTo-Json | Set-Content $statePath -Encoding UTF8
        $lastUploadedSize = $size
        Write-Host "Run $($fp.id) already uploaded, skipping."; continue
    }
    New-Item -ItemType Directory -Path $destDir -Force | Out-Null
    $rawBytes = [IO.File]::ReadAllBytes($segmentPath)
    $ms = New-Object IO.MemoryStream
    $gz = New-Object IO.Compression.GzipStream($ms,[IO.Compression.CompressionMode]::Compress)
    $gz.Write($rawBytes,0,$rawBytes.Length); $gz.Close()
    Write-NoBom (Join-Path $destDir "WoWCombatLog.txt.gz.b64") ([Convert]::ToBase64String($ms.ToArray()))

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
    $runs += [pscustomobject]@{ account=$cfg.accountName; fingerprint=$fp.id; encounters=$fp.encounters; uploadedAt=(Get-Date).ToString("yyyy-MM-ddTHH:mm:ss"); logBytes=$size; lootEntries=$lootCount; zone=$zoneName; members=$members; path="data/inbox/$($cfg.accountName)/$($fp.id)/WoWCombatLog.txt.gz.b64" }
    Push-Location $cfg.repoPath
    git checkout -- data/manifest.json 2>$null
    git pull --rebase -X theirs --quiet
    $pulled = @{ runs=@(); loot=@() }
    if (Test-Path $manifestPath) { try { $pulled = Get-Content $manifestPath -Raw | ConvertFrom-Json } catch {} }
    $mergedRuns = @(@($pulled.runs | Where-Object { $_.fingerprint -ne $fp.id }) + @($runs | Where-Object { $_.fingerprint -eq $fp.id }))
    $mergedLoot = @(@($pulled.loot) + $lootRows | Sort-Object dt,player,id -Unique)
    Write-NoBom $manifestPath (@{ runs=$mergedRuns; loot=$mergedLoot } | ConvertTo-Json -Depth 5)
    git add "data/inbox/$($cfg.accountName)/$($fp.id)" "data/manifest.json"
    git commit --quiet -m "run $($fp.id) by $($cfg.accountName)"
    git push --quiet
    $pushOk = ($LASTEXITCODE -eq 0)
    Pop-Location
    $state[$logItem.Name] = $size; $state | ConvertTo-Json | Set-Content $statePath -Encoding UTF8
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
