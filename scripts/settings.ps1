# Shared settings for the setup, deployment and test scripts (dot-sourced).
# Values come from environment variables or, if not set, from config.env at the repository root (see config.env.example).

function Read-Config {
    $names = "AKS_RESOURCE_GROUP", "AKS_CLUSTER_NAME", "ACR_NAME", "AZURE_SUBSCRIPTION_ID", "IDENTITY_NAME",
             "IDENTITY_RESOURCE_GROUP", "PROVIDER_IMAGE_TAG", "ALLOWED_REGISTRIES", "EXTRA_EXCLUDED_NAMESPACES"
    $values = @{}
    $file = Join-Path (Split-Path $PSScriptRoot -Parent) "config.env"
    if (Test-Path $file) {
        foreach ($line in Get-Content $file) {
            if ($line -match '^\s*([A-Z0-9_]+)\s*=\s*(.*?)\s*$') { $values[$Matches[1]] = $Matches[2].Trim('"', "'") }
        }
    }
    foreach ($name in $names) {
        $fromEnv = [Environment]::GetEnvironmentVariable($name)
        if ($fromEnv) { $values[$name] = $fromEnv }
    }
    $missing = @("AKS_RESOURCE_GROUP", "AKS_CLUSTER_NAME", "ACR_NAME" | Where-Object { -not $values[$_] })
    if ($missing) {
        throw "Missing configuration: $($missing -join ', '). Copy config.env.example to config.env and fill it in, or set environment variables."
    }
    $values
}

function Split-List([string]$Value) { @(($Value -split ",") | ForEach-Object Trim | Where-Object { $_ }) }

$config = Read-Config
if ($config.AZURE_SUBSCRIPTION_ID) {
    $current = az account show --query id -o tsv 2>$null
    if ($current -ne $config.AZURE_SUBSCRIPTION_ID) {
        throw "The Azure CLI subscription ($current) is not AZURE_SUBSCRIPTION_ID. Run: az account set --subscription $($config.AZURE_SUBSCRIPTION_ID)"
    }
}

# image-label-provider must always be excluded: the webhook and the provider cannot depend on themselves.
$systemNamespaces = @("kube-system", "gatekeeper-system", "azure-arc", "image-label-provider")
$extraNamespaces = Split-List $config.EXTRA_EXCLUDED_NAMESPACES

$Settings = @{
    ResourceGroup         = $config.AKS_RESOURCE_GROUP
    Cluster               = $config.AKS_CLUSTER_NAME
    Registry              = $config.ACR_NAME
    IdentityName          = if ($config.IDENTITY_NAME) { $config.IDENTITY_NAME } else { "id-image-label-provider" }
    IdentityResourceGroup = if ($config.IDENTITY_RESOURCE_GROUP) { $config.IDENTITY_RESOURCE_GROUP } else { $config.AKS_RESOURCE_GROUP }
    ProviderImage         = "image-label-provider:$(if ($config.PROVIDER_IMAGE_TAG) { $config.PROVIDER_IMAGE_TAG } else { '1.2.0' })"
    AllowedRegistries     = if ($config.ALLOWED_REGISTRIES) { (Split-List $config.ALLOWED_REGISTRIES) -join "," } else { "$($config.ACR_NAME).azurecr.io" }
    LabelRulesFile        = Join-Path (Split-Path $PSScriptRoot -Parent) "policy\label-rules.json"
    # Namespaces where Pods are neither pinned to digests nor checked at admission.
    # labeltest-unprotected is the demo namespace of run-tests.ps1 showing the tag-move gap; remove it in production.
    ExcludedNamespaces      = @($systemNamespaces + $extraNamespaces + "labeltest-unprotected" | Select-Object -Unique)
    # Namespaces excluded from the audit of running images (labeltest-unprotected is deliberately audited).
    AuditExcludedNamespaces = @($systemNamespaces + $extraNamespaces | Select-Object -Unique)
}
