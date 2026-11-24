# Manual installation

This guide installs everything step by step with `az`, `kubectl` and standard command-line tools, without the PowerShell
scripts of [scripts/](../scripts). It produces the same result as `setup-azure.ps1`, `build-provider.ps1`,
`deploy-provider.ps1`, `deploy-policy.ps1` and `build-test-images.ps1`. See the [README](../README.md) for how the solution works.

The commands are written for **bash** and run as is in [Azure Cloud Shell](https://shell.azure.com), Linux, macOS and WSL.
Run them from the root of a clone of this repository.

## Contents

1. [Prerequisites](#1-prerequisites)
2. [Variables](#2-variables)
3. [Cluster prerequisites and Azure Policy add-on](#3-cluster-prerequisites-and-azure-policy-add-on)
4. [Managed identity of the provider](#4-managed-identity-of-the-provider)
5. [Provider image](#5-provider-image)
6. [TLS certificates](#6-tls-certificates)
7. [Provider deployment](#7-provider-deployment)
8. [Digest pinning webhook](#8-digest-pinning-webhook)
9. [Azure Policy definitions and assignments](#9-azure-policy-definitions-and-assignments)
10. [Test images](#10-test-images)
11. [Verification](#11-verification)
12. [Troubleshooting](#12-troubleshooting)
13. [Day-2 operations](#13-day-2-operations)
14. [Uninstall](#14-uninstall)

## 1. Prerequisites

| Tool | Used for |
|---|---|
| Azure CLI 2.60+ | AKS, ACR, identity, Azure Policy |
| `kubectl` (+ `kubelogin` for Entra ID clusters) | Kubernetes resources |
| `openssl` 1.1.1+ | TLS certificates (or Python 3 with `cryptography` and [scripts/gen-certs.py](../scripts/gen-certs.py)) |
| `envsubst` (gettext), `jq`, `base64`, `curl` | Rendering the manifests and policy files, checks |
| Python 3 with `httpx` (optional) | Multi-arch test image only ([scripts/create-index.py](../scripts/create-index.py)) |

No local Docker is needed: images are built in the registry with ACR Tasks.

Azure permissions:

* On the cluster: `Azure Kubernetes Service Contributor` (add-on) and cluster-admin in Kubernetes
  (e.g. `Azure Kubernetes Service RBAC Cluster Admin`).
* On the registry: run ACR Tasks, push and lock images, create role assignments (setup only, e.g. `Owner` or
  `Role Based Access Control Administrator`).
* In the subscription: create policy definitions; on the cluster: create policy assignments (`Resource Policy Contributor`).
* In the resource group of the identity: `Managed Identity Contributor`.

## 2. Variables

Set your values once per shell session. All later commands use them.

```bash
# --- Your environment -----------------------------------------------------------------------------------------
export SUBSCRIPTION_ID="<subscription-id>"
export AKS_RESOURCE_GROUP="<aks-resource-group>"
export AKS_CLUSTER_NAME="<aks-cluster-name>"
export ACR_NAME="<acr-name>"                      # without .azurecr.io
export IDENTITY_NAME="id-image-label-provider"
export IDENTITY_RESOURCE_GROUP="$AKS_RESOURCE_GROUP"
export PROVIDER_IMAGE_TAG="1.2.0"
# Namespaces running images that must not be checked, comma-separated (e.g. an ingress controller using public images).
export EXTRA_EXCLUDED_NAMESPACES=""

# --- Derived values -------------------------------------------------------------------------------------------
export ACR_SERVER="$ACR_NAME.azurecr.io"
export ALLOWED_REGISTRIES="$ACR_SERVER"           # comma-separated list of registries whose images may run
export PROVIDER_NS="image-label-provider"         # fixed: used by the manifests and the federated credential
# Excluded namespaces as a JSON array. image-label-provider must always be excluded (the provider cannot depend on itself).
export EXCLUDED_NAMESPACES=$(echo "kube-system,gatekeeper-system,azure-arc,$PROVIDER_NS,$EXTRA_EXCLUDED_NAMESPACES" |
  jq -Rc 'split(",") | map(select(length > 0))')
echo "$EXCLUDED_NAMESPACES"
```

Select the subscription and get the cluster credentials:

```bash
az login
az account set --subscription "$SUBSCRIPTION_ID"
az aks get-credentials -g "$AKS_RESOURCE_GROUP" -n "$AKS_CLUSTER_NAME" --overwrite-existing
export AKS_ID=$(az aks show -g "$AKS_RESOURCE_GROUP" -n "$AKS_CLUSTER_NAME" --query id -o tsv)
export ACR_ID=$(az acr show -n "$ACR_NAME" --query id -o tsv)
kubectl get nodes
```

## 3. Cluster prerequisites and Azure Policy add-on

The provider authenticates to the registry with workload identity, which needs the cluster's OIDC issuer:

```bash
az aks show -g "$AKS_RESOURCE_GROUP" -n "$AKS_CLUSTER_NAME" \
  --query "{oidc:oidcIssuerProfile.enabled, workloadIdentity:securityProfile.workloadIdentity.enabled, azurePolicy:addonProfiles.azurepolicy.enabled}" -o table

# Only if oidc or workloadIdentity is not true:
az aks update -g "$AKS_RESOURCE_GROUP" -n "$AKS_CLUSTER_NAME" --enable-oidc-issuer --enable-workload-identity
```

Enable the Azure Policy add-on (it installs Gatekeeper in `gatekeeper-system`, with external data enabled):

```bash
az aks enable-addons -g "$AKS_RESOURCE_GROUP" -n "$AKS_CLUSTER_NAME" -a azure-policy

kubectl get pods -n gatekeeper-system
kubectl get crd providers.externaldata.gatekeeper.sh constrainttemplates.templates.gatekeeper.sh
```

Before enforcing anything, list the running images that do not come from an allowed registry. Their namespaces must be
excluded (set `EXTRA_EXCLUDED_NAMESPACES`, then re-run the `EXCLUDED_NAMESPACES` line of step 2), otherwise their Pods
will be rejected the next time they are recreated:

```bash
kubectl get pods -A -o json | jq -r --argjson excluded "$EXCLUDED_NAMESPACES" '.items[]
  | .metadata.namespace as $ns | select($excluded | index($ns) | not)
  | (.spec.containers + (.spec.initContainers // []))[] | "\($ns)\t\(.image)"' |
  awk -F'\t' -v registry="$ACR_SERVER/" 'index($2, registry) != 1' | sort -u
```

Expected: no output. Each namespace listed must be added to `EXTRA_EXCLUDED_NAMESPACES` (or its images moved to the
registry).

## 4. Managed identity of the provider

User-assigned managed identity with `AcrPull` on the registry, federated with the provider's Kubernetes service account:

```bash
LOCATION=$(az aks show -g "$AKS_RESOURCE_GROUP" -n "$AKS_CLUSTER_NAME" --query location -o tsv)
OIDC_ISSUER=$(az aks show -g "$AKS_RESOURCE_GROUP" -n "$AKS_CLUSTER_NAME" --query oidcIssuerProfile.issuerUrl -o tsv)

az identity create -g "$IDENTITY_RESOURCE_GROUP" -n "$IDENTITY_NAME" -l "$LOCATION"
export IDENTITY_CLIENT_ID=$(az identity show -g "$IDENTITY_RESOURCE_GROUP" -n "$IDENTITY_NAME" --query clientId -o tsv)
IDENTITY_PRINCIPAL_ID=$(az identity show -g "$IDENTITY_RESOURCE_GROUP" -n "$IDENTITY_NAME" --query principalId -o tsv)

# A new identity can take a minute to replicate in Entra ID: retry if the assignment fails with "principal not found".
az role assignment create --assignee-object-id "$IDENTITY_PRINCIPAL_ID" --assignee-principal-type ServicePrincipal \
  --role AcrPull --scope "$ACR_ID"

az identity federated-credential create -g "$IDENTITY_RESOURCE_GROUP" --identity-name "$IDENTITY_NAME" \
  -n image-label-provider --issuer "$OIDC_ISSUER" \
  --subject "system:serviceaccount:$PROVIDER_NS:image-label-provider" --audiences api://AzureADTokenExchange
```

## 5. Provider image

Build the provider image with ACR Tasks, then lock the tag so it cannot be overwritten:

```bash
az acr build -r "$ACR_NAME" -t "image-label-provider:$PROVIDER_IMAGE_TAG" provider/

az acr repository update -n "$ACR_NAME" --image "image-label-provider:$PROVIDER_IMAGE_TAG" \
  --write-enabled false --delete-enabled false

PROVIDER_DIGEST=$(az acr repository show -n "$ACR_NAME" --image "image-label-provider:$PROVIDER_IMAGE_TAG" --query digest -o tsv)
# The provider namespace is excluded from pinning, so the provider image is pinned here.
export PROVIDER_IMAGE="$ACR_SERVER/image-label-provider:$PROVIDER_IMAGE_TAG@$PROVIDER_DIGEST"
echo "$PROVIDER_IMAGE"
```

## 6. TLS certificates

The API server (mutating webhook) and Gatekeeper (external data, TLS 1.3 required) call the provider over HTTPS. Create a
private CA and a server certificate for the provider's Service. The `.certs/` folder is git-ignored; keep `ca.key` safe.

```bash
mkdir -p .certs && cd .certs
SVC=image-label-provider

# CA (10 years)
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out ca.key
openssl req -x509 -new -key ca.key -sha256 -days 3650 -subj "/CN=$SVC-ca" \
  -addext "basicConstraints=critical,CA:TRUE,pathlen:0" \
  -addext "keyUsage=critical,keyCertSign,cRLSign,digitalSignature" -out ca.crt

# Server certificate (1 year) for the Service DNS names
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out tls.key
openssl req -new -key tls.key -subj "/CN=$SVC.$PROVIDER_NS" -out tls.csr
cat > tls.ext <<EOF
basicConstraints=critical,CA:FALSE
extendedKeyUsage=serverAuth
subjectAltName=DNS:$SVC,DNS:$SVC.$PROVIDER_NS,DNS:$SVC.$PROVIDER_NS.svc,DNS:$SVC.$PROVIDER_NS.svc.cluster.local
EOF
openssl x509 -req -in tls.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 365 -sha256 -extfile tls.ext -out tls.crt
rm -f tls.csr tls.ext ca.srl

openssl verify -CAfile ca.crt tls.crt
cd ..

export CA_BUNDLE=$(base64 < .certs/ca.crt | tr -d '\n')
```

Alternative with Python: `python3 scripts/gen-certs.py .certs` (requires the `cryptography` package), then the
`CA_BUNDLE` line.

## 7. Provider deployment

[deploy/provider.yaml](../deploy/provider.yaml) contains the namespace, the service account (workload identity), the
Deployment (2 replicas), the Service, a PodDisruptionBudget and the Gatekeeper external data `Provider`. Its `${...}`
placeholders are filled from the variables:

```bash
kubectl create namespace "$PROVIDER_NS" --dry-run=client -o yaml | kubectl apply -f -
kubectl -n "$PROVIDER_NS" create secret tls image-label-provider-tls \
  --cert .certs/tls.crt --key .certs/tls.key --dry-run=client -o yaml | kubectl apply -f -

envsubst '${IDENTITY_CLIENT_ID} ${PROVIDER_IMAGE} ${ALLOWED_REGISTRIES} ${CA_BUNDLE}' < deploy/provider.yaml | kubectl apply -f -

kubectl -n "$PROVIDER_NS" rollout status deployment/image-label-provider --timeout=180s
kubectl get providers.externaldata.gatekeeper.sh image-label-provider
```

Check that the provider reads labels from the registry (here the provider image itself, which carries compliant labels):

```bash
kubectl -n "$PROVIDER_NS" port-forward svc/image-label-provider 18443:443 >/dev/null &
sleep 3
curl -sk https://localhost:18443/labels -H "Content-Type: application/json" \
  -d "{\"apiVersion\":\"externaldata.gatekeeper.sh/v1beta1\",\"kind\":\"ProviderRequest\",\"request\":{\"keys\":[\"$ACR_SERVER/image-label-provider:$PROVIDER_IMAGE_TAG\",\"nginx:1.27\"]}}" | jq
kill %1
```

Expected: the labels of the provider image for the first key, `registry 'docker.io' is not allowed` for the second.

## 8. Digest pinning webhook

Register the mutating webhook only once the provider is ready: it uses `failurePolicy: Fail`, so Pods in scope are
rejected while the provider is unavailable.

```bash
envsubst '${CA_BUNDLE} ${EXCLUDED_NAMESPACES}' < deploy/mutating-webhook.yaml | kubectl apply -f -
```

Check with a server-side dry run (runs the admission webhooks, creates nothing):

```bash
kubectl run pin-check --image "$ACR_SERVER/image-label-provider:$PROVIDER_IMAGE_TAG" \
  --dry-run=server -o jsonpath='{.spec.containers[0].image}{"\n"}'
```

Expected: `<registry>.azurecr.io/image-label-provider:<tag>@sha256:<digest>`.

## 9. Azure Policy definitions and assignments

The add-on only accepts ConstraintTemplates delivered by Azure Policy (`kubectl apply` of a template is rejected). Each
custom definition embeds its ConstraintTemplate in base64. The label rules come from
[policy/label-rules.json](../policy/label-rules.json).

| Definition | Template | Effect |
|---|---|---|
| `aks-image-required-labels` | [constraint-template.yaml](../policy/constraint-template.yaml) | `Deny` at admission: digest required, labels checked |
| `aks-running-image-labels` | [running-images-template.yaml](../policy/running-images-template.yaml) | `Audit` of running Pods every 10 minutes |

Deploy the webhook (step 8) before this step: the admission policy denies images that are not referenced by digest.

```bash
create_policy() {  # name, definition file, template file, display name, effect, excluded namespaces (JSON)
  local name=$1 definition=$2 template=$3 display=$4 effect=$5 excluded=$6 tmp
  tmp=$(mktemp -d)
  jq --arg b64 "$(base64 < "policy/$template" | tr -d '\n')" \
    '.policyRule.then.details.templateInfo.content = $b64' "policy/$definition" > "$tmp/definition.json"
  jq '.policyRule' "$tmp/definition.json" > "$tmp/rules.json"
  jq '.parameters' "$tmp/definition.json" > "$tmp/params.json"
  az policy definition create --name "$name" --mode Microsoft.Kubernetes.Data --display-name "$display" \
    --metadata category=Kubernetes --rules "$tmp/rules.json" --params "$tmp/params.json" --query id -o tsv

  jq -n --arg effect "$effect" --argjson excluded "$excluded" --slurpfile rules policy/label-rules.json \
    '{effect: {value: $effect}, excludedNamespaces: {value: $excluded}, labelRules: {value: $rules[0]}}' > "$tmp/assign.json"
  az policy assignment create --name "$name" --scope "$AKS_ID" --policy "$name" \
    --display-name "$display" --params "$tmp/assign.json" --query id -o tsv
  rm -rf "$tmp"
}

create_policy aks-image-required-labels policy-definition.json constraint-template.yaml \
  "Kubernetes cluster container images must have the required labels" Deny "$EXCLUDED_NAMESPACES"

create_policy aks-running-image-labels running-images-policy-definition.json running-images-template.yaml \
  "Kubernetes running container images must match the admitted digest and have the required labels" Audit "$EXCLUDED_NAMESPACES"
```

Use effect `Audit` instead of `Deny` for the first assignment to only report non-compliant Pods.

The add-on pulls assignments from Azure Policy every ~15 minutes. Wait until both templates and constraints exist:

```bash
kubectl get constrainttemplates
kubectl get k8simagerequiredlabels,k8simagerunninglabels \
  -o custom-columns=KIND:.kind,NAME:.metadata.name,ACTION:.spec.enforcementAction,EXCLUDED:.spec.match.excludedNamespaces
```

Expected: `k8simagerequiredlabels` and `k8simagerunninglabels`; enforcement actions `deny` and `dryrun` (audit).

## 10. Test images

Build the test images of [test-images/](../test-images) with ACR Tasks and lock their tags:

```bash
for name in good missing-label bad-value empty-value no-labels; do
  az acr build -r "$ACR_NAME" -t "labeltest/$name:1.0" -f "test-images/Dockerfile.$name" --no-logs test-images/
done
# Labels inherited from the base image
az acr build -r "$ACR_NAME" -t labeltest/good-inherited:1.0 -f test-images/Dockerfile.inherited \
  --build-arg "BASE_IMAGE=$ACR_SERVER/labeltest/good:1.0" --no-logs test-images/
# Public multi-arch image without labels
az acr import -n "$ACR_NAME" --source mcr.microsoft.com/cbl-mariner/busybox:2.0 -t labeltest/imported-busybox:2.0

for image in good missing-label bad-value empty-value no-labels good-inherited; do
  az acr repository update -n "$ACR_NAME" --image "labeltest/$image:1.0" --write-enabled false --delete-enabled false -o none
done
az acr repository update -n "$ACR_NAME" --image labeltest/imported-busybox:2.0 --write-enabled false --delete-enabled false -o none
```

Optional multi-arch image with compliant labels (one build per platform, then a manifest list, with Python and `httpx`):

```bash
az acr build -r "$ACR_NAME" -t labeltest/good-multiarch:amd64 -f test-images/Dockerfile.good --platform linux/amd64 --no-logs test-images/
az acr build -r "$ACR_NAME" -t labeltest/good-multiarch:arm64 -f test-images/Dockerfile.good --platform linux/arm64 --no-logs test-images/
python3 scripts/create-index.py "$ACR_SERVER" labeltest/good-multiarch 1.0 amd64=linux/amd64 arm64=linux/arm64
```

| Image | Labels | Expected |
|---|---|---|
| `labeltest/good:1.0` | all required labels, allowed values | admitted |
| `labeltest/good-inherited:1.0` | inherited from `good` | admitted |
| `labeltest/good-multiarch:1.0` | manifest list, compliant labels | admitted |
| `labeltest/missing-label:1.0` | `com.contoso.classification` missing | denied |
| `labeltest/bad-value:1.0` | `com.contoso.team=marketing` | denied |
| `labeltest/empty-value:1.0` | `org.opencontainers.image.source=""` | denied |
| `labeltest/no-labels:1.0`, `labeltest/imported-busybox:2.0` | none | denied |

## 11. Verification

Server-side dry runs go through the mutating webhook and Gatekeeper without creating anything:

```bash
kubectl create namespace labeltest

# Compliant: admitted, image pinned to its digest
kubectl -n labeltest run good --image "$ACR_SERVER/labeltest/good:1.0" --dry-run=server -o jsonpath='{.spec.containers[0].image}{"\n"}'

# Non-compliant: denied with the reason
kubectl -n labeltest run bad --image "$ACR_SERVER/labeltest/bad-value:1.0" --dry-run=server
kubectl -n labeltest run nolabels --image "$ACR_SERVER/labeltest/no-labels:1.0" --dry-run=server
kubectl -n labeltest run hub --image docker.io/library/nginx:1.27 --dry-run=server
```

Expected output (abbreviated):

```text
<registry>.azurecr.io/labeltest/good:1.0@sha256:...
Error from server (Forbidden): admission webhook "validation.gatekeeper.sh" denied the request: [azurepolicy-k8simagerequiredlabels-...] image <.../labeltest/bad-value:1.0@sha256:...> denied: label 'com.contoso.team' has value 'marketing', allowed values are ["payments", "platform", "data"]
... image <.../labeltest/no-labels:1.0@sha256:...> denied: required label 'com.contoso.classification' is missing or empty
... image <docker.io/library/nginx:1.27> denied: image must be referenced by digest (repo@sha256:...); it was not pinned by the image-digest-pinning webhook
```

A Deployment with a non-compliant image is created, but its ReplicaSet cannot create Pods:

```bash
kubectl -n labeltest create deployment bad --image "$ACR_SERVER/labeltest/bad-value:1.0"
kubectl -n labeltest get events --field-selector reason=FailedCreate
```

Tag moved after admission: the running Pod keeps the checked digest, a new Pod is checked against the new digest.

```bash
# Unlocked scratch tag pointing to the compliant image
az acr import -n "$ACR_NAME" --source "$ACR_SERVER/labeltest/good:1.0" -t labeltest/retag:1.0 --force
kubectl -n labeltest create deployment retag --image "$ACR_SERVER/labeltest/retag:1.0"
kubectl -n labeltest rollout status deployment/retag
kubectl -n labeltest get pods -l app=retag -o jsonpath='{.items[0].spec.containers[0].image}{"\n"}'   # pinned digest

# Move the tag to the non-compliant image
az acr import -n "$ACR_NAME" --source "$ACR_SERVER/labeltest/bad-value:1.0" -t labeltest/retag:1.0 --force
kubectl -n labeltest get pods -l app=retag -o jsonpath='{.items[0].spec.containers[0].image}{"\n"}'   # unchanged
kubectl -n labeltest scale deployment retag --replicas=2
kubectl -n labeltest get events --field-selector reason=FailedCreate                                  # new Pod denied
```

Clean up:

```bash
kubectl delete namespace labeltest
az acr repository delete -n "$ACR_NAME" --repository labeltest/retag --yes
```

The full end-to-end suite with logs per use case is `./scripts/run-tests.ps1` (PowerShell 7, see the README).

## 12. Troubleshooting

```bash
# Provider: one line per pinning (mutate ...) and per label lookup (external-data ...)
kubectl -n "$PROVIDER_NS" logs -l app=image-label-provider --prefix --tail=50

# Gatekeeper denials
kubectl -n gatekeeper-system logs -l control-plane=controller-manager --tail=500 | grep '"event_type":"violation"'

# ConstraintTemplate compilation errors and constraint status
kubectl get constrainttemplate k8simagerequiredlabels -o jsonpath='{.status.byPod[*].errors}{"\n"}'
kubectl get k8simagerequiredlabels -o jsonpath='{.items[0].status.byPod[*].enforced}{"\n"}'

# Runtime audit results (refreshed every 10 minutes)
kubectl get k8simagerunninglabels -o jsonpath='{range .items[*].status.violations[*]}{.namespace}/{.name}: {.message}{"\n"}{end}'

# Azure Policy compliance
az policy state summarize --resource "$AKS_ID" \
  --query "policyAssignments[].{assignment:policyAssignmentId, nonCompliant:results.nonCompliantResources}" -o table

# Workload identity of the provider (AZURE_CLIENT_ID and AZURE_FEDERATED_TOKEN_FILE must be injected)
kubectl -n "$PROVIDER_NS" get pod -l app=image-label-provider -o jsonpath='{.items[0].spec.containers[0].env[*].name}{"\n"}'
```

| Symptom | Likely cause |
|---|---|
| `failed calling webhook "pin-image-digest..."` | Provider not running or not ready (`kubectl -n image-label-provider get pods`) |
| `image label verification is unavailable` | Gatekeeper cannot reach the provider: TLS (`caBundle` of the `Provider`), Service, network policy |
| `cannot get pull token` / `access denied by registry` | Missing `AcrPull`, wrong federated credential subject or issuer |
| `registry '...' is not allowed` | Registry missing from `ALLOWED_REGISTRIES` |
| `image must be referenced by digest` for an image of the registry | The webhook could not pin it (provider log line `mutate not-pinned`), or the namespace is excluded from the webhook but not from the policy |
| Policy not enforced | Assignment not synced yet (~15 minutes) or namespace excluded |

## 13. Day-2 operations

**Change the label rules**: edit [policy/label-rules.json](../policy/label-rules.json) and run `create_policy` (step 9)
again for both assignments; the existing assignments are updated in place. Allow ~15 minutes for the sync.

**Exclude a namespace**: update `EXTRA_EXCLUDED_NAMESPACES` and `EXCLUDED_NAMESPACES` (step 2), then re-apply the
webhook (step 8) and both assignments (step 9). Webhook and policy exclusions must stay consistent.

**New provider version**: set a new `PROVIDER_IMAGE_TAG`, then repeat steps 5 and 7 (tags are locked, existing tags
cannot be rebuilt).

**Rotate the certificates** (the server certificate is valid one year):

```bash
rm -rf .certs   # then repeat step 6
kubectl -n "$PROVIDER_NS" create secret tls image-label-provider-tls \
  --cert .certs/tls.crt --key .certs/tls.key --dry-run=client -o yaml | kubectl apply -f -
envsubst '${IDENTITY_CLIENT_ID} ${PROVIDER_IMAGE} ${ALLOWED_REGISTRIES} ${CA_BUNDLE}' < deploy/provider.yaml | kubectl apply -f -
envsubst '${CA_BUNDLE} ${EXCLUDED_NAMESPACES}' < deploy/mutating-webhook.yaml | kubectl apply -f -
kubectl -n "$PROVIDER_NS" rollout restart deployment/image-label-provider
```

**Lock released images in your pipelines**:
`az acr repository update -n "$ACR_NAME" --image <repo>:<tag> --write-enabled false --delete-enabled false`.
Locks reject pushes but not `az acr import --force`: restrict import rights (Contributor/Owner) on the registry.

## 14. Uninstall

The order matters: the webhook fails closed and the admission policy denies Pods when the provider is missing.

```bash
# 1. Stop pinning (otherwise Pod creation fails once the provider is gone)
kubectl delete mutatingwebhookconfiguration image-digest-pinning

# 2. Remove the policies, then wait until the add-on removed the templates (~15 minutes)
for name in aks-image-required-labels aks-running-image-labels; do
  az policy assignment delete --name "$name" --scope "$AKS_ID"
  az policy definition delete --name "$name"
done
kubectl get constrainttemplates   # must no longer list k8simagerequiredlabels / k8simagerunninglabels

# 3. Provider
kubectl delete providers.externaldata.gatekeeper.sh image-label-provider
kubectl delete namespace "$PROVIDER_NS"

# 4. Identity (deleting the identity also deletes its federated credential)
az role assignment delete --assignee "$(az identity show -g "$IDENTITY_RESOURCE_GROUP" -n "$IDENTITY_NAME" --query principalId -o tsv)" \
  --role AcrPull --scope "$ACR_ID"
az identity delete -g "$IDENTITY_RESOURCE_GROUP" -n "$IDENTITY_NAME"

# 5. Optional: Azure Policy add-on, test images (unlock before deleting), local certificates
az aks disable-addons -g "$AKS_RESOURCE_GROUP" -n "$AKS_CLUSTER_NAME" -a azure-policy
for repo in $(az acr repository list -n "$ACR_NAME" -o tsv | grep '^labeltest/'); do
  az acr repository update -n "$ACR_NAME" --repository "$repo" --write-enabled true --delete-enabled true -o none
  for tag in $(az acr repository show-tags -n "$ACR_NAME" --repository "$repo" -o tsv); do
    az acr repository update -n "$ACR_NAME" --image "$repo:$tag" --write-enabled true --delete-enabled true -o none
  done
  az acr repository delete -n "$ACR_NAME" --repository "$repo" --yes
done
rm -rf .certs
```
