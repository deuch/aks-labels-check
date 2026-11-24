#requires -Version 7
# Deploys the image label provider (TLS secret, Deployment, Service, Gatekeeper Provider) and the
# mutating webhook pinning image tags to digests. Configuration: config.env (see config.env.example).
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "settings.ps1")
$root = Split-Path $PSScriptRoot -Parent
$certDir = Join-Path $root ".certs"
$ProviderImage = $Settings.ProviderImage

function Invoke-Native([scriptblock]$Command) {
    & $Command
    if ($LASTEXITCODE -ne 0) { throw "command failed: $Command" }
}

if (-not (Test-Path (Join-Path $certDir "tls.crt"))) {
    Invoke-Native { python (Join-Path $PSScriptRoot "gen-certs.py") $certDir }
}

# The provider namespace is excluded from pinning, so pin the provider's own image here.
$digest = az acr manifest show-metadata -r $Settings.Registry -n $ProviderImage --query digest -o tsv 2>$null
if (-not $digest) { throw "image $ProviderImage not found in $($Settings.Registry); run ./scripts/build-provider.ps1" }
$clientId = az identity show -g $Settings.IdentityResourceGroup -n $Settings.IdentityName --query clientId -o tsv 2>$null
if (-not $clientId) { throw "identity $($Settings.IdentityName) not found; run ./scripts/setup-azure.ps1" }
$vars = @{
    IDENTITY_CLIENT_ID  = $clientId
    PROVIDER_IMAGE      = "$($Settings.Registry).azurecr.io/$ProviderImage@$digest"
    ALLOWED_REGISTRIES  = $Settings.AllowedRegistries
    CA_BUNDLE           = [Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $certDir "ca.crt")))
    EXCLUDED_NAMESPACES = ConvertTo-Json -Compress @($Settings.ExcludedNamespaces)
}
function Expand([string]$File) {
    $text = Get-Content (Join-Path $root "deploy\$File") -Raw
    foreach ($k in $vars.Keys) { $text = $text.Replace("`${$k}", $vars[$k]) }
    $text
}

Invoke-Native { kubectl create namespace image-label-provider --dry-run=client -o yaml | kubectl apply -f - }
Invoke-Native {
    kubectl -n image-label-provider create secret tls image-label-provider-tls `
        --cert (Join-Path $certDir "tls.crt") --key (Join-Path $certDir "tls.key") --dry-run=client -o yaml | kubectl apply -f -
}
Invoke-Native { Expand "provider.yaml" | kubectl apply -f - }
Invoke-Native { kubectl -n image-label-provider rollout status deployment/image-label-provider --timeout=180s }
# Registered only once the provider is ready: the webhook fails closed.
Invoke-Native { Expand "mutating-webhook.yaml" | kubectl apply -f - }
