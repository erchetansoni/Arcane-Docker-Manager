<#
.SYNOPSIS
    Arcane & Traefik Air-Gapped Bundler & Remote SSH Deployer (PowerShell)
.DESCRIPTION
    Pulls required Docker images, packages configs, certificates, and optional data,
    transfers via SSH/SCP to an air-gapped server, and optionally runs deploy_on_server.sh.
    Supports -ImagesOnly to upload and load Docker images without modifying configs/containers.
.EXAMPLE
    .\airgap-deploy\bundle_and_push.ps1 -Target "ubuntu@192.168.1.100" -AutoRun
    .\airgap-deploy\bundle_and_push.ps1 -ImagesOnly -Target "ubuntu@192.168.1.100" -AutoRun
    .\airgap-deploy\bundle_and_push.ps1 -BundleOnly
#>

[CmdletBinding()]
param (
    [Parameter(Mandatory = $false)]
    [string]$Target = "ubuntu@192.168.1.100",

    [Parameter(Mandatory = $false)]
    [int]$Port = 22,

    [Parameter(Mandatory = $false)]
    [string]$IdentityFile = "",

    [Parameter(Mandatory = $false)]
    [string]$Dest = "/opt/arcane-docker-manager",

    [Parameter(Mandatory = $false)]
    [switch]$AutoRun = $false,

    [Parameter(Mandatory = $false)]
    [switch]$BundleOnly = $false,

    [Parameter(Mandatory = $false)]
    [switch]$ImagesOnly = $false,

    [Parameter(Mandatory = $false)]
    [switch]$CodeOnly = $false,

    [Parameter(Mandatory = $false)]
    [switch]$ExcludeData = $false,

    [Parameter(Mandatory = $false)]
    [string[]]$ExtraImages = @(),

    [Parameter(Mandatory = $false)]
    [string]$OutputBundle = "arcane-airgap-bundle.tar.gz"
)

# ==============================================================================
# ALL SCRIPT-LEVEL VARIABLES DEFINED AT THE TOP WITH DEFAULT VALUES
# ==============================================================================

$ErrorActionPreference = "Stop"

# --- Compose & Archive Filenames ---
$ComposeFile      = "compose.yaml"
$EnvFile          = ".env"
$EnvExampleFile   = ".env.example"
$ImageArchiveName = "docker-images.tar.gz"
$DeployScriptName = "deploy_on_server.sh"

# --- Project Directories ---
$TraefikDir       = "traefik"
$ProjectsDir      = "projects"
$BackupsDir       = "arcane-backups"
$DataDir          = "arcane-data"

# --- Image Definitions ---
$FallbackImages   = @("ghcr.io/getarcaneapp/manager:v3.3.1", "docker.io/traefik:v3.8.1")
$Images           = @()

# --- Runtime Paths & Buffers ---
$ScriptDir        = $PSScriptRoot
$ProjectRoot      = Split-Path -Parent $ScriptDir
$DeployScriptPath = Join-Path $ScriptDir $DeployScriptName
$OutputBundlePath = Join-Path $ScriptDir $OutputBundle
$TempDir          = ""
$StagingDir       = ""
$ImagesTar        = ""
$SshArgs          = @()
$ScpArgs          = @()

# ==============================================================================
# HELPER FUNCTIONS
# ==============================================================================

function Write-Info    { param([string]$msg) Write-Host "[INFO] $msg" -ForegroundColor Blue }
function Write-Success { param([string]$msg) Write-Host "[SUCCESS] $msg" -ForegroundColor Green }
function Write-Warn    { param([string]$msg) Write-Host "[WARNING] $msg" -ForegroundColor Yellow }
function Write-Err     { param([string]$msg) Write-Host "[ERROR] $msg" -ForegroundColor Red }

function Get-ComposeImages {
    param([string]$ComposePath, [string]$EnvPath)
    if (-not (Test-Path -LiteralPath $ComposePath)) { return @() }
    $cmdArgs = @("compose", "-f", $ComposePath)
    if ($EnvPath -and (Test-Path -LiteralPath $EnvPath)) {
        $cmdArgs += @("--env-file", $EnvPath)
    }
    $cmdArgs += @("config", "--images")
    $out = & docker @cmdArgs 2>$null
    if ($LASTEXITCODE -eq 0 -and $out) {
        return @($out | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    }
    return @(Get-Content -LiteralPath $ComposePath | ForEach-Object {
        if ($_ -match '^\s*image:\s*([^\s#]+)') { $matches[1].Trim('"').Trim("'") }
    })
}

function Convert-TreeToLF {
    param([string]$RootPath)
    $exts = @("*.sh", "*.yaml", "*.yml", "*.conf", "*.json")
    Get-ChildItem -Path $RootPath -Recurse -File | Where-Object {
        $name = $_.Name
        ($exts | Where-Object { $name -like $_ }) -or ($name -like ".env*")
    } | ForEach-Object {
        $txt = [System.IO.File]::ReadAllText($_.FullName)
        if ($txt.Contains("`r`n")) {
            [System.IO.File]::WriteAllText($_.FullName, $txt.Replace("`r`n", "`n"), (New-Object System.Text.UTF8Encoding $false))
        }
    }
}

# ==============================================================================
# MAIN LOGIC
# ==============================================================================

Push-Location $ProjectRoot
try {
    Write-Host "==========================================================" -ForegroundColor Cyan
    Write-Host "    Arcane & Traefik - Air-Gap Packager & Deployer        " -ForegroundColor Cyan
    Write-Host "==========================================================" -ForegroundColor Cyan

    if ($ImagesOnly -and $CodeOnly) {
        Write-Err "Cannot use -ImagesOnly and -CodeOnly together."
        exit 1
    }

    # Interactive mode if -Target not explicitly provided and not -BundleOnly
    $TargetExplicit = $PSBoundParameters.ContainsKey("Target")
    if (-not $BundleOnly -and -not $TargetExplicit) {
        Write-Host "`nInteractive Mode (press Enter to accept defaults):`n" -ForegroundColor Yellow
        $inTarget = Read-Host "Target SSH host [Default: $Target]"
        if (-not [string]::IsNullOrWhiteSpace($inTarget)) { $Target = $inTarget }

        $inPort = Read-Host "SSH Port [Default: $Port]"
        if (-not [string]::IsNullOrWhiteSpace($inPort)) { $Port = [int]$inPort }

        $inKey = Read-Host "SSH Identity file (Default: system default)"
        if (-not [string]::IsNullOrWhiteSpace($inKey)) { $IdentityFile = $inKey }

        $inDest = Read-Host "Remote destination directory [Default: $Dest]"
        if (-not [string]::IsNullOrWhiteSpace($inDest)) { $Dest = $inDest }

        $inPkgMode = Read-Host "Package mode: [1] Full (images+code)  [2] Images ONLY  [3] Code/configs ONLY (Default: 1)"
        if ($inPkgMode -eq "2") { $ImagesOnly = $true; $CodeOnly = $false }
        elseif ($inPkgMode -eq "3") { $CodeOnly = $true; $ImagesOnly = $false }

        $inRun = Read-Host "Automatically run $DeployScriptName on remote server? [y/N] (Default: n)"
        if ($inRun -match "^[Yy]") { $AutoRun = $true }
    }

    if ($CodeOnly -and -not $PSBoundParameters.ContainsKey("OutputBundle")) {
        $OutputBundle = "arcane-code-bundle.tar.gz"
        $OutputBundlePath = Join-Path $ScriptDir $OutputBundle
    }

    # Pre-flight checks
    Write-Info "Checking local tools..."
    if (-not $CodeOnly -and -not (Get-Command docker -ErrorAction SilentlyContinue)) {
        Write-Err "Docker is required to pull and package images, but was not found."
        exit 1
    }
    if (-not $BundleOnly) {
        if (-not (Get-Command ssh -ErrorAction SilentlyContinue)) { Write-Err "SSH client not found."; exit 1 }
        if (-not (Get-Command scp -ErrorAction SilentlyContinue)) { Write-Err "SCP client not found."; exit 1 }
    }
    if (-not $ImagesOnly -and -not (Test-Path -LiteralPath $DeployScriptPath)) {
        Write-Err "$DeployScriptName missing from $ScriptDir."
        exit 1
    }

    # Staging
    $TempDir = [System.IO.Path]::Combine([System.IO.Path]::GetTempPath(), "arcane_bundle_" + [System.Guid]::NewGuid().ToString().Substring(0, 8))
    $StagingDir = Join-Path $TempDir "staging"
    New-Item -ItemType Directory -Path $StagingDir -Force | Out-Null

    if ($CodeOnly) {
        Write-Info "Code-Only mode enabled: skipping Docker image pull/save."
    } else {
        Write-Info "Discovering Docker images required by the project..."
        $Images = Get-ComposeImages -ComposePath $ComposeFile -EnvPath $EnvFile
        if ($Images.Count -eq 0) { $Images = $FallbackImages }
        if ($ExtraImages.Count -gt 0) { $Images += $ExtraImages }
        $Images = @($Images | Select-Object -Unique)

        Write-Info "Images to package ($($Images.Count)):"
        foreach ($img in $Images) { Write-Host "  - $img" -ForegroundColor Cyan }

        Write-Info "Pulling Docker images from registry..."
        foreach ($img in $Images) {
            Write-Info "Pulling $img..."
            & docker pull $img
            if ($LASTEXITCODE -ne 0) { Write-Err "Failed to pull $img"; exit 1 }
        }
        Write-Success "All Docker images verified locally."

        Write-Info "Saving Docker images..."
        $ImagesTar = Join-Path $TempDir "docker-images.tar"
        & docker save $Images -o $ImagesTar
        if ($LASTEXITCODE -ne 0) { Write-Err "Failed to save Docker images."; exit 1 }

        $ImagesArchiveTarget = if ($ImagesOnly) { Join-Path $ScriptDir $ImageArchiveName } else { Join-Path $StagingDir $ImageArchiveName }
        Write-Info "Compressing Docker images to $ImagesArchiveTarget..."
        if (Test-Path $ImagesArchiveTarget) { Remove-Item $ImagesArchiveTarget -Force }
        & tar -czf $ImagesArchiveTarget -C $TempDir "docker-images.tar"
        Remove-Item $ImagesTar -Force
        Write-Success "Docker images saved and compressed."

        if ($ImagesOnly) {
            if ($BundleOnly) {
                Write-Host "`nDocker images archive ready: $ImagesArchiveTarget" -ForegroundColor Green
                Write-Host "Load on target server with: gzip -dc $ImageArchiveName | sudo docker load" -ForegroundColor Cyan
                return
            }

            $SshArgs = @("-p", $Port, "-o", "StrictHostKeyChecking=accept-new")
            $ScpArgs = @("-P", $Port, "-o", "StrictHostKeyChecking=accept-new")
            if (-not [string]::IsNullOrWhiteSpace($IdentityFile)) {
                $SshArgs += @("-i", $IdentityFile)
                $ScpArgs += @("-i", $IdentityFile)
            }

            Write-Info "Testing SSH connection to $Target..."
            & ssh $SshArgs $Target "echo 'SSH connection verified'"
            if ($LASTEXITCODE -ne 0) { Write-Err "Could not connect to $Target via SSH."; exit 1 }

            Write-Info "Creating remote directory '$Dest'..."
            & ssh $SshArgs $Target "sudo mkdir -p '$Dest' && sudo chown -R `$(whoami) '$Dest' 2>/dev/null || mkdir -p '$Dest'"

            Write-Info "Uploading $ImageArchiveName via SCP..."
            & scp $ScpArgs $ImagesArchiveTarget "${Target}:${Dest}/${ImageArchiveName}"
            if ($LASTEXITCODE -ne 0) { Write-Err "SCP upload failed."; exit 1 }
            if (Test-Path -LiteralPath $DeployScriptPath) {
                & scp $ScpArgs $DeployScriptPath "${Target}:${Dest}/${DeployScriptName}"
            }
            Write-Success "Images archive uploaded to ${Target}:${Dest}/${ImageArchiveName}."

            if ($AutoRun) {
                Write-Info "Loading Docker images on remote server (images only)..."
                & ssh -t $SshArgs $Target "cd '$Dest' && chmod +x $DeployScriptName 2>/dev/null || true; if [ -f '$DeployScriptName' ]; then (sudo ./$DeployScriptName --images-only || ./$DeployScriptName --images-only); else gzip -dc '$ImageArchiveName' | sudo docker load || gzip -dc '$ImageArchiveName' | docker load; fi"
            } else {
                Write-Host "`nTo load images on the remote server:" -ForegroundColor Green
                Write-Host "  ssh -p $Port $Target `"cd $Dest && gzip -dc $ImageArchiveName | sudo docker load`"" -ForegroundColor Cyan
            }
            return
        }
    }

    Write-Info "Copying project files..."
    if (Test-Path $ComposeFile)    { Copy-Item $ComposeFile $StagingDir -Force }
    if (Test-Path $EnvFile)        { Copy-Item $EnvFile $StagingDir -Force }
    if (Test-Path $EnvExampleFile) { Copy-Item $EnvExampleFile $StagingDir -Force }
    if (Test-Path $TraefikDir)     { Copy-Item $TraefikDir $StagingDir -Recurse -Force }
    if (Test-Path $ProjectsDir)    { Copy-Item $ProjectsDir $StagingDir -Recurse -Force } else { New-Item -ItemType Directory -Path (Join-Path $StagingDir $ProjectsDir) | Out-Null }
    if (Test-Path $BackupsDir)     { Copy-Item $BackupsDir $StagingDir -Recurse -Force }  else { New-Item -ItemType Directory -Path (Join-Path $StagingDir $BackupsDir) | Out-Null }

    if (-not $ExcludeData -and (Test-Path $DataDir)) {
        Write-Info "Including $DataDir..."
        Copy-Item $DataDir $StagingDir -Recurse -Force
    } else {
        New-Item -ItemType Directory -Path (Join-Path $StagingDir $DataDir) | Out-Null
    }
    Copy-Item $DeployScriptPath $StagingDir -Force

    Write-Info "Ensuring Unix LF line endings..."
    Convert-TreeToLF -RootPath $StagingDir

    $OutputBundlePath = Join-Path $ScriptDir $OutputBundle
    Write-Info "Creating final package: $OutputBundlePath..."
    if (Test-Path $OutputBundlePath) { Remove-Item $OutputBundlePath -Force }
    & tar -czf $OutputBundlePath -C $StagingDir .
    if ($LASTEXITCODE -ne 0) { Write-Err "Failed to create $OutputBundlePath."; exit 1 }
    Write-Success "Bundle created: $OutputBundlePath"

    if ($BundleOnly) {
        Write-Host "`nBundle ready for offline transfer: $OutputBundlePath" -ForegroundColor Green
        Write-Host "Extract on target Linux VM and run: sudo ./$DeployScriptName"
        return
    }

    $SshArgs = @("-p", $Port, "-o", "StrictHostKeyChecking=accept-new")
    $ScpArgs = @("-P", $Port, "-o", "StrictHostKeyChecking=accept-new")
    if (-not [string]::IsNullOrWhiteSpace($IdentityFile)) {
        $SshArgs += @("-i", $IdentityFile)
        $ScpArgs += @("-i", $IdentityFile)
    }

    Write-Info "Testing SSH connection to $Target..."
    & ssh $SshArgs $Target "echo 'SSH connection verified'"
    if ($LASTEXITCODE -ne 0) { Write-Err "Could not connect to $Target via SSH."; exit 1 }

    Write-Info "Creating remote directory '$Dest'..."
    & ssh $SshArgs $Target "sudo mkdir -p '$Dest' && sudo chown -R `$(whoami) '$Dest' 2>/dev/null || mkdir -p '$Dest'"

    Write-Info "Uploading bundle via SCP..."
    & scp $ScpArgs $OutputBundlePath "${Target}:${Dest}/${OutputBundle}"
    if ($LASTEXITCODE -ne 0) { Write-Err "SCP upload failed."; exit 1 }
    Write-Success "Bundle uploaded to ${Target}:${Dest}/${OutputBundle}."

    if ($AutoRun) {
        $deployFlags = if ($CodeOnly) { "--code-only" } else { "" }
        Write-Info "Running $DeployScriptName on remote server..."
        & ssh -t $SshArgs $Target "cd '$Dest' && tar -xzf '$OutputBundle' && chmod +x $DeployScriptName && (sudo ./$DeployScriptName $deployFlags || ./$DeployScriptName $deployFlags)"
    } else {
        Write-Host "`nTo deploy on the remote server:" -ForegroundColor Green
        Write-Host "  ssh -p $Port $Target" -ForegroundColor Cyan
        Write-Host "  cd $Dest && tar -xzf $OutputBundle && chmod +x $DeployScriptName" -ForegroundColor Cyan
        Write-Host "  sudo ./$DeployScriptName" -ForegroundColor Cyan
    }
}
finally {
    Pop-Location
    if ($TempDir -and (Test-Path $TempDir)) {
        Remove-Item $TempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
