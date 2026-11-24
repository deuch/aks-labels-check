#requires -Version 7
# One-time Azure setup (idempotent):
#   - Azure Policy add-on (Gatekeeper) on the AKS cluster
#   - user-assigned managed identity for the provider, AcrPull on the registry
#   - federated credential for the provider's Kubernetes service account (workload identity)
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "settings.ps1")

function Invoke-Az {
    $out = az @args
    if ($LASTEXITCODE -ne 0) { throw "az $($args -join ' ') failed" }
    $out
}

$aks = Invoke-Az aks show -g $Settings.ResourceGroup -n $Settings.Cluster `
    --query "{location:location, issuer:oidcIssuerProfile.issuerUrl, oidc:oidcIssuerProfile.enabled, wi:securityProfile.workloadIdentity.enabled, policy:addonProfiles.azurepolicy.enabled}" -o json |
    ConvertFrom-Json
if (-not $aks.oidc -or -not $aks.wi) {
    throw "The cluster needs the OIDC issuer and workload identity: az aks update -g $($Settings.ResourceGroup) -n $($Settings.Cluster) --enable-oidc-issuer --enable-workload-identity"
}

if ($aks.policy) {
    Write-Host "Azure Policy add-on already enabled" -ForegroundColor Cyan
}
else {
    Write-Host "Enabling the Azure Policy add-on (a few minutes)" -ForegroundColor Cyan
    Invoke-Az aks enable-addons -g $Settings.ResourceGroup -n $Settings.Cluster -a azure-policy -o none
}

Write-Host "Managed identity $($Settings.IdentityName)" -ForegroundColor Cyan
$identity = az identity show -g $Settings.IdentityResourceGroup -n $Settings.IdentityName --query "{clientId:clientId, principalId:principalId}" -o json 2>$null | ConvertFrom-Json
if (-not $identity) {
    $identity = Invoke-Az identity create -g $Settings.IdentityResourceGroup -n $Settings.IdentityName -l $aks.location `
        --query "{clientId:clientId, principalId:principalId}" -o json | ConvertFrom-Json
}

Write-Host "AcrPull on $($Settings.Registry)" -ForegroundColor Cyan
$acrId = Invoke-Az acr show -n $Settings.Registry --query id -o tsv
$existing = @(Invoke-Az role assignment list --scope $acrId --assignee $identity.principalId --role AcrPull --query "[].id" -o tsv)
if ($existing.Count -eq 0) {
    # A new identity can take a moment to replicate in Entra ID.
    for ($attempt = 1; ; $attempt++) {
        az role assignment create --assignee-object-id $identity.principalId --assignee-principal-type ServicePrincipal `
            --role AcrPull --scope $acrId -o none
        if ($LASTEXITCODE -eq 0) { break }
        if ($attempt -ge 5) { throw "AcrPull role assignment failed" }
        Start-Sleep 15
    }
}

Write-Host "Federated credential for system:serviceaccount:image-label-provider:image-label-provider" -ForegroundColor Cyan
Invoke-Az identity federated-credential create -g $Settings.IdentityResourceGroup --identity-name $Settings.IdentityName `
    -n image-label-provider --issuer $aks.issuer `
    --subject "system:serviceaccount:image-label-provider:image-label-provider" --audiences api://AzureADTokenExchange -o none

Write-Host "Done. Next: ./scripts/build-provider.ps1" -ForegroundColor Green
