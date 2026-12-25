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

# --- Single instance + self-restart on update ---------------------------
# A running PowerShell keeps the code it started with in memory, so an
# uploader started before an update keeps uploading with the old logic
# even after setup pulls new code, and two instances race on the shared
# state file / repo. Kill any older instance at startup, and restart
# self when this script file changes on disk.
$script:ScriptPath = if ($PSCommandPath) { $PSCommandPath } else { Join-Path $PSScriptRoot "GLM-AutoUploader.ps1" }
$script:ScriptMtimeAtStart = $null
try { $script:ScriptMtimeAtStart = (Get-Item $script:ScriptPath).LastWriteTime } catch { }
$script:LastSelfCheck = Get-Date

function Stop-OtherUploaders {
    try {
        $others = Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='pwsh.exe'" |
            Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -and $_.CommandLine -like "*GLM-AutoUploader.ps1*" }
        foreach ($proc in @($others)) {
            Write-Host "Stopping older uploader process $($proc.ProcessId) (single instance)."
            Stop-Process -Id $proc.ProcessId -Force -ErrorAction SilentlyContinue
        }
    } catch {
        Write-Host "Single-instance check failed (continuing): $($_.Exception.Message)"
    }
}

function Test-ScriptUpdated {
    # Throttled to ~30s. Only restarts when the file is newer than it was
    # at startup, so the fresh process (which records the new mtime)
    # does not restart again - no restart loop.
    if (((Get-Date) - $script:LastSelfCheck).TotalSeconds -lt 30) { return }
    $script:LastSelfCheck = Get-Date
    if (-not $script:ScriptMtimeAtStart) { return }
    try {
        $mtime = (Get-Item $script:ScriptPath).LastWriteTime
        if ($mtime -gt $script:ScriptMtimeAtStart) {
            Write-Host "Uploader script updated on disk ($mtime) - restarting into the new version..."
            $started = Start-Process powershell.exe -WindowStyle Minimized -PassThru -ArgumentList @(
                "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "`"$($script:ScriptPath)`"")
            if ($started) { exit 0 }
            Write-Host "Restart failed to start a new process; staying on current version."
            $script:ScriptMtimeAtStart = $mtime
        }
    } catch {
        Write-Host "Self-update check failed (continuing): $($_.Exception.Message)"
    }
}

Write-Host "GLM Auto-Uploader v1.3 (ENCOUNTER_END boundary)"
Stop-OtherUploaders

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


function Split-Segment($path) {
    # Split a log segment into one block per contiguous instance visit.
    # Boundaries: ZONE_CHANGE into a different instance, ZONE_CHANGE out
    # to a non-instance zone, or ENCOUNTER_START whose instance id differs
    # from the current block. Same-instance zone changes (portals, corpse
    # runs inside) do not split.
    $lines = [IO.File]::ReadAllLines($path)
    $blocks = @(); $start = 0; $curId = $null; $curZone = ""; $curEnc = 0
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        if ($line -match 'ZONE_CHANGE,(\d+),"([^"]+)",(\d+)') {
            $zid = [int]$matches[1]; $zname = $matches[2]; $isInst = ($matches[3] -eq "1")
            if ($isInst -and $zid -ne 0) {
                if ($null -ne $curId -and $zid -ne $curId -and $curEnc -gt 0) {
                    $blocks += @{ start=$start; end=$i-1; id=$curId; zone=$curZone }
                    $start = $i; $curEnc = 0
                }
                if ($null -eq $curId -or $zid -ne $curId) { $curId = $zid; $curZone = $zname }
            } elseif ($null -ne $curId -and $curEnc -gt 0) {
                $blocks += @{ start=$start; end=$i-1; id=$curId; zone=$curZone }
                $start = $i; $curId = $null; $curZone = ""; $curEnc = 0
            }
        } elseif ($line -match 'ENCOUNTER_START,\d+,"([^"]+)",\d+,\d+,(\d+)') {
            $eid = [int]$matches[2]
            if ($null -ne $curId -and $eid -ne $curId -and $curEnc -gt 0) {
                $blocks += @{ start=$start; end=$i-1; id=$curId; zone=$curZone }
                $start = $i; $curEnc = 0; $curId = $eid; $curZone = ""
            }
            if ($null -eq $curId) { $curId = $eid }
            $curEnc++
        }
    }
    if ($lines.Count -gt 0) { $blocks += @{ start=$start; end=$lines.Count-1; id=$curId; zone=$curZone } }
    $known = @{ 229="Blackrock Spire"; 289="Scholomance"; 329="Stratholme"; 429="Dire Maul" }
    $out = @()
    foreach ($b in $blocks) {
        if ($b.end -lt $b.start) { continue }
        $sub = $lines[$b.start..$b.end]
        $text = ($sub -join "`n") + "`n"
        if ($text.Length -lt 10240) { continue }
        if ($text -notmatch 'ENCOUNTER_START') { continue }
        $zone = $b.zone
        if ($b.id -and $known.ContainsKey([int]$b.id)) { $zone = $known[[int]$b.id] }
        if ([int]$b.id -eq 229 -and $text -match 'Lord Valthalak|Warchief Rend Blackhand') { $zone = "Upper Blackrock Spire" }
        $out += @{ text=$text; zone=$zone; id=$b.id }
    }
    return $out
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
    Test-ScriptUpdated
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
        # No encounter start: trash/city lines. With the ENCOUNTER_END
        # boundary rule below, fight data always stays attached to its
        # ENCOUNTER_START, so a no-start segment is genuinely
        # non-encounter and the offset can advance past it.
        $state[$logItem.Name] = $size; $state | ConvertTo-Json | Set-Content $statePath -Encoding UTF8
        $lastUploadedSize = $size; continue }
    # Truncation guard: WoW flushes the log in chunks, so the file can
    # look stable right at pull start (ENCOUNTER_START + COMBATANT_INFO
    # only). Uploading that and advancing the offset orphans the rest
    # of the fight, which then arrives with no ENCOUNTER_START and is
    # discarded. Only consume through the last complete ENCOUNTER_END;
    # anything after it (an open encounter) stays for the next cycle.
    $segBytes = [IO.File]::ReadAllBytes($segmentPath)
    $segText = [Text.Encoding]::UTF8.GetString($segBytes)
    $consumed = 0; $pos = 0
    foreach ($m in [regex]::Matches($segText, "(?m)^.*(?:\r\n|\n|$)")) {
        if ($m.Length -eq 0) { continue }
        $pos += [Text.Encoding]::UTF8.GetByteCount($m.Value)
        if ($m.Value -match "ENCOUNTER_END") { $consumed = $pos }
    }
    if ($consumed -eq 0) {
        # Open encounter, no complete pull yet: upload nothing, do not
        # advance the offset. Mark this size seen so we only recheck
        # once the file grows again.
        $lastUploadedSize = $size; continue }
    if ($consumed -lt $segBytes.Length) {
        [IO.File]::WriteAllBytes($segmentPath, [byte[]]($segBytes[0..($consumed - 1)]))
    }
    $newOffset = $offset + $consumed
    $blocks = @(Split-Segment $segmentPath)
    if ($blocks.Count -eq 0) {
        $state[$logItem.Name] = $newOffset; $state | ConvertTo-Json | Set-Content $statePath -Encoding UTF8
        $lastUploadedSize = $size; continue }
    # Loot entries (shared across sub-runs; manifest dedupes)
    $entries = $null; $lootCount = 0
    if ($cfg.savedVariablesPath -and (Test-Path $cfg.savedVariablesPath)) {
        $content = Get-Content $cfg.savedVariablesPath -Raw
        $entries = [regex]::Matches($content, '"(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\|[^"]+)"') |
            ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique
        if ($entries) { $lootCount = @($entries).Count }
    }
    $newRuns = @(); $uploadedIds = @(); $allEncounters = @()
    foreach ($block in $blocks) {
        $subPath = Join-Path $env:TEMP "glm-subsegment.txt"
        Write-NoBom $subPath $block.text
        $memberGuids = [regex]::Matches($block.text, 'COMBATANT_INFO,(Player-[^,]+)') |
            ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique
        $members = @()
        foreach ($g in $memberGuids) {
            $m = [regex]::Match($block.text, [regex]::Escape($g) + ',"([^"]+)-PvP-US"')
            if ($m.Success) { $members += $m.Groups[1].Value }
        }
        $fp = Get-RunFingerprint $subPath
        $allEncounters += $fp.encounters
        $destDir = Join-Path $cfg.repoPath "data\inbox\$($cfg.accountName)\$($fp.id)"
        if (Test-Path (Join-Path $destDir "run.json")) {
            Write-Host "Run $($fp.id) ($($block.zone)) already uploaded, skipping."; continue }
        New-Item -ItemType Directory -Path $destDir -Force | Out-Null
        $rawBytes = [Text.Encoding]::UTF8.GetBytes($block.text)
        $ms = New-Object IO.MemoryStream
        $gz = New-Object IO.Compression.GzipStream($ms,[IO.Compression.CompressionMode]::Compress)
        $gz.Write($rawBytes,0,$rawBytes.Length); $gz.Close()
        Write-NoBom (Join-Path $destDir "WoWCombatLog.txt.gz.b64") ([Convert]::ToBase64String($ms.ToArray()))
        $meta = @{
            account = $cfg.accountName; fingerprint = $fp.id; encounters = $fp.encounters
            uploadedAt = (Get-Date).ToString("yyyy-MM-ddTHH:mm:ss"); logBytes = $rawBytes.Length
            lootEntries = $lootCount; zone = $block.zone; members = $members
            path = "data/inbox/$($cfg.accountName)/$($fp.id)/WoWCombatLog.txt.gz.b64"
        }
        Write-NoBom (Join-Path $destDir "run.json") ($meta | ConvertTo-Json -Depth 5)
        $newRuns += [pscustomobject]$meta; $uploadedIds += $fp.id
    }
    if ($newRuns.Count -eq 0) {
        $state[$logItem.Name] = $newOffset; $state | ConvertTo-Json | Set-Content $statePath -Encoding UTF8
        $lastUploadedSize = $size; continue }
    $manifestPath = Join-Path $cfg.repoPath "data\manifest.json"
    Push-Location $cfg.repoPath
    git checkout -- data/manifest.json 2>$null
    git pull --rebase -X theirs --quiet
    $pulled = @{ runs=@(); loot=@() }
    if (Test-Path $manifestPath) { try { $pulled = Get-Content $manifestPath -Raw | ConvertFrom-Json } catch {} }
    $mergedRuns = @(@($pulled.runs | Where-Object { $uploadedIds -notcontains $_.fingerprint }) + $newRuns)
    $lootRows = @($pulled.loot)
    if ($entries) { foreach ($e in $entries) { $p=$e -split "\|"
        $lootRows += [pscustomobject]@{dt=$p[0];zone=$p[1];player=$p[2];id=$p[3];name=$p[4];q=$p[5]} } }
    $lootRows = @($lootRows | Sort-Object dt,player,id -Unique)
    Write-NoBom $manifestPath (@{ runs=$mergedRuns; loot=$lootRows } | ConvertTo-Json -Depth 5)
    foreach ($id in $uploadedIds) { git add "data/inbox/$($cfg.accountName)/$id" }
    git add "data/manifest.json"
    git commit --quiet -m "runs $($uploadedIds -join ',') by $($cfg.accountName)"
    git push --quiet
    $pushOk = ($LASTEXITCODE -eq 0)
    Pop-Location
    $state[$logItem.Name] = $newOffset; $state | ConvertTo-Json | Set-Content $statePath -Encoding UTF8
    $lastUploadedSize = $size
    Write-Host "Uploaded $($newRuns.Count) run(s): $($uploadedIds -join ', ') (push ok: $pushOk, loot entries: $lootCount)"
    $fp = @{ id = ($uploadedIds -join ","); encounters = $allEncounters }

    if ($cfg.discordWebhookUrl) {
        $bosses = if ($fp.encounters) { $fp.encounters -join ", " } else { "dungeon run" }
        $body = @{ content = "GLM run uploaded by $($cfg.accountName): $bosses | loot entries: $lootCount | run $($fp.id)" } |
            ConvertTo-Json
        try { Invoke-RestMethod -Uri $cfg.discordWebhookUrl -Method Post -Body $body -ContentType "application/json" | Out-Null }
        catch { Write-Host "Discord notify failed: $($_.Exception.Message)" }
    }
}
