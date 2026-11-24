#requires -Version 7
# Builds the provider image with ACR Tasks (no local Docker needed) and locks the tag so it cannot be overwritten.
# Released tags are immutable: bump PROVIDER_IMAGE_TAG in config.env to build a new version.
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "settings.ps1")
$env:PYTHONIOENCODING = "utf-8"
$image = $Settings.ProviderImage

$existing = az acr repository show -n $Settings.Registry --image $image --query digest -o tsv 2>$null
if ($existing) { throw "$image already exists ($existing). Set a new PROVIDER_IMAGE_TAG to build another version." }

Write-Host "Building $($Settings.Registry).azurecr.io/$image" -ForegroundColor Cyan
$run = az acr build -r $Settings.Registry -t $image (Join-Path (Split-Path $PSScriptRoot -Parent) "provider") --no-logs `
    --query "{status:status, digest:outputImages[0].digest}" -o json | ConvertFrom-Json
if ($LASTEXITCODE -ne 0 -or $run.status -ne "Succeeded") { throw "build failed" }

az acr repository update -n $Settings.Registry --image $image --write-enabled false --delete-enabled false -o none
if ($LASTEXITCODE -ne 0) { throw "cannot lock $image" }
Write-Host "Built and locked $image ($($run.digest)). Next: ./scripts/deploy-provider.ps1" -ForegroundColor Green
