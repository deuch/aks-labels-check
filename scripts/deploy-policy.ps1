#requires -Version 7
# Creates/updates the custom Azure Policy definitions and assigns them to the AKS cluster:
#  - aks-image-required-labels: admission check (Deny) of image labels, images must be referenced by digest
#  - aks-running-image-labels:  audit of the images actually running (status.containerStatuses[].imageID)
# Label rules: policy/label-rules.json. Excluded namespaces: scripts/settings.ps1 and EXTRA_EXCLUDED_NAMESPACES.
param(
    [ValidateSet("Deny", "Audit", "Disabled")] [string]$Effect = "Deny"
)
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "settings.ps1")
$policyDir = Join-Path (Split-Path $PSScriptRoot -Parent) "policy"
$clusterId = az aks show -g $Settings.ResourceGroup -n $Settings.Cluster --query id -o tsv 2>$null
if (-not $clusterId) { throw "cluster not found" }

function Deploy-Policy([string]$Name, [string]$Definition, [string]$Template, [string]$DisplayName, [string]$Description,
                       [string]$PolicyEffect, [string[]]$Excluded) {
    $templateB64 = [Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $policyDir $Template)))
    $def = (Get-Content (Join-Path $policyDir $Definition) -Raw).Replace('${TEMPLATE_BASE64}', $templateB64) | ConvertFrom-Json
    $tmp = New-TemporaryFile
    try {
        $def.policyRule | ConvertTo-Json -Depth 20 | Set-Content "$tmp.rules.json"
        $def.parameters | ConvertTo-Json -Depth 20 | Set-Content "$tmp.params.json"
        az policy definition create --name $Name --mode "Microsoft.Kubernetes.Data" --display-name $DisplayName `
            --description $Description --metadata category=Kubernetes `
            --rules "$tmp.rules.json" --params "$tmp.params.json" --query id -o tsv
        if ($LASTEXITCODE -ne 0) { throw "policy definition $Name failed" }

        $labelRules = Get-Content $Settings.LabelRulesFile -Raw | ConvertFrom-Json -NoEnumerate
        @{ effect = @{ value = $PolicyEffect }; excludedNamespaces = @{ value = $Excluded }; labelRules = @{ value = $labelRules } } |
            ConvertTo-Json -Depth 10 | Set-Content "$tmp.assign.json"
        az policy assignment create --name $Name --scope $clusterId --policy $Name `
            --display-name $DisplayName --params "$tmp.assign.json" --query id -o tsv
        if ($LASTEXITCODE -ne 0) { throw "policy assignment $Name failed" }
    }
    finally {
        Remove-Item $tmp, "$tmp.*" -ErrorAction SilentlyContinue
    }
}

Deploy-Policy -Name "aks-image-required-labels" -Definition "policy-definition.json" -Template "constraint-template.yaml" `
    -DisplayName "Kubernetes cluster container images must have the required labels" `
    -Description "Denies pods whose container images (Dockerfile LABEL) miss required labels or use values that are not allowed, and images not referenced by digest. Requires the image-label-provider (external data provider and digest pinning webhook)." `
    -PolicyEffect $Effect -Excluded $Settings.ExcludedNamespaces

Deploy-Policy -Name "aks-running-image-labels" -Definition "running-images-policy-definition.json" -Template "running-images-template.yaml" `
    -DisplayName "Kubernetes running container images must match the admitted digest and have the required labels" `
    -Description "Audits the images actually pulled by the kubelet (status.containerStatuses[].imageID): digest different from the admitted one, or missing/disallowed labels." `
    -PolicyEffect "Audit" -Excluded $Settings.AuditExcludedNamespaces

Write-Host "Assigned. The add-on syncs policies every ~15 minutes; check with: kubectl get constrainttemplates" -ForegroundColor Cyan
