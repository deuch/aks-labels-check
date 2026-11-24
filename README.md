# AKS image label enforcement (Gatekeeper external data + Azure Policy)

Blocks the creation of Pods in AKS whose container images (from Azure Container Registry) do not carry the required
Dockerfile `LABEL`s with allowed values, and guarantees that the image checked at admission is the image the
kubelet runs, even if the tag is moved later.

## Why external data

Gatekeeper's policies (Rego) only see the Pod spec (`image: acr/app:1.0`). Image labels live in the image *config*
in the registry, so Gatekeeper calls an **external data provider** during admission. Here that provider is a small
Python service that reads the labels from ACR. The Azure Policy add-on runs Gatekeeper with `--enable-external-data=true`.

## Why digest pinning

A tag is looked up twice: by the admission check and, later, by the kubelet at every pull, including container
restarts with `imagePullPolicy: Always`, which go through no admission at all. A digest (`@sha256:…`) is the hash of
the manifest, which references the config (labels) and layers by hash; the container runtime verifies it on pull.
So the check is only reliable when the Pod references a digest.

## How it works

Components:

* **image-label-provider** (Python, namespace `image-label-provider`, Workload Identity with `AcrPull`) exposes two endpoints:
  `/mutate`, the mutating webhook `image-digest-pinning` (`failurePolicy: Fail`), and `/labels`, the Gatekeeper external
  data provider. It reads the registry with the OCI distribution API: manifest (multi-arch aware), then config blob, then labels.
* **Gatekeeper** (Azure Policy add-on) evaluates two Azure Policy assignments: `aks-image-required-labels` (Deny, at
  admission) and `aks-running-image-labels` (Audit, every 10 minutes on running Pods).

### Flow

```mermaid
flowchart TD
    A["Pod CREATE / UPDATE<br/>kubectl, ReplicaSet controller, kubectl debug"] --> B{"Namespace<br/>excluded?"}
    B -- yes --> Z["Admitted unchanged<br/>no pinning, no label check"]
    B -- no --> C["Mutating webhook image-digest-pinning<br/>POST /mutate"]
    C --> D{"Provider<br/>reachable?"}
    D -- no --> R1["Rejected<br/>failurePolicy: Fail"]
    D -- yes --> E{"Image tag from an allowed<br/>registry and found?"}
    E -- yes --> F["Rewritten to<br/>repo:tag@sha256:digest"]
    E -- "no, or already a digest" --> G["Left unchanged"]
    F --> H["Gatekeeper validation<br/>aks-image-required-labels (Deny)"]
    G --> H
    H --> I{"Every image referenced<br/>by digest?"}
    I -- no --> R2["Denied<br/>image must be referenced by digest"]
    I -- yes --> J["external_data: POST /labels<br/>provider reads manifest + config blob"]
    J --> K{"Lookup OK and every required<br/>label present with an allowed value?"}
    K -- no --> R3["Denied with the reason<br/>missing, empty, value not allowed, lookup error"]
    K -- yes --> L["Admitted with digests"]
    H -. "Gatekeeper unavailable<br/>(add-on webhook: failurePolicy Ignore)" .-> L
    L --> M["kubelet pulls the digest<br/>same content on every restart and node"]
    M --> N["Gatekeeper audit every 10 min<br/>aks-running-image-labels (Audit)"]
    N --> O{"Running digest (imageID) = admitted<br/>digest, and labels compliant?"}
    O -- yes --> Q["Compliant"]
    O -- no --> P["Violation reported<br/>Azure Policy compliance"]

    classDef deny fill:#fde2e1,stroke:#c0392b,color:#000
    classDef allow fill:#e3f6e5,stroke:#2e7d32,color:#000
    class R1,R2,R3,P deny
    class L,Q allow
```

### Sequence

```mermaid
sequenceDiagram
    autonumber
    actor U as User / CI
    participant API as API server
    participant C as Deployment and<br/>ReplicaSet controllers
    participant MW as image-label-provider<br/>/mutate
    participant GK as Gatekeeper<br/>(Azure Policy add-on)
    participant PR as image-label-provider<br/>/labels
    participant ACR as Azure Container<br/>Registry
    participant K as kubelet

    U->>API: apply Deployment (image repo:1.0)
    API-->>C: Deployment stored
    C->>API: create Pod (image repo:1.0)

    rect rgba(120, 160, 220, 0.12)
    Note over API,ACR: Mutating admission - pin the tag to a digest
    API->>MW: AdmissionReview (mutating)
    MW->>ACR: GET manifest repo:1.0 (Entra token via Workload Identity)
    ACR-->>MW: manifest, hash computed: sha256:D
    MW-->>API: JSONPatch image = repo:1.0@sha256:D
    end

    rect rgba(120, 200, 140, 0.12)
    Note over API,ACR: Validating admission - check the labels of that digest
    API->>GK: AdmissionReview (validating)
    GK->>GK: Rego - every image referenced by digest?
    GK->>PR: ProviderRequest keys = repo:1.0@sha256:D (TLS 1.3)
    PR->>ACR: GET manifest sha256:D (linux/amd64 entry if multi-arch index)
    PR->>ACR: GET config blob
    ACR-->>PR: image config with Labels (hash verified)
    PR-->>GK: ProviderResponse - labels, or error
    GK->>GK: Rego - required labels present, values allowed?
    end

    alt compliant
        GK-->>API: allowed
        API-->>C: Pod created
        K->>ACR: pull repo@sha256:D
    else non-compliant, or lookup error
        GK-->>API: denied with the reason
        API-->>C: Forbidden, FailedCreate event on the ReplicaSet
    end

    Note over ACR: Later, the tag repo:1.0 is moved to sha256:X
    K->>ACR: container restart - pull repo@sha256:D again (no admission request)
    Note over K: Still runs the content that was checked

    loop Every 10 minutes
        GK->>API: list running Pods (audit)
        GK->>PR: keys = spec digests + status imageID
        PR->>ACR: manifests and config blobs
        PR-->>GK: labels, index manifests
        GK->>GK: imageID = admitted digest? labels compliant?
    end
```

| Layer | What it protects against |
|---|---|
| Digest pinning at admission ([provider/app.py](provider/app.py) `/mutate`, [deploy/mutating-webhook.yaml](deploy/mutating-webhook.yaml)) | Tag moved between the check and the pull, container restarts, rescheduling, Gatekeeper response cache |
| Digest required by the policy ([policy/constraint-template.yaml](policy/constraint-template.yaml)) | Webhook bypassed or misconfigured (tags are denied) |
| Locked tags in ACR ([scripts/build-test-images.ps1](scripts/build-test-images.ps1)) | Released tags being overwritten by a push (for every consumer, not only this cluster); does not stop `az acr import` |
| Runtime audit ([policy/running-images-template.yaml](policy/running-images-template.yaml)) | Detects what is actually running: digest different from the admitted one, non-compliant running image (excluded namespaces, Pods created before the policy) |

Notes:
* Pods keep the tag for readability (`repo:1.0@sha256:…`); the runtime ignores the tag when a digest is present.
* Deployments keep the tag in their template; each new Pod is pinned to the digest the tag points to *at creation time*
  and checked. A moved tag therefore only affects new Pods, which are checked again.
* Multi-arch images are pinned to the index digest. The kubelet reports the platform manifest digest in `imageID`;
  the audit accepts any manifest of the pinned index (`indexManifests` returned by the provider).
* Images the webhook cannot pin (registry not allowed, not found, registry error) are left unchanged and then denied
  by the policy with the reason.

The **rules** are defined in [policy/label-rules.json](policy/label-rules.json) and passed as an Azure Policy parameter
by `deploy-policy.ps1` (an empty `allowedValues` list accepts any non-empty value). The default rules, used by the test images:

| Label | Allowed values |
|---|---|
| `org.opencontainers.image.source` | any non-empty value |
| `com.contoso.team` | `payments`, `platform`, `data` |
| `com.contoso.classification` | `public`, `internal`, `confidential` |

If you change the rules, update the test Dockerfiles in `test-images/` accordingly.

## Layout

| Path | Content |
|---|---|
| `config.env.example` | Configuration template; copy to `config.env` (git-ignored) |
| `provider/` | Python external data provider + digest pinning webhook (FastAPI), Dockerfile, unit tests |
| `policy/` | ConstraintTemplates, Azure Policy custom definitions (admission Deny, runtime Audit), label rules |
| `deploy/provider.yaml` | Namespace, ServiceAccount (Workload Identity), Deployment, Service, PDB, Gatekeeper `Provider` |
| `deploy/mutating-webhook.yaml` | `MutatingWebhookConfiguration` pinning image tags to digests |
| `test-images/` | Dockerfiles with good / missing / bad / empty / no labels |
| `scripts/settings.ps1` | Loads the configuration; defines the excluded namespaces |
| `scripts/` | Setup, build, deploy and test scripts (PowerShell 7) |
| `docs/manual-install.md` | Step-by-step installation with `az` and `kubectl` only (bash), troubleshooting, day-2 operations, uninstall |
| `.github/workflows/ci.yml` | Unit tests and Rego tests on every push / pull request |

## Prerequisites

* An AKS cluster with the OIDC issuer and workload identity enabled
  (`az aks update -g <rg> -n <cluster> --enable-oidc-issuer --enable-workload-identity`).
* An Azure Container Registry. Your account needs to run ACR Tasks and to push/lock images (e.g. `AcrPush` and
  `Container Registry Tasks Contributor`), and to create role assignments on the registry (setup only).
* Azure Policy: rights to create policy definitions in the subscription and assignments on the cluster.
* PowerShell 7, Azure CLI, `kubectl` (with `kubelogin` for Entra ID clusters), Python 3.12+. No local Docker needed:
  images are built with ACR Tasks.

## Configuration

```powershell
Copy-Item config.env.example config.env    # then fill in config.env
az login
az account set --subscription <subscription-id>
az aks get-credentials -g <aks-resource-group> -n <aks-cluster-name>
```

| Variable | Required | Description |
|---|---|---|
| `AKS_RESOURCE_GROUP`, `AKS_CLUSTER_NAME` | yes | AKS cluster |
| `ACR_NAME` | yes | Registry name, without `.azurecr.io` |
| `AZURE_SUBSCRIPTION_ID` | no | Scripts stop if the Azure CLI uses another subscription |
| `IDENTITY_NAME`, `IDENTITY_RESOURCE_GROUP` | no | Managed identity of the provider (default `id-image-label-provider` in `AKS_RESOURCE_GROUP`) |
| `PROVIDER_IMAGE_TAG` | no | Provider image tag (default `1.2.0`); tags are locked, bump it to build a new version |
| `ALLOWED_REGISTRIES` | no | Comma-separated registries whose images may run (default `<ACR_NAME>.azurecr.io`) |
| `EXTRA_EXCLUDED_NAMESPACES` | no | Comma-separated namespaces excluded from pinning and checks (e.g. an ingress controller using public images) |

Every variable can also be set as an environment variable, which takes precedence over `config.env`.

## Setup

The scripts below automate the installation. To install everything by hand with `az` and `kubectl` commands (bash,
Azure Cloud Shell), follow [docs/manual-install.md](docs/manual-install.md) instead; it also covers troubleshooting,
day-2 operations and uninstallation.

```powershell
# 1. Azure Policy add-on, managed identity of the provider, AcrPull on the registry, federated credential
./scripts/setup-azure.ps1

# 2. Provider image (ACR Tasks, tag locked)
./scripts/build-provider.ps1

# 3. Provider + pinning webhook (generates a private CA + TLS certificate into .certs/)
./scripts/deploy-provider.ps1

# 4. Azure Policy definitions + assignments on the cluster (Deny at admission, Audit at runtime)
./scripts/deploy-policy.ps1            # -Effect Audit to only report at admission

# 5. Test images (ACR Tasks, tags locked) and end-to-end tests
./scripts/build-test-images.ps1
./scripts/run-tests.ps1
```

Deploy the webhook (step 3) before the policy (step 4): the policy denies Pods whose images are not referenced by digest,
and the webhook rejects Pods in scope while the provider is unavailable. Exclude the namespaces of workloads using
images from other registries (`EXTRA_EXCLUDED_NAMESPACES`) before step 3.
Azure Policy takes ~15 minutes to push a new or changed assignment to the cluster (`kubectl get constrainttemplates`).
ConstraintTemplates cannot be created with `kubectl` on an add-on managed cluster; they must come from Azure Policy.

## Testing

* `python -m pytest provider` – provider unit tests (labels, multi-arch, digest checks, pinning webhook).
* `python scripts/test-rego.py` – both Rego templates tested offline with OPA and a mocked `external_data`
  (fast feedback before a 15 minute policy rollout).
* `./scripts/query-provider.ps1` – shows the labels the deployed provider returns for each test image.
* `./scripts/run-tests.ps1` – 25 end-to-end use cases (about 30 minutes including the audit wait; `-SkipAudit` to skip it,
  `-KeepResources` to keep the test namespaces, `-Cleanup` to only clean up). It writes a Markdown report in `reports/` with,
  for every use case, the commands and their output, the mutation webhook logs, the external data provider logs and registry
  calls, the Gatekeeper admission (and audit) logs and the Kubernetes events recorded during the use case. Set `OPA=<path>` to
  include the Rego tests in the report.

| Use cases | Expected |
|---|---|
| UC01-04: compliant image by tag, labels inherited from the base image, multi-arch index, by digest | admitted, tag pinned to its current digest (digest kept as is) |
| UC05-09: missing label, disallowed value, empty value, no labels, imported image without labels | denied |
| UC10-11: image not found, registry not allowed (`docker.io`) | not pinned, denied |
| UC12-13: one good + one bad container, bad initContainer | denied |
| UC14: `kubectl set image` on a running Pod to a bad image (UPDATE) | denied, Pod keeps its image |
| UC15-16: ephemeral debug container (`kubectl debug`) with a bad / good image | denied / pinned and admitted |
| UC17: Deployment with a bad image | ReplicaSet `FailedCreate` |
| UC18-19: push to a locked tag / `az acr import --force` to a locked tag | rejected / moved (known gap, see notes) |
| UC20: Deployment from a mutable tag in `labeltest` and `labeltest-unprotected` | pinned / not pinned |
| UC21-22: tag moved to a bad image, container restart (`imagePullPolicy: Always`) | `labeltest` still runs the admitted digest (no admission call) / `labeltest-unprotected` runs the bad image |
| UC23: scale up after the tag move | new Pod pinned to the new digest and denied |
| UC24: provider scaled to 0 | Pod rejected (`failurePolicy: Fail`) |
| UC25: runtime audit | violation only for the `labeltest-unprotected` Pod |

Reports may contain environment names, digests and user names; `reports/` is git-ignored.

## Operational notes

* **Excluded namespaces** ([scripts/settings.ps1](scripts/settings.ps1), used by the webhook and the admission policy):
  `kube-system`, `gatekeeper-system`, `azure-arc`, `image-label-provider` (the provider must never depend on itself),
  the namespaces of `EXTRA_EXCLUDED_NAMESPACES` and `labeltest-unprotected` (demo of the gap, remove in production).
  The runtime audit excludes the same namespaces except `labeltest-unprotected`.
* **Fail closed**: the pinning webhook uses `failurePolicy: Fail` (10 s timeout): if the provider is down, Pods in scope
  are rejected. Provider errors are also denied by the Rego. Gatekeeper's own webhook is registered by the add-on with
  `failurePolicy: Ignore`: if Gatekeeper is down, pinned Pods are admitted without label check, and only the runtime
  audit reports them.
* **Tag locking and push rights**: lock released tags as the last pipeline step
  (`az acr repository update --image repo:tag --write-enabled false --delete-enabled false`) and restrict `AcrPush` to the
  CI identity. For per-repository push rights, switch the registry to
  ABAC repository permissions. Locking is defence in depth: correctness at admission comes from pinning.
* **Locks do not stop `az acr import`** (observed in testing, checked by `run-tests.ps1` UC19): a locked tag, or even a
  locked repository, rejects pushes, but `az acr import --force` (control-plane action
  `Microsoft.ContainerRegistry/registries/importImage/action`, included in Contributor/Owner) still moves the tag.
  Restrict who has import rights on the registry; running Pods stay protected by pinning in any case.
* **Untagged manifests**: after a tag move, running Pods still reference the previous digest. Do not purge untagged
  manifests that are in use (ACR retention / `acr purge --untagged`), otherwise new pulls of those Pods fail (fail safe).
* **TLS**: the provider certificate (`.certs/`, 1 year) is signed by a private CA whose bundle is in the `Provider` resource
  and in the `MutatingWebhookConfiguration`. Re-run `deploy-provider.ps1` after deleting `.certs/` to rotate. `CLIENT_CA_FILE`
  (mTLS) cannot be used together with the pinning webhook: the API server sends no client certificate.
* **Architectures**: the provider reads labels from `PLATFORMS=linux/amd64` (env var of the provider Deployment). For
  mixed node pools, list all platforms in preference order.
* **Audit**: Gatekeeper audit runs every 10 minutes and reports in-cluster
  (`kubectl get k8simagerunninglabels -o yaml`, `status.violations`) and in Azure Policy compliance (with some delay).
