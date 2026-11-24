#requires -Version 7
<#
.SYNOPSIS
    End-to-end tests of image label enforcement and digest pinning. Writes a Markdown report with, for each use case,
    the commands and their output, the mutation webhook logs, the external data provider logs (and registry calls),
    the Gatekeeper admission logs and the Kubernetes events recorded while the use case ran.
.EXAMPLE
    ./scripts/run-tests.ps1                    # all use cases, report in reports/
    ./scripts/run-tests.ps1 -SkipAudit         # skip the runtime audit use case (waits up to 10 minutes)
    ./scripts/run-tests.ps1 -Cleanup           # only remove the test resources
#>
param(
    [string]$Namespace = "labeltest",
    [string]$UnprotectedNamespace = "labeltest-unprotected",
    [string]$ReportPath,
    [switch]$SkipAudit,
    [switch]$KeepResources,
    [switch]$Cleanup
)
$ErrorActionPreference = "Continue"
$env:PYTHONIOENCODING = "utf-8"
. (Join-Path $PSScriptRoot "settings.ps1")
$root = Split-Path $PSScriptRoot -Parent
$registry = $Settings.Registry
$Repo = "$registry.azurecr.io/labeltest"
$ProviderNs = "image-label-provider"

function Remove-TestResources {
    kubectl delete namespace $Namespace $UnprotectedNamespace --ignore-not-found --wait=false 2>&1 | Out-Null
    az acr import -n $registry --source "$Repo/good:1.0" -t labeltest/retag-demo:1.0 --force -o none 2>$null
}
if ($Cleanup) { Remove-TestResources; return }

if (-not $ReportPath) { $ReportPath = Join-Path $root ("reports\test-report-{0:yyyyMMdd-HHmm}.md" -f (Get-Date)) }
New-Item -ItemType Directory -Force (Split-Path $ReportPath) | Out-Null

# ================================================================================================================
# Test framework: each use case records its time window, commands and output; logs are collected for that window.
# ================================================================================================================
$script:Cases = [System.Collections.Generic.List[object]]::new()
$script:Current = $null
$script:Skew = 0.0

function Get-ClusterNow { [DateTimeOffset]::UtcNow.AddSeconds($script:Skew) }

function Invoke-Step([string]$Display, [scriptblock]$Block) {
    # kubelogin/az CLI occasionally fail to return a token; such failures are retried, never counted as a denial.
    for ($attempt = 1; $attempt -le 4; $attempt++) {
        $global:LASTEXITCODE = 0
        $raw = @(& $Block 2>&1 | ForEach-Object { "$_" })
        $code = $LASTEXITCODE
        if (-not ($raw -match "failed to get token|getting credentials: exec|AzureCLICredential")) { break }
        Write-Warning "credential error, retrying ($attempt): $Display"
        Start-Sleep 5
    }
    $vap = @($raw | Where-Object { $_ -match "Validation failed for ValidatingAdmissionPolicy" }).Count
    $lines = @($raw | Where-Object { $_ -notmatch "Validation failed for ValidatingAdmissionPolicy|^WARNING: (The behavior|Command group)" })
    if ($vap) { $lines += "($vap warnings from other Azure Policy assignments in audit/warn mode omitted)" }
    $script:Current.Commands.Add("`$ $Display")
    foreach ($l in $lines) { $script:Current.Commands.Add("  $l") }
    $script:Current.Commands.Add("  (exit code $code)")
    [pscustomobject]@{ Output = ($lines -join "`n"); ExitCode = $code }
}

function Start-Case([string]$Id, [string]$Title, [string]$Goal, [string]$Expected,
                    [string[]]$Namespaces = @($Namespace), [Nullable[DateTimeOffset]]$Since = $null) {
    Write-Host "$Id $Title" -ForegroundColor Cyan
    $script:Current = [pscustomobject]@{
        Id = $Id; Title = $Title; Goal = $Goal; Expected = $Expected; Actual = ""; Result = ""
        Namespaces = $Namespaces; Start = $(if ($null -ne $Since) { [DateTimeOffset]$Since } else { (Get-ClusterNow).AddSeconds(-1) }); End = $null
        Commands = [System.Collections.Generic.List[string]]::new(); Logs = $null
        Extra = [ordered]@{}; Notes = [System.Collections.Generic.List[string]]::new()
    }
}

function Complete-Case([string]$Actual, [bool]$Pass) {
    Start-Sleep 3
    $c = $script:Current
    $c.End = Get-ClusterNow
    $c.Actual = $Actual
    $c.Result = if ($Pass) { "PASS" } else { "FAIL" }
    try { $c.Logs = Get-CaseLogs $c }
    catch {
        Write-Warning "log collection failed for $($c.Id): $_"
        $c.Logs = [pscustomobject]@{ Mutation = @(); External = @(); Registry = @(); Other = @("log collection failed: $_"); Gatekeeper = @(); Events = @() }
    }
    $script:Cases.Add($c)
    Write-Host ("   {0}: {1}" -f $c.Result, $Actual) -ForegroundColor $(if ($Pass) { "Green" } else { "Red" })
}

function ConvertTo-Timestamp([string]$Value) {
    if ($Value -notmatch '^(?<s>\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(?<f>\.\d+)?Z$') { return $null }
    $frac = if ($Matches.f) { $Matches.f.Substring(0, [Math]::Min(8, $Matches.f.Length)) } else { "" }
    [DateTimeOffset]::Parse("$($Matches.s)${frac}Z", [Globalization.CultureInfo]::InvariantCulture)
}

function Invoke-KubectlQuiet {
    # Returns stdout only; retries kubelogin/az CLI token failures so that logs are not silently missing.
    for ($attempt = 1; $attempt -le 4; $attempt++) {
        $out = @(kubectl @args 2>&1)
        $errors = @($out | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$_" })
        if (-not ($errors -match "failed to get token|getting credentials: exec|AzureCLICredential")) { break }
        Start-Sleep 5
    }
    $out | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$_" }
}

function Get-PodLogs([string]$Ns, [string]$Selector, [DateTimeOffset]$Start, [DateTimeOffset]$End) {
    $since = $Start.UtcDateTime.ToString("yyyy-MM-ddTHH:mm:ssZ")
    Invoke-KubectlQuiet -n $Ns logs -l $Selector --prefix --timestamps --tail=-1 --since-time=$since --max-log-requests=10 |
        ForEach-Object {
            if ($_ -match '^\[pod/(?<pod>[^/\]]+)/[^\]]*\] (?<ts>\S+) (?<msg>.*)$') {
                $ts = ConvertTo-Timestamp $Matches.ts
                if ($ts -and $ts -ge $Start -and $ts -le $End) {
                    [pscustomobject]@{ Ts = $ts; Pod = $Matches.pod.Substring($Matches.pod.Length - 5); Msg = $Matches.msg }
                }
            }
        } | Sort-Object Ts
}

function Format-Line($Entry, [string]$Msg) { "{0:HH:mm:ss.fff}Z [{1}] {2}" -f $Entry.Ts.UtcDateTime, $Entry.Pod, $Msg }

function Get-CaseLogs($Case) {
    $provider = @(Get-PodLogs $ProviderNs "app=image-label-provider" $Case.Start $Case.End)
    $strip = { param($m) $m -replace '^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d,\d+ ', '' }
    $mutation = $provider | Where-Object Msg -match ' mutate ' | ForEach-Object { Format-Line $_ (& $strip $_.Msg) }
    $external = $provider | Where-Object Msg -match 'external-data' | ForEach-Object { Format-Line $_ (& $strip $_.Msg) }
    $registryCalls = $provider | Where-Object Msg -match 'HTTP Request:' |
        ForEach-Object { Format-Line $_ ((& $strip $_.Msg) -replace '^INFO HTTP Request: ', '') }
    $identityNoise = "^\s|Request (URL|method|headers)|Response (status|headers)|A body is sent|No body was attached|^INFO:"
    $other = $provider | Where-Object { $_.Msg -notmatch ' mutate |external-data|HTTP Request:' -and (& $strip $_.Msg) -notmatch $identityNoise } |
        ForEach-Object { Format-Line $_ (& $strip $_.Msg) }

    $gatekeeper = Get-PodLogs "gatekeeper-system" "control-plane=controller-manager" $Case.Start $Case.End |
        Where-Object Msg -match '"event_type":"violation"|external.data|image-label-provider' |
        ForEach-Object {
            $j = $_.Msg | ConvertFrom-Json -ErrorAction SilentlyContinue
            if ($j.event_type -eq "violation") {
                Format-Line $_ ("{0} {1} {2}/{3} user={4} constraint={5}`n      {6}" -f $j.constraint_action.ToUpper(), $j.process,
                    $j.resource_namespace, $j.resource_name, $j.request_username, $j.constraint_kind, $j.msg)
            }
            else { Format-Line $_ $j.msg }
        }

    $events = foreach ($ns in $Case.Namespaces) {
        $jsonPath = '{range .items[*]}{.lastTimestamp}{"\t"}{.eventTime}{"\t"}{.type}{"\t"}{.reason}{"\t"}{.involvedObject.kind}/{.involvedObject.name}{"\t"}{.count}{"\t"}{.message}{"\n"}{end}'
        Invoke-KubectlQuiet -n $ns get events -o jsonpath=$jsonPath | ForEach-Object {
            $f = $_ -split "`t", 7
            if ($f.Count -lt 7) { return }
            $ts = ConvertTo-Timestamp $(if ($f[0]) { $f[0] } else { $f[1] -replace '\.\d+Z$', 'Z' })
            if ($ts -and $ts -ge $Case.Start.AddSeconds(-1) -and $ts -le $Case.End) {
                [pscustomobject]@{ Ts = $ts; Line = ("{0:HH:mm:ss}Z {1,-7} {2,-17} {3}/{4} (x{5}): {6}" -f $ts.UtcDateTime, $f[2], $f[3], $ns, $f[4], $(if ($f[5]) { $f[5] } else { 1 }), $f[6]) }
            }
        } | Sort-Object Ts | ForEach-Object Line
    }
    [pscustomobject]@{ Mutation = @($mutation); External = @($external); Registry = @($registryCalls); Other = @($other)
                       Gatekeeper = @($gatekeeper); Events = @($events) }
}

function Get-Digest([string]$Image) { az acr manifest show-metadata -r $registry -n $Image --query digest -o tsv 2>$null }

function New-PodYaml([string]$Name, [string[]]$Images, [string]$InitImage, [string]$Ns = $Namespace) {
    $containers = for ($i = 0; $i -lt $Images.Count; $i++) {
        "    - name: c$i`n      image: $($Images[$i])`n      command: [""sleep"", ""3600""]"
    }
    $init = if ($InitImage) { "  initContainers:`n    - name: init`n      image: $InitImage`n      command: [""true""]`n" } else { "" }
    @"
apiVersion: v1
kind: Pod
metadata:
  name: $Name
  namespace: $Ns
spec:
  terminationGracePeriodSeconds: 0
$init  containers:
$($containers -join "`n")
"@
}

function Get-DenyReason([string]$Output) {
    (($Output -split "`n") | Where-Object { $_ -match "denied the request|Error from server|error:" } | Select-Object -First 1) -replace '.*denied the request: ', ''
}

# ================================================================================================================
# Preparation
# ================================================================================================================
Write-Host "Preparing test namespaces and measuring clock skew with the API server" -ForegroundColor Cyan
foreach ($ns in $Namespace, $UnprotectedNamespace) {
    kubectl delete namespace $ns --ignore-not-found --wait=true 2>&1 | Out-Null
    kubectl create namespace $ns 2>&1 | Out-Null
}
$t0 = [DateTimeOffset]::UtcNow
$created = kubectl -n $Namespace create configmap clock-probe --from-literal=a=b -o jsonpath="{.metadata.creationTimestamp}"
$t1 = [DateTimeOffset]::UtcNow
$script:Skew = ((ConvertTo-Timestamp $created).AddSeconds(0.5) - $t0.AddTicks(($t1 - $t0).Ticks / 2)).TotalSeconds
kubectl -n $Namespace delete configmap clock-probe 2>&1 | Out-Null
az acr import -n $registry --source "$Repo/good:1.0" -t labeltest/retag-demo:1.0 --force -o none 2>$null

$environment = [ordered]@{
    "Date (UTC)"            = "{0:yyyy-MM-dd HH:mm}" -f [DateTime]::UtcNow
    "Cluster"               = "$($Settings.Cluster) (Kubernetes $(kubectl version -o json 2>$null | ConvertFrom-Json | ForEach-Object { $_.serverVersion.gitVersion }))"
    "Registry"              = "$registry.azurecr.io"
    "Provider image"        = kubectl -n $ProviderNs get deploy image-label-provider -o jsonpath="{.spec.template.spec.containers[0].image}"
    "Gatekeeper"            = kubectl -n gatekeeper-system get deploy gatekeeper-controller -o jsonpath="{.spec.template.spec.containers[0].image}"
    "Mutating webhook"      = kubectl get mutatingwebhookconfiguration image-digest-pinning -o jsonpath="{.webhooks[0].name} failurePolicy={.webhooks[0].failurePolicy} timeout={.webhooks[0].timeoutSeconds}s"
    "Admission constraint"  = kubectl get k8simagerequiredlabels -o jsonpath="{.items[0].metadata.name} enforcementAction={.items[0].spec.enforcementAction}"
    "Audit constraint"      = kubectl get k8simagerunninglabels -o jsonpath="{.items[0].metadata.name} enforcementAction={.items[0].spec.enforcementAction}"
    "Excluded namespaces"   = $Settings.ExcludedNamespaces -join ", "
    "Clock skew (API - local)" = "{0:N1} s" -f $script:Skew
}

$goodDigest = Get-Digest "labeltest/good:1.0"

# ================================================================================================================
# A. Pod admission: pinning + label check
# ================================================================================================================
$podCases = @(
    @{ Name = "good";               Expect = "allow"; Images = @("$Repo/good:1.0"); Title = "Compliant image referenced by tag"
       Goal = "All labels present with allowed values. The tag must be pinned to its current digest before the check." }
    @{ Name = "good-inherited";     Expect = "allow"; Images = @("$Repo/good-inherited:1.0"); Title = "Labels inherited from the base image"
       Goal = "The Dockerfile only adds a title label; required labels come from the FROM image (labels are inherited in the image config)." }
    @{ Name = "good-multiarch";     Expect = "allow"; Images = @("$Repo/good-multiarch:1.0"); Title = "Multi-arch image (manifest list)"
       Goal = "The tag points to an index (amd64 + arm64). The Pod is pinned to the index digest; labels are read from the linux/amd64 manifest." }
    @{ Name = "good-by-digest";     Expect = "allow"; Images = @("$Repo/good@$goodDigest"); Title = "Compliant image referenced by digest"
       Goal = "The image is already a digest: the webhook keeps it unchanged." }
    @{ Name = "missing-label";      Expect = "deny";  Images = @("$Repo/missing-label:1.0"); Title = "Required label missing"
       Goal = "com.contoso.classification is not set in the Dockerfile." }
    @{ Name = "bad-value";          Expect = "deny";  Images = @("$Repo/bad-value:1.0"); Title = "Label value not allowed"
       Goal = "com.contoso.team=marketing is not in the allowed values." }
    @{ Name = "empty-value";        Expect = "deny";  Images = @("$Repo/empty-value:1.0"); Title = "Required label empty"
       Goal = "org.opencontainers.image.source is present but empty." }
    @{ Name = "no-labels";          Expect = "deny";  Images = @("$Repo/no-labels:1.0"); Title = "Image without labels"
       Goal = "No LABEL directive at all: the three required labels are reported." }
    @{ Name = "imported-multiarch"; Expect = "deny";  Images = @("$Repo/imported-busybox:2.0"); Title = "Imported public multi-arch image without labels"
       Goal = "mcr.microsoft.com/cbl-mariner/busybox imported into ACR: pinned to its index digest, then denied (no labels)." }
    @{ Name = "not-found";          Expect = "deny";  Images = @("$Repo/does-not-exist:1.0"); Title = "Image not found in the registry"
       Goal = "The webhook cannot pin the tag (404) and leaves it unchanged; the policy denies tags and reports the lookup error." }
    @{ Name = "docker-hub";         Expect = "deny";  Images = @("docker.io/library/nginx:1.27"); Title = "Image from a registry that is not allowed"
       Goal = "Only the registries in ALLOWED_REGISTRIES are allowed: the webhook does not pin it and the policy denies it." }
    @{ Name = "mixed-containers";   Expect = "deny";  Images = @("$Repo/good:1.0", "$Repo/bad-value:1.0"); Title = "One compliant and one non-compliant container"
       Goal = "Every container is checked: the non-compliant one denies the whole Pod." }
    @{ Name = "bad-init-container"; Expect = "deny";  Images = @("$Repo/good:1.0"); Init = "$Repo/no-labels:1.0"; Title = "Non-compliant init container"
       Goal = "initContainers are pinned and checked like containers." }
)
$i = 0
foreach ($case in $podCases) {
    $i++
    $id = "UC{0:D2}" -f $i
    $expectText = if ($case.Expect -eq "allow") { "Admitted; image pinned to the digest the tag currently points to" } else { "Denied by Gatekeeper with an explicit reason" }
    Start-Case $id $case.Title $case.Goal $expectText
    $images = @($case.Images) + @($case.Init | Where-Object { $_ })
    $r = Invoke-Step "kubectl apply -f -   # Pod lt-$($case.Name): $($images -join ', ')" { New-PodYaml "lt-$($case.Name)" $case.Images $case.Init | kubectl apply -f - }
    if ($r.ExitCode -eq 0) {
        $requested = $case.Images[0]
        $expectedImage = if ($requested -match "@sha256:") { $requested } else { "$requested@$(Get-Digest ($requested -replace '^[^/]+/', ''))" }
        $image = (Invoke-Step "kubectl get pod lt-$($case.Name) -o jsonpath={.spec.containers[0].image}" {
                kubectl -n $Namespace get pod "lt-$($case.Name)" -o jsonpath="{.spec.containers[0].image}" }).Output
        Invoke-Step "kubectl wait --for=condition=Ready pod/lt-$($case.Name)" { kubectl -n $Namespace wait --for=condition=Ready "pod/lt-$($case.Name)" --timeout=90s } | Out-Null
        Invoke-Step "kubectl get pod lt-$($case.Name) -o jsonpath={.status.containerStatuses[0].imageID}   # digest pulled by the kubelet" {
            kubectl -n $Namespace get pod "lt-$($case.Name)" -o jsonpath="{.status.containerStatuses[0].imageID}" } | Out-Null
        Invoke-Step "kubectl delete pod lt-$($case.Name)" { kubectl -n $Namespace delete pod "lt-$($case.Name)" --wait=false } | Out-Null
        $pinned = $image -eq $expectedImage
        $what = if ($requested -match "@sha256:") { "digest kept unchanged" } else { "pinned to $($image.Split('@')[-1].Substring(0, 19))…" }
        Complete-Case $(if ($pinned) { "Admitted, $what" } else { "Admitted, NOT pinned ($image)" }) ($case.Expect -eq "allow" -and $pinned)
    }
    else {
        $denied = $r.Output -match "denied the request"
        Complete-Case $(if ($denied) { "Denied: $(Get-DenyReason $r.Output)" } else { "Failed without admission denial: $(Get-DenyReason $r.Output)" }) ($case.Expect -eq "deny" -and $denied)
    }
}

# ================================================================================================================
# B. Other admission paths: Pod update, ephemeral containers, Deployment
# ================================================================================================================
Start-Case "UC14" "Running Pod updated to a non-compliant image" `
    "kubectl set image on a running Pod is an UPDATE: it must be pinned and checked like a creation." `
    "Update denied; the Pod keeps its pinned compliant image"
Invoke-Step "kubectl apply -f -   # Pod lt-update: $Repo/good:1.0" { New-PodYaml "lt-update" @("$Repo/good:1.0") | kubectl apply -f - } | Out-Null
Invoke-Step "kubectl wait --for=condition=Ready pod/lt-update" { kubectl -n $Namespace wait --for=condition=Ready pod/lt-update --timeout=90s } | Out-Null
$r = Invoke-Step "kubectl set image pod/lt-update c0=$Repo/bad-value:1.0" { kubectl -n $Namespace set image pod/lt-update "c0=$Repo/bad-value:1.0" }
$image = (Invoke-Step "kubectl get pod lt-update -o jsonpath={.spec.containers[0].image}" {
        kubectl -n $Namespace get pod lt-update -o jsonpath="{.spec.containers[0].image}" }).Output
Complete-Case "$(if ($r.ExitCode) { 'Denied' } else { 'Updated' }); image is now $image" ($r.Output -match "denied the request" -and $image -like "$Repo/good:1.0@sha256:*")

Start-Case "UC15" "Ephemeral debug container with a non-compliant image" `
    "kubectl debug adds an ephemeral container through the pods/ephemeralcontainers subresource." `
    "Denied"
$r = Invoke-Step "kubectl debug pod/lt-update --image=$Repo/bad-value:1.0 --container=debug-bad -- sleep 60" {
    kubectl -n $Namespace debug pod/lt-update "--image=$Repo/bad-value:1.0" --container=debug-bad -- sleep 60 }
$ephemeral = (Invoke-Step "kubectl get pod lt-update -o jsonpath={.spec.ephemeralContainers[*].name}" {
        kubectl -n $Namespace get pod lt-update -o jsonpath="{.spec.ephemeralContainers[*].name}" }).Output
Complete-Case "$(if ($r.ExitCode) { "Denied: $(Get-DenyReason $r.Output)" } else { 'Added' })" ($r.Output -match "denied the request" -and $ephemeral -notmatch "debug-bad")

Start-Case "UC16" "Ephemeral debug container with a compliant image" `
    "Same path with a compliant image: the ephemeral container must be pinned, then admitted." `
    "Admitted, pinned"
$r = Invoke-Step "kubectl debug pod/lt-update --image=$Repo/good:1.0 --container=debug-good -- sleep 60" {
    kubectl -n $Namespace debug pod/lt-update "--image=$Repo/good:1.0" --container=debug-good -- sleep 60 }
$image = (Invoke-Step "kubectl get pod lt-update -o jsonpath={.spec.ephemeralContainers[?(@.name=='debug-good')].image}" {
        kubectl -n $Namespace get pod lt-update -o jsonpath="{.spec.ephemeralContainers[?(@.name=='debug-good')].image}" }).Output
Invoke-Step "kubectl delete pod lt-update" { kubectl -n $Namespace delete pod lt-update --wait=false } | Out-Null
Complete-Case "$(if ($r.ExitCode) { 'Denied' } else { 'Admitted' }); image $image" ($r.ExitCode -eq 0 -and $image -eq "$Repo/good:1.0@$goodDigest")

Start-Case "UC17" "Deployment with a non-compliant image" `
    "Deployments are not checked themselves: the Pods created by their ReplicaSet are." `
    "Deployment created; ReplicaSet cannot create Pods (FailedCreate event)"
Invoke-Step "kubectl create deployment lt-bad-deploy --image $Repo/bad-value:1.0" { kubectl -n $Namespace create deployment lt-bad-deploy --image "$Repo/bad-value:1.0" } | Out-Null
Start-Sleep 10
$r = Invoke-Step "kubectl get deployment lt-bad-deploy" { kubectl -n $Namespace get deployment lt-bad-deploy }
$failed = Invoke-KubectlQuiet -n $Namespace get events --field-selector reason=FailedCreate -o jsonpath="{.items[*].message}"
Invoke-Step "kubectl delete deployment lt-bad-deploy" { kubectl -n $Namespace delete deployment lt-bad-deploy --wait=false } | Out-Null
Complete-Case $(if ($failed -match "denied") { "0/1 ready, FailedCreate: denied" } else { "Pods created" }) ($failed -match "denied")

# ================================================================================================================
# C. Registry: tag locks
# ================================================================================================================
$lockTag = "labeltest/locktest:1.0"
Start-Case "UC18" "Push to a locked tag" `
    "Released tags are locked (write-enabled false). A push of another image to the same tag must be rejected by ACR." `
    "Push rejected; tag unchanged" -Namespaces @()
Invoke-Step "az acr import --source $Repo/good:1.0 -t $lockTag --force   # scratch tag" { az acr import -n $registry --source "$Repo/good:1.0" -t $lockTag --force -o none } | Out-Null
Invoke-Step "az acr repository update --image $lockTag --write-enabled false --delete-enabled false" {
    az acr repository update -n $registry --image $lockTag --write-enabled false --delete-enabled false --query "{digest:digest, attributes:changeableAttributes}" -o json } | Out-Null
$before = Get-Digest $lockTag
$r = Invoke-Step "az acr build -t $lockTag -f test-images/Dockerfile.bad-value test-images" {
    az acr build -r $registry -t $lockTag -f (Join-Path $root "test-images\Dockerfile.bad-value") --no-logs -o none (Join-Path $root "test-images") }
$runId = [regex]::Match($r.Output, "run with ID '([^']+)'").Groups[1].Value
if ($runId) {
    Invoke-Step "az acr task logs --run-id $runId   # push step" {
        az acr task logs -r $registry --run-id $runId 2>&1 | Select-String -Pattern "denied|locked|unauthorized|error" | Select-Object -First 5 } | Out-Null
}
$after = Get-Digest $lockTag
Complete-Case "$(if ($after -eq $before) { 'Push rejected, tag unchanged' } else { 'Tag moved' })" ($after -eq $before)

Start-Case "UC19" "az acr import --force to a locked tag (known gap)" `
    "Import is a control-plane operation (importImage action, part of Contributor). Observed: it ignores tag and repository locks." `
    "Tag moved (documented gap: restrict import rights)" -Namespaces @()
$r = Invoke-Step "az acr import --source $Repo/bad-value:1.0 -t $lockTag --force" { az acr import -n $registry --source "$Repo/bad-value:1.0" -t $lockTag --force -o none }
Invoke-Step "az acr repository show --image $lockTag" { az acr repository show -n $registry --image $lockTag --query "{digest:digest, writeEnabled:changeableAttributes.writeEnabled}" -o json } | Out-Null
$after = Get-Digest $lockTag
az acr repository update -n $registry --image $lockTag --write-enabled true --delete-enabled true -o none 2>$null
az acr repository delete -n $registry --repository labeltest/locktest --yes -o none 2>$null
Complete-Case "$(if ($after -ne $before) { 'Tag moved despite the lock' } else { 'Import rejected' })" ($after -ne $before)

# ================================================================================================================
# D. Tag moved while Pods are running
# ================================================================================================================
$admittedDigest = Get-Digest "labeltest/retag-demo:1.0"
$badDigest = Get-Digest "labeltest/bad-value:1.0"
$deployment = @"
apiVersion: apps/v1
kind: Deployment
metadata:
  name: retag-demo
spec:
  replicas: 1
  selector:
    matchLabels: { app: retag-demo }
  template:
    metadata:
      labels: { app: retag-demo }
    spec:
      terminationGracePeriodSeconds: 0
      containers:
        - name: app
          image: $Repo/retag-demo:1.0
          imagePullPolicy: Always
          # Exits every 20 s: the kubelet restarts (and pulls again) the container without any admission request.
          command: ["sh", "-c", "sleep 20"]
"@
Start-Case "UC20" "Deployment from a mutable tag (protected and unprotected namespaces)" `
    "retag-demo:1.0 (unlocked) points to the compliant image. Same Deployment in $Namespace (pinning + checks) and $UnprotectedNamespace (excluded)." `
    "Both running; $Namespace Pod pinned, $UnprotectedNamespace Pod keeps the tag" -Namespaces @($Namespace, $UnprotectedNamespace)
foreach ($ns in $Namespace, $UnprotectedNamespace) {
    Invoke-Step "kubectl -n $ns apply -f -   # Deployment retag-demo, image $Repo/retag-demo:1.0, imagePullPolicy Always" { $deployment | kubectl -n $ns apply -f - } | Out-Null
    Invoke-Step "kubectl -n $ns rollout status deployment/retag-demo" { kubectl -n $ns rollout status deployment/retag-demo --timeout=120s } | Out-Null
}
$images = foreach ($ns in $Namespace, $UnprotectedNamespace) {
    (Invoke-Step "kubectl -n $ns get pods -l app=retag-demo -o jsonpath={.items[0].spec.containers[0].image}" {
        kubectl -n $ns get pods -l app=retag-demo -o jsonpath="{.items[0].spec.containers[0].image}" }).Output
}
Complete-Case "$Namespace`: $($images[0]); $UnprotectedNamespace`: $($images[1])" ($images[0] -eq "$Repo/retag-demo:1.0@$admittedDigest" -and $images[1] -eq "$Repo/retag-demo:1.0")

function Get-DemoStatus([string]$Ns) {
    Invoke-KubectlQuiet -n $Ns get pods -l app=retag-demo -o json | ConvertFrom-Json | Select-Object -ExpandProperty items |
        Where-Object { -not $_.metadata.deletionTimestamp } | Select-Object -First 1 |
        ForEach-Object { $_.status.containerStatuses | Select-Object -First 1 }
}
$movedAt = (Get-ClusterNow).AddSeconds(-1)
Start-Case "UC21" "Tag moved, container restarted - protected namespace" `
    "retag-demo:1.0 is moved to the bad-value image. The container restarts (imagePullPolicy Always) without any admission request." `
    "Still runs the admitted digest; no admission request on restart" -Since $movedAt
Invoke-Step "az acr import --source $Repo/bad-value:1.0 -t labeltest/retag-demo:1.0 --force   # move the tag" {
    az acr import -n $registry --source "$Repo/bad-value:1.0" -t labeltest/retag-demo:1.0 --force -o none } | Out-Null
$importedAt = Get-ClusterNow
$results = @{}
$deadline = (Get-Date).AddMinutes(3)
do {
    Start-Sleep 5
    foreach ($ns in $Namespace, $UnprotectedNamespace) {
        $s = Get-DemoStatus $ns
        if ($s.state.running.startedAt -and [DateTimeOffset]$s.state.running.startedAt -gt $importedAt.AddSeconds(2)) { $results[$ns] = $s }
    }
} until ($results.Count -eq 2 -or (Get-Date) -gt $deadline)
function Describe-Running($Status) {
    $d = ($Status.imageID -split "@")[-1]
    $what = switch ($d) { $admittedDigest { "admitted (compliant) digest" } $badDigest { "bad-value image" } default { $d } }
    "restarts=$($Status.restartCount), runs $what"
}
Invoke-Step "kubectl -n $Namespace get pods -l app=retag-demo -o custom-columns=...   # spec image, imageID, restarts" {
    kubectl -n $Namespace get pods -l app=retag-demo -o custom-columns="NAME:.metadata.name,RESTARTS:.status.containerStatuses[0].restartCount,SPEC:.spec.containers[0].image,RUNNING:.status.containerStatuses[0].imageID" } | Out-Null
$s = $results[$Namespace]
Complete-Case $(if ($s) { Describe-Running $s } else { "no restart observed" }) ([bool]$s -and ($s.imageID -split "@")[-1] -eq $admittedDigest)

Start-Case "UC22" "Tag moved, container restarted - unprotected namespace (the gap)" `
    "Same restart in $UnprotectedNamespace, where Pods are neither pinned nor checked: the kubelet resolves the tag again." `
    "Runs the bad-value image (gap without pinning)" -Namespaces @($UnprotectedNamespace) -Since $movedAt
Invoke-Step "kubectl -n $UnprotectedNamespace get pods -l app=retag-demo -o custom-columns=...   # spec image, imageID, restarts" {
    kubectl -n $UnprotectedNamespace get pods -l app=retag-demo -o custom-columns="NAME:.metadata.name,RESTARTS:.status.containerStatuses[0].restartCount,SPEC:.spec.containers[0].image,RUNNING:.status.containerStatuses[0].imageID" } | Out-Null
$s = $results[$UnprotectedNamespace]
Complete-Case $(if ($s) { Describe-Running $s } else { "no restart observed" }) ([bool]$s -and ($s.imageID -split "@")[-1] -eq $badDigest)
$restartedAt = Get-ClusterNow

Start-Case "UC23" "New Pod after the tag move (scale up)" `
    "New Pods of the protected Deployment are pinned to the digest the tag points to now, and checked." `
    "New Pod pinned to the bad-value digest and denied (FailedCreate)"
Invoke-Step "kubectl -n $Namespace scale deployment retag-demo --replicas=2" { kubectl -n $Namespace scale deployment retag-demo --replicas=2 } | Out-Null
Start-Sleep 10
Invoke-Step "kubectl -n $Namespace get deployment retag-demo" { kubectl -n $Namespace get deployment retag-demo } | Out-Null
$failed = Invoke-KubectlQuiet -n $Namespace get events --field-selector reason=FailedCreate -o jsonpath="{range .items[*]}{.involvedObject.name}{' '}{.message}{'\n'}{end}" | Where-Object { $_ -like "retag-demo-*" }
Invoke-Step "kubectl -n $Namespace scale deployment retag-demo --replicas=1" { kubectl -n $Namespace scale deployment retag-demo --replicas=1 } | Out-Null
Complete-Case $(if ($failed -match "denied") { "FailedCreate: denied, new Pod pinned to the bad-value digest" } else { "Pod created" }) ($failed -match [regex]::Escape($badDigest))

# ================================================================================================================
# E. Failure mode
# ================================================================================================================
Start-Case "UC24" "Provider unavailable (fail closed)" `
    "The provider (webhook + external data) is scaled to 0. The mutating webhook uses failurePolicy Fail." `
    "Pod rejected; nothing admitted with an unverified image"
Invoke-Step "kubectl -n $ProviderNs scale deployment image-label-provider --replicas=0" { kubectl -n $ProviderNs scale deployment image-label-provider --replicas=0 } | Out-Null
Invoke-Step "kubectl -n $ProviderNs wait --for=delete pod -l app=image-label-provider" { kubectl -n $ProviderNs wait --for=delete pod -l app=image-label-provider --timeout=90s } | Out-Null
$r = Invoke-Step "kubectl apply -f -   # Pod lt-provider-down: $Repo/good:1.0" { New-PodYaml "lt-provider-down" @("$Repo/good:1.0") | kubectl apply -f - }
Invoke-Step "kubectl -n $ProviderNs scale deployment image-label-provider --replicas=2" { kubectl -n $ProviderNs scale deployment image-label-provider --replicas=2 } | Out-Null
Invoke-Step "kubectl -n $ProviderNs rollout status deployment/image-label-provider" { kubectl -n $ProviderNs rollout status deployment/image-label-provider --timeout=180s } | Out-Null
Start-Sleep 5
Complete-Case $(if ($r.ExitCode) { "Rejected: $(Get-DenyReason $r.Output)" } else { "Admitted" }) ($r.Output -match "failed calling webhook")

# ================================================================================================================
# F. Runtime audit
# ================================================================================================================
if (-not $SkipAudit) {
    Start-Case "UC25" "Runtime audit of the images actually running" `
        "Gatekeeper audit (every 10 min) evaluates status.containerStatuses[].imageID of running Pods against the admitted digest and the label rules." `
        "Violation reported for the $UnprotectedNamespace Pod only" -Namespaces @()
    Write-Host "   waiting for the next Gatekeeper audit run (up to 11 minutes)..."
    $deadline = (Get-Date).AddMinutes(11)
    do {
        Start-Sleep 30
        $status = (Invoke-KubectlQuiet get k8simagerunninglabels -o json | ConvertFrom-Json).items[0].status
        $auditedAt = if ($status.auditTimestamp) { [DateTimeOffset]$status.auditTimestamp } else { [DateTimeOffset]::MinValue }
    } until ($auditedAt -gt $restartedAt -or (Get-Date) -gt $deadline)
    $r = Invoke-Step "kubectl get k8simagerunninglabels -o jsonpath=...   # audit timestamp and violations" {
        $status = (Invoke-KubectlQuiet get k8simagerunninglabels -o json | ConvertFrom-Json).items[0].status
        "auditTimestamp=$($status.auditTimestamp) totalViolations=$($status.totalViolations)"
        $status.violations | ForEach-Object { "$($_.enforcementAction) $($_.namespace)/$($_.name): $($_.message)" }
    }
    $auditLines = Get-PodLogs "gatekeeper-system" "control-plane=audit-controller" $script:Current.Start (Get-ClusterNow) |
        Where-Object Msg -match 'k8simagerunninglabels|audit (started|finished|results)|auditing' | ForEach-Object {
            $j = $_.Msg | ConvertFrom-Json -ErrorAction SilentlyContinue
            Format-Line $_ ("{0} audit_id={1}{2}" -f $j.msg, $j.audit_id, $(if ($j.constraintName) { " constraint=$($j.constraintName)" }))
        }
    $script:Current.Extra["Gatekeeper audit controller"] = @($auditLines)
    $unprotected = $r.Output -match "$UnprotectedNamespace/retag-demo"
    $protected = $r.Output -match " $Namespace/"
    Complete-Case $(if ($unprotected -and -not $protected) { "Violation for $UnprotectedNamespace/retag-demo only" } else { "Unexpected: $($r.Output -replace "`n", ' | ')" }) ($unprotected -and -not $protected)
}

if (-not $KeepResources) { Remove-TestResources }

# ================================================================================================================
# Offline tests
# ================================================================================================================
$unit = (python -m pytest (Join-Path $root "provider") -q -p no:cacheprovider 2>&1 | Select-Object -Last 3) -join "`n"
$opa = if ($env:OPA) { $env:OPA } elseif (Get-Command opa -ErrorAction SilentlyContinue) { "opa" }
$rego = if ($opa) { (python (Join-Path $PSScriptRoot "test-rego.py") 2>&1) -join "`n" } else { "skipped: OPA CLI not found (set OPA=<path to opa>)" }

# ================================================================================================================
# Report
# ================================================================================================================
$sb = [System.Text.StringBuilder]::new()
function W([string]$Line = "") { [void]$sb.AppendLine($Line) }
function Write-Block([string]$Title, [string[]]$Lines, [string]$Empty) {
    W "**$Title**"; W; W '```text'
    if ($Lines.Count) { $Lines | ForEach-Object { W $_ } } else { W "($Empty)" }
    W '```'; W
}
$passed = @($Cases | Where-Object Result -eq "PASS").Count
W "# Image label enforcement - end-to-end test report"; W
W "**Result: $passed/$($Cases.Count) use cases passed.**"; W
W "| Item | Value |"; W "|---|---|"
foreach ($k in $environment.Keys) { W "| $k | ``$($environment[$k])`` |" }
W
W "## Summary"; W
W "| Id | Use case | Expected | Actual | Result |"; W "|---|---|---|---|---|"
foreach ($c in $Cases) { W "| [$($c.Id)](#$($c.Id.ToLower())) | $($c.Title) | $($c.Expected) | $($c.Actual -replace '\|', '\|') | $(if ($c.Result -eq 'PASS') { '✅ PASS' } else { '❌ FAIL' }) |" }
W
W "## How to read the logs"; W
W "* **Mutation webhook**: ``image-digest-pinning`` → ``POST /mutate`` of image-label-provider. One ``mutate request`` line per admission request (uid, operation, Pod, user), one line per container (``pinned`` / ``kept`` / ``not-pinned``), one ``mutate response`` line."
W "* **External data provider**: Gatekeeper → ``POST /labels``. One line per image with the labels read from the image config, or the error. Gatekeeper caches provider responses for a few minutes, so a decision can be made without a new provider call."
W "* **Registry calls**: requests of the provider to ACR (manifest by tag or digest, config blob). Shows which digest was actually read."
W "* **Gatekeeper admission controller**: ``gatekeeper-controller`` pods (``--log-denies``). Only denials are logged; an admitted request has no Gatekeeper log line."
W "* **Kubernetes events**: events of the test namespace(s) during the use case (kubelet pulls, ReplicaSet ``FailedCreate``...)."
W "* Times are UTC (node clock). Each use case only shows log lines between its start and end; Pod names identify the request."
W
foreach ($c in $Cases) {
    W "## $($c.Id)"; W
    W "### $($c.Title) - $(if ($c.Result -eq 'PASS') { '✅ PASS' } else { '❌ FAIL' })"; W
    W "* **Goal**: $($c.Goal)"
    W "* **Expected**: $($c.Expected)"
    W "* **Actual**: $($c.Actual)"
    W ("* **Window**: {0:HH:mm:ss}Z - {1:HH:mm:ss}Z" -f $c.Start.UtcDateTime, $c.End.UtcDateTime); W
    Write-Block "Commands and output" $c.Commands "no command"
    Write-Block "Mutation webhook (image-digest-pinning, /mutate)" $c.Logs.Mutation "no admission request reached the mutating webhook"
    Write-Block "External data provider (Gatekeeper → /labels)" $c.Logs.External "no external data call (no admission check, or Gatekeeper cache hit)"
    if ($c.Logs.Other.Count) { Write-Block "Other provider logs" $c.Logs.Other "" }
    Write-Block "Gatekeeper admission controller" $c.Logs.Gatekeeper "no denial logged (Gatekeeper only logs denials)"
    foreach ($k in $c.Extra.Keys) { Write-Block $k $c.Extra[$k] "no log line" }
    if ($c.Namespaces.Count) { Write-Block "Kubernetes events ($($c.Namespaces -join ', '))" $c.Logs.Events "no event" }
    if ($c.Logs.Registry.Count) {
        W "<details><summary>Registry calls by the provider ($($c.Logs.Registry.Count))</summary>"; W
        W '```text'; $c.Logs.Registry | ForEach-Object { W $_ }; W '```'; W "</details>"; W
    }
}
W "## Offline tests"; W
W "**Provider unit tests** (``python -m pytest provider``)"; W; W '```text'; W $unit; W '```'; W
W "**Rego tests with mocked external data** (``python scripts/test-rego.py``)"; W; W '```text'; W $rego; W '```'
$sb.ToString() | Set-Content -Path $ReportPath -Encoding utf8

$Cases | Format-Table Id, Result, Title, Actual -AutoSize
Write-Host "$passed/$($Cases.Count) use cases passed. Report: $ReportPath" -ForegroundColor $(if ($passed -eq $Cases.Count) { "Green" } else { "Red" })
exit ($Cases.Count - $passed)
