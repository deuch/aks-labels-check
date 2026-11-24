#requires -Version 7
# Calls the provider directly (through a port-forward) to show the labels it returns for the test images.
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "settings.ps1")
$Repo = "$($Settings.Registry).azurecr.io/labeltest"
$pf = Start-Process kubectl -ArgumentList "-n image-label-provider port-forward svc/image-label-provider 18443:443" -PassThru -WindowStyle Hidden
try {
    Start-Sleep 5
    $keys = @("$Repo/good:1.0", "$Repo/good-inherited:1.0", "$Repo/good-multiarch:1.0", "$Repo/missing-label:1.0",
        "$Repo/bad-value:1.0", "$Repo/empty-value:1.0", "$Repo/no-labels:1.0", "$Repo/imported-busybox:2.0",
        "nginx:1.27", "$Repo/does-not-exist:1.0")
    $body = @{ apiVersion = "externaldata.gatekeeper.sh/v1beta1"; kind = "ProviderRequest"; request = @{ keys = $keys } } | ConvertTo-Json -Depth 5
    $resp = Invoke-RestMethod -Uri https://localhost:18443/labels -Method Post -Body $body -ContentType application/json -SkipCertificateCheck
    foreach ($item in $resp.response.items) {
        $result = if ($item.error) { "ERROR: $($item.error)" } else { $item.value.labels | ConvertTo-Json -Compress }
        Write-Host "$($item.key)`n   -> $result"
    }
}
finally {
    Stop-Process -Id $pf.Id
}
