# Omni Universal 1-Click Installer
# Run: irm https://raw.githubusercontent.com/s3rvxnt/RobloxOmni/main/install.ps1 | iex

param([string]$Path)

$ErrorActionPreference = 'Stop'

Write-Host ""
Write-Host "  Omni v1.1" -ForegroundColor Cyan
Write-Host "  5-Ring Micro-Kernel. OmniTrace. RemoteExecute IPC. Zero-trust security gate." -ForegroundColor DarkGray
Write-Host ""

$detectedRoots = [System.Collections.Generic.List[string]]::new()

if ($Path -and (Test-Path $Path)) {
    $detectedRoots.Add((Get-Item $Path).FullName)
} else {
    # Universal Invariant: Every Roblox executor places 'autoexec' and 'workspace' as sibling folders in its root.
    $searchRoots = @(
        (Get-Location).Path,
        $env:LOCALAPPDATA,
        $env:APPDATA,
        (Join-Path $env:USERPROFILE 'Desktop'),
        (Join-Path $env:USERPROFILE 'Downloads'),
        (Join-Path $env:USERPROFILE 'Documents')
    )

    foreach ($searchRoot in $searchRoots) {
        if (-not (Test-Path $searchRoot)) { continue }

        $hasWs = Test-Path (Join-Path $searchRoot 'workspace')
        $hasAe = (Test-Path (Join-Path $searchRoot 'autoexec')) -or (Test-Path (Join-Path $searchRoot 'autoexe'))
        if ($hasWs -and $hasAe) {
            $full = (Get-Item $searchRoot).FullName
            if (-not $detectedRoots.Contains($full)) { $detectedRoots.Add($full) }
        }

        Get-ChildItem -Path $searchRoot -Directory -ErrorAction SilentlyContinue | ForEach-Object {
            $subWs = Test-Path (Join-Path $_.FullName 'workspace')
            $subAe = (Test-Path (Join-Path $_.FullName 'autoexec')) -or (Test-Path (Join-Path $_.FullName 'autoexe'))
            if ($subWs -and $subAe) {
                if (-not $detectedRoots.Contains($_.FullName)) {
                    $detectedRoots.Add($_.FullName)
                }
            }
        }
    }
}

if ($detectedRoots.Count -eq 0) {
    Write-Host "[?] No executor directory automatically detected." -ForegroundColor Yellow
    $userPath = Read-Host "    Enter your executor folder path (e.g. C:\Executors\Potassium)"
    if ($userPath -and (Test-Path $userPath)) {
        $detectedRoots.Add((Get-Item $userPath).FullName)
    } else {
        Write-Host "[-] Invalid directory path. Installation aborted." -ForegroundColor Red
        return
    }
}

Write-Host "[+] Discovered $($detectedRoots.Count) executor installation(s):" -ForegroundColor Cyan
foreach ($root in $detectedRoots) {
    $execName = Split-Path $root -Leaf
    Write-Host "    -> $execName ($root)" -ForegroundColor DarkGray
}
Write-Host ""

$components = [ordered]@{
    "Bootloader" = @{
        LocalPath = "Bootloader.lua"
        RemoteUrl = "https://raw.githubusercontent.com/s3rvxnt/RobloxOmni/main/Bootloader.lua"
    }
    "OmniTrace" = @{
        LocalPath = "prekernel\OmniTrace.lua"
        RemoteUrl = "https://raw.githubusercontent.com/s3rvxnt/RobloxOmni/main/prekernel/OmniTrace.lua"
    }
    "KernelTaskManager" = @{
        LocalPath = "kernel\KernelTaskManager.lua"
        RemoteUrl = "https://raw.githubusercontent.com/s3rvxnt/RobloxOmni/main/kernel/KernelTaskManager.lua"
    }
    "KernelPacketLogger" = @{
        LocalPath = "kernel\KernelPacketLogger.lua"
        RemoteUrl = "https://raw.githubusercontent.com/s3rvxnt/RobloxOmni/main/kernel/KernelPacketLogger.lua"
    }
    "RemoteExecute" = @{
        LocalPath = "preinit\RemoteExecute.lua"
        RemoteUrl = "https://raw.githubusercontent.com/s3rvxnt/RobloxOmni/main/preinit/RemoteExecute.lua"
    }
    "OmniEnhancementSuite" = @{
        LocalPath = "gameloaded\OmniEnhancementSuite.lua"
        RemoteUrl = "https://raw.githubusercontent.com/s3rvxnt/RobloxOmni/main/gameloaded/OmniEnhancementSuite.lua"
    }
    "OmniLoadstringManager" = @{
        LocalPath = "gameloaded\OmniLoadstringManager.lua"
        RemoteUrl = "https://raw.githubusercontent.com/s3rvxnt/RobloxOmni/main/gameloaded/OmniLoadstringManager.lua"
    }
    "manifest" = @{
        LocalPath = "manifest.json"
        RemoteUrl = "https://raw.githubusercontent.com/s3rvxnt/RobloxOmni/main/manifest.json"
    }
}

$contents = @{}
$timestamp = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()

foreach ($comp in $components.Keys) {
    $info = $components[$comp]
    $localFile = if ($PSScriptRoot) { Join-Path $PSScriptRoot $info.LocalPath } else { $null }
    if ($localFile -and (Test-Path $localFile)) {
        Write-Host "[+] Using local $($info.LocalPath)..." -ForegroundColor Cyan
        $contents[$comp] = [IO.File]::ReadAllText($localFile, [Text.Encoding]::UTF8)
    } else {
        Write-Host "[+] Fetching latest $($info.LocalPath) from GitHub..." -ForegroundColor Cyan
        $contents[$comp] = (Invoke-RestMethod -Uri "$($info.RemoteUrl)?v=$timestamp")
    }
}

$excludeList = @("Bootloader.lua", "CustomAutoExec.lua", "OmniBootloader.lua", "que_on_teleport.lua")

foreach ($root in $detectedRoots) {
    $execName = Split-Path $root -Leaf
    $autoexecDir = if (Test-Path (Join-Path $root "autoexe")) { Join-Path $root "autoexe" } else { Join-Path $root "autoexec" }
    $workspaceDir = Join-Path $root "workspace"
    $targetPrekernel = Join-Path $workspaceDir "autoexec\prekernel"
    $targetKernel = Join-Path $workspaceDir "autoexec\kernel"
    $targetPreinit = Join-Path $workspaceDir "autoexec\preinit"
    $targetGameloaded = Join-Path $workspaceDir "autoexec\gameloaded"

    foreach ($dir in @($autoexecDir, $workspaceDir, $targetPrekernel, $targetKernel, $targetPreinit, $targetGameloaded)) {
        if (-not (Test-Path $dir)) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }
    }

    $legacyFiles = Get-ChildItem -Path $autoexecDir -File -ErrorAction SilentlyContinue | Where-Object {
        $excludeList -notcontains $_.Name -and ($_.Extension -in @(".lua", ".luau", ".txt"))
    }

    $migratedCount = 0
    $skippedCount = 0
    if ($legacyFiles) {
        $backupTimestamp = (Get-Date -Format 'yyyyMMdd_HHmmss')
        $backupDir = Join-Path $autoexecDir ("_legacy_backup_" + $backupTimestamp)
        if (-not (Test-Path $backupDir)) {
            New-Item -ItemType Directory -Path $backupDir -Force | Out-Null
        }
        Write-Host "     [i] Backing up $($legacyFiles.Count) legacy script(s) to $(Split-Path -Leaf $backupDir)..." -ForegroundColor Cyan
        foreach ($file in $legacyFiles) {
            Copy-Item -Path $file.FullName -Destination (Join-Path $backupDir $file.Name) -Force
            $dest = Join-Path $targetPreinit $file.Name
            if (Test-Path $dest) {
                Write-Host "     [!] Collision: '$($file.Name)' already exists in preinit/ -- preserved original, kept in backup" -ForegroundColor Yellow
                $skippedCount++
            } else {
                Move-Item -Path $file.FullName -Destination $dest
                $migratedCount++
            }
        }
    }

    $utf8NoBom = [Text.UTF8Encoding]::new($false)

    [IO.File]::WriteAllText((Join-Path $autoexecDir "Bootloader.lua"), $contents["Bootloader"], $utf8NoBom)
    [IO.File]::WriteAllText((Join-Path $targetPrekernel "OmniTrace.lua"), $contents["OmniTrace"], $utf8NoBom)
    [IO.File]::WriteAllText((Join-Path $targetKernel "KernelTaskManager.lua"), $contents["KernelTaskManager"], $utf8NoBom)
    [IO.File]::WriteAllText((Join-Path $targetKernel "KernelPacketLogger.lua"), $contents["KernelPacketLogger"], $utf8NoBom)

    # Deploy RemoteExecute (update existing .txt if user had legacy .txt, otherwise write .lua so no duplicate runs)
    $existingRemTxt = Join-Path $targetPreinit "RemoteExecute.txt"
    if (Test-Path $existingRemTxt) {
        [IO.File]::WriteAllText($existingRemTxt, $contents["RemoteExecute"], $utf8NoBom)
        $remRelPath = "autoexec/preinit/RemoteExecute.txt"
    } else {
        [IO.File]::WriteAllText((Join-Path $targetPreinit "RemoteExecute.lua"), $contents["RemoteExecute"], $utf8NoBom)
        $remRelPath = "autoexec/preinit/RemoteExecute.lua"
    }

    [IO.File]::WriteAllText((Join-Path $targetGameloaded "OmniEnhancementSuite.lua"), $contents["OmniEnhancementSuite"], $utf8NoBom)
    [IO.File]::WriteAllText((Join-Path $targetGameloaded "OmniLoadstringManager.lua"), $contents["OmniLoadstringManager"], $utf8NoBom)

    if ($contents["manifest"]) {
        [IO.File]::WriteAllText((Join-Path $workspaceDir "manifest.json"), $contents["manifest"], $utf8NoBom)
        [IO.File]::WriteAllText((Join-Path (Join-Path $workspaceDir "autoexec") "manifest.json"), $contents["manifest"], $utf8NoBom)
    }

    [IO.File]::WriteAllText((Join-Path $workspaceDir "Omni_Autoexec.marker"), [string]$timestamp, $utf8NoBom)
    [IO.File]::WriteAllText((Join-Path $workspaceDir "Omni_Installed.marker"), [string]$timestamp, $utf8NoBom)
    [IO.File]::WriteAllText((Join-Path $workspaceDir "Omni_KernelInitialized.marker"), [string]$timestamp, $utf8NoBom)

    $ledgerDest = Join-Path $workspaceDir "Omni_Ledger.json"
    $autoUpdatePref = $false
    if (Test-Path $ledgerDest) {
        try {
            $existingLedger = Get-Content -Path $ledgerDest -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($null -ne $existingLedger.auto_update) {
                $autoUpdatePref = [bool]$existingLedger.auto_update
            }
        } catch {}
    }

    $manifestHashes = @{}
    if ($contents["manifest"]) {
        try {
            $parsedManifest = $contents["manifest"] | ConvertFrom-Json
            if ($parsedManifest.stages) {
                foreach ($st in $parsedManifest.stages) {
                    if ($st.name -and $st.sha256) {
                        $manifestHashes[$st.name] = [string]$st.sha256
                    }
                }
            }
        } catch {}
    }

    $ledgerObj = [PSCustomObject]@{
        version = "1.1.0"
        auto_update = $autoUpdatePref
        components = [PSCustomObject]@{
            OmniTrace = [PSCustomObject]@{
                installed = $true
                lastSeenVersion = "1.1.0"
                path = "autoexec/prekernel/OmniTrace.lua"
                sha256 = $(if ($manifestHashes["OmniTrace"]) { $manifestHashes["OmniTrace"] } else { "" })
                updatedAt = [int]$timestamp
            }
            KernelTaskManager = [PSCustomObject]@{
                installed = $true
                lastSeenVersion = "1.1.0"
                path = "autoexec/kernel/KernelTaskManager.lua"
                sha256 = $(if ($manifestHashes["KernelTaskManager"]) { $manifestHashes["KernelTaskManager"] } else { "" })
                updatedAt = [int]$timestamp
            }
            KernelPacketLogger = [PSCustomObject]@{
                installed = $true
                lastSeenVersion = "1.1.0"
                path = "autoexec/kernel/KernelPacketLogger.lua"
                sha256 = $(if ($manifestHashes["KernelPacketLogger"]) { $manifestHashes["KernelPacketLogger"] } else { "" })
                updatedAt = [int]$timestamp
            }
            RemoteExecute = [PSCustomObject]@{
                installed = $true
                lastSeenVersion = "1.1.0"
                path = $remRelPath
                sha256 = $(if ($manifestHashes["RemoteExecute"]) { $manifestHashes["RemoteExecute"] } else { "" })
                updatedAt = [int]$timestamp
            }
            OmniEnhancementSuite = [PSCustomObject]@{
                installed = $true
                lastSeenVersion = "1.1.0"
                path = "autoexec/gameloaded/OmniEnhancementSuite.lua"
                sha256 = $(if ($manifestHashes["OmniEnhancementSuite"]) { $manifestHashes["OmniEnhancementSuite"] } else { "" })
                updatedAt = [int]$timestamp
            }
            OmniLoadstringManager = [PSCustomObject]@{
                installed = $true
                lastSeenVersion = "1.1.0"
                path = "autoexec/gameloaded/OmniLoadstringManager.lua"
                sha256 = $(if ($manifestHashes["OmniLoadstringManager"]) { $manifestHashes["OmniLoadstringManager"] } else { "" })
                updatedAt = [int]$timestamp
            }
        }
    }
    $ledgerJson = $ledgerObj | ConvertTo-Json -Depth 4
    [IO.File]::WriteAllText($ledgerDest, $ledgerJson, $utf8NoBom)

    Write-Host "[OK] $execName" -ForegroundColor Green
    if ($migratedCount -gt 0) {
        Write-Host "     -> Safely migrated $migratedCount script(s) to workspace/autoexec/preinit/" -ForegroundColor Yellow
    }
    if ($skippedCount -gt 0) {
        Write-Host "     -> Skipped $skippedCount colliding file(s) to prevent overwriting" -ForegroundColor DarkYellow
    }
    Write-Host "     -> Deployed Bootloader.lua, OmniTrace (PreKernel), KernelTaskManager, KernelPacketLogger, RemoteExecute, OmniEnhancementSuite & OmniLoadstringManager" -ForegroundColor Gray
    Write-Host "     -> Deployed manifest.json and initialized Omni_Ledger.json (v1.1.0)" -ForegroundColor Gray
}

Write-Host ""
Write-Host "All set. Launch Roblox to start (use scripts/roblox_client.py --status for live CLI/agent IPC)." -ForegroundColor Green
Write-Host ""
