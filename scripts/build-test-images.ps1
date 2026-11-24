#requires -Version 7
# Builds the test images with ACR Tasks (az acr build) - no local Docker required.
# Released tags are locked (write/delete disabled) so they cannot be moved to another image;
# labeltest/retag-demo:1.0 is deliberately left unlocked to demonstrate a tag move in run-tests.ps1.
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "settings.ps1")
$Registry = $Settings.Registry
$root = Join-Path $PSScriptRoot "..\test-images"
$server = "$Registry.azurecr.io"

function Set-TagLock([string]$Image, [bool]$Locked) {
    $exists = az acr repository show -n $Registry --image $Image --query name -o tsv 2>$null
    if (-not $exists) { return }
    $enabled = (-not $Locked).ToString().ToLower()
    az acr repository update -n $Registry --image $Image --write-enabled $enabled --delete-enabled $enabled -o none
    if ($LASTEXITCODE -ne 0) { throw "cannot change the lock of $Image" }
}

function Build([string]$Dockerfile, [string]$Image, [string[]]$Extra = @(), [switch]$NoLock) {
    Write-Host "==> building $Image from $Dockerfile" -ForegroundColor Cyan
    Set-TagLock $Image $false
    az acr build -r $Registry -t $Image -f (Join-Path $root $Dockerfile) @Extra --no-logs -o none $root
    if ($LASTEXITCODE -ne 0) { throw "build of $Image failed" }
    if (-not $NoLock) { Set-TagLock $Image $true }
}

Build "Dockerfile.good"          "labeltest/good:1.0"
Build "Dockerfile.inherited"     "labeltest/good-inherited:1.0" @("--build-arg", "BASE_IMAGE=$server/labeltest/good:1.0")
Build "Dockerfile.missing-label" "labeltest/missing-label:1.0"
Build "Dockerfile.bad-value"     "labeltest/bad-value:1.0"
Build "Dockerfile.empty-value"   "labeltest/empty-value:1.0"
Build "Dockerfile.no-labels"     "labeltest/no-labels:1.0"
Build "Dockerfile.good"          "labeltest/retag-demo:1.0" -NoLock

# Multi-arch image with good labels: one build per platform, then a manifest list on top.
Build "Dockerfile.good" "labeltest/good-multiarch:amd64" @("--platform", "linux/amd64")
Build "Dockerfile.good" "labeltest/good-multiarch:arm64" @("--platform", "linux/arm64")
Set-TagLock "labeltest/good-multiarch:1.0" $false
python (Join-Path $PSScriptRoot "create-index.py") $server "labeltest/good-multiarch" "1.0" "amd64=linux/amd64" "arm64=linux/arm64"
if ($LASTEXITCODE -ne 0) { throw "creating the multi-arch index failed" }
Set-TagLock "labeltest/good-multiarch:1.0" $true

# Public multi-arch image without our labels, imported into ACR.
Write-Host "==> importing labeltest/imported-busybox:2.0" -ForegroundColor Cyan
Set-TagLock "labeltest/imported-busybox:2.0" $false
az acr import -n $Registry --source mcr.microsoft.com/cbl-mariner/busybox:2.0 -t labeltest/imported-busybox:2.0 --force -o none
if ($LASTEXITCODE -ne 0) { throw "import failed" }
Set-TagLock "labeltest/imported-busybox:2.0" $true

az acr repository list -n $Registry -o tsv | Where-Object { $_ -like "labeltest/*" }
