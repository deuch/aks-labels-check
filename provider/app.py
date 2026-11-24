"""Image label provider for AKS admission control.

* ``POST /labels``: Gatekeeper external data provider. Keys are image references; for each image
  the provider resolves the manifest in the registry (multi-arch aware), downloads the image config
  blob and returns its ``config.Labels``. The policy decision (required labels, allowed values) is
  made by the Rego ConstraintTemplate, not here.
* ``POST /mutate``: Kubernetes mutating admission webhook pinning ``repo:tag`` images to
  ``repo:tag@sha256:<digest>`` so the image checked by the policy is exactly the image the kubelet
  pulls (and pulls again on container restarts), even if the tag is moved later.
"""

import base64
import hashlib
import json
import logging
import os
import re
import ssl
import threading
import time
from concurrent.futures import ThreadPoolExecutor

import httpx
from fastapi import FastAPI, Request
from fastapi.responses import JSONResponse
from starlette.concurrency import run_in_threadpool

API_VERSION = "externaldata.gatekeeper.sh/v1beta1"

OCI_INDEX = "application/vnd.oci.image.index.v1+json"
DOCKER_LIST = "application/vnd.docker.distribution.manifest.list.v2+json"
OCI_MANIFEST = "application/vnd.oci.image.manifest.v1+json"
DOCKER_MANIFEST = "application/vnd.docker.distribution.manifest.v2+json"
MANIFEST_ACCEPT = ", ".join([OCI_INDEX, DOCKER_LIST, OCI_MANIFEST, DOCKER_MANIFEST])

ALLOWED_REGISTRIES = {
    r.strip().lower() for r in os.getenv("ALLOWED_REGISTRIES", "").split(",") if r.strip()
}
# Ordered list of platforms to pick from a multi-arch index, e.g. "linux/amd64,linux/arm64".
PLATFORMS = [p.strip() for p in os.getenv("PLATFORMS", "linux/amd64").split(",") if p.strip()]
MAX_KEYS = int(os.getenv("MAX_KEYS", "64"))
HTTP_TIMEOUT = float(os.getenv("HTTP_TIMEOUT_SECONDS", "2.5"))
ACR_SCOPE = "https://containerregistry.azure.net/.default"

REPO_RE = re.compile(r"^[a-z0-9]+(?:(?:[._]|__|-+)[a-z0-9]+)*(?:/[a-z0-9]+(?:(?:[._]|__|-+)[a-z0-9]+)*)*$")
TAG_RE = re.compile(r"^[\w][\w.-]{0,127}$")
DIGEST_RE = re.compile(r"^sha256:[a-f0-9]{64}$")
REGISTRY_RE = re.compile(r"^[a-z0-9.-]+(?::[0-9]+)?$")

logging.basicConfig(level=os.getenv("LOG_LEVEL", "INFO"), format="%(asctime)s %(levelname)s %(message)s")
log = logging.getLogger("image-label-provider")


class ImageError(Exception):
    """Error reported to Gatekeeper for a single image (results in a denial)."""


def parse_image_ref(image: str) -> tuple[str, str, str]:
    """Split an image reference into (registry, repository, tag-or-digest)."""
    name = image.strip()
    if not name:
        raise ImageError("empty image reference")
    digest = tag = None
    if "@" in name:
        name, digest = name.split("@", 1)
    if ":" in name.rsplit("/", 1)[-1]:
        name, tag = name.rsplit(":", 1)
    first, _, rest = name.partition("/")
    if rest and ("." in first or ":" in first or first == "localhost"):
        registry, repo = first.lower(), rest
    else:
        registry, repo = "docker.io", name if "/" in name else f"library/{name}"
    if not REGISTRY_RE.match(registry) or not REPO_RE.match(repo):
        raise ImageError(f"invalid image reference '{image}'")
    if digest is not None and not DIGEST_RE.match(digest):
        raise ImageError(f"invalid or unsupported digest in '{image}'")
    if tag is not None and not TAG_RE.match(tag):
        raise ImageError(f"invalid tag in '{image}'")
    return registry, repo, digest or tag or "latest"


class TtlCache:
    def __init__(self, max_items: int = 1024):
        self._data: dict = {}
        self._lock = threading.Lock()
        self._max = max_items

    def get(self, key):
        with self._lock:
            item = self._data.get(key)
            if item and item[1] > time.monotonic():
                return item[0]
            self._data.pop(key, None)
            return None

    def set(self, key, value, ttl: float):
        with self._lock:
            if len(self._data) >= self._max:
                self._data.pop(next(iter(self._data)))
            self._data[key] = (value, time.monotonic() + ttl)


class AcrTokenProvider:
    """Gets ACR pull tokens from an Entra ID token (Workload Identity in AKS, az login locally)."""

    def __init__(self, http: httpx.Client, credential=None):
        self._http = http
        self._credential = credential
        self._refresh_tokens = TtlCache()
        self._access_tokens = TtlCache()

    def _get_credential(self):
        if self._credential is None:
            from azure.identity import DefaultAzureCredential

            self._credential = DefaultAzureCredential(exclude_interactive_browser_credential=True)
        return self._credential

    def _refresh_token(self, registry: str) -> str:
        token = self._refresh_tokens.get(registry)
        if token:
            return token
        aad_token = self._get_credential().get_token(ACR_SCOPE).token
        resp = self._http.post(
            f"https://{registry}/oauth2/exchange",
            data={"grant_type": "access_token", "service": registry, "access_token": aad_token},
        )
        if resp.status_code != 200:
            raise ImageError(f"ACR token exchange failed for {registry} (HTTP {resp.status_code})")
        token = resp.json()["refresh_token"]
        self._refresh_tokens.set(registry, token, ttl=45 * 60)
        return token

    def access_token(self, registry: str, repo: str) -> str:
        key = (registry, repo)
        token = self._access_tokens.get(key)
        if token:
            return token
        resp = self._http.post(
            f"https://{registry}/oauth2/token",
            data={
                "grant_type": "refresh_token",
                "service": registry,
                "scope": f"repository:{repo}:pull",
                "refresh_token": self._refresh_token(registry),
            },
        )
        if resp.status_code != 200:
            raise ImageError(f"cannot get pull token for {registry}/{repo} (HTTP {resp.status_code})")
        token = resp.json()["access_token"]
        self._access_tokens.set(key, token, ttl=5 * 60)
        return token


class LabelResolver:
    def __init__(self, http: httpx.Client, tokens, allowed_registries=None, platforms=None):
        self._http = http
        self._tokens = tokens
        self._allowed = ALLOWED_REGISTRIES if allowed_registries is None else set(allowed_registries)
        self._platforms = platforms or PLATFORMS
        # Config blobs are content-addressed, so their labels can be cached for a long time.
        self._labels_cache = TtlCache(max_items=4096)

    def _get(self, url: str, token: str, accept: str | None = None) -> httpx.Response:
        headers = {"Authorization": f"Bearer {token}"}
        if accept:
            headers["Accept"] = accept
        # httpx drops the Authorization header when ACR redirects blob downloads to storage.
        resp = self._http.get(url, headers=headers, follow_redirects=True)
        if resp.status_code == 404:
            raise ImageError("image not found in registry")
        if resp.status_code in (401, 403):
            raise ImageError(f"access denied by registry (HTTP {resp.status_code})")
        if resp.status_code != 200:
            raise ImageError(f"registry returned HTTP {resp.status_code}")
        return resp

    def _manifest(self, registry: str, repo: str, reference: str, token: str) -> tuple[dict, str]:
        resp = self._get(f"https://{registry}/v2/{repo}/manifests/{reference}", token, MANIFEST_ACCEPT)
        computed = "sha256:" + hashlib.sha256(resp.content).hexdigest()
        if reference.startswith("sha256:") and computed != reference:
            raise ImageError("manifest digest mismatch")
        header = resp.headers.get("Docker-Content-Digest")
        if header and header != computed:
            raise ImageError("manifest digest does not match Docker-Content-Digest")
        return json.loads(resp.content), computed

    def _check_allowed(self, registry: str):
        if registry not in self._allowed:
            raise ImageError(f"registry '{registry}' is not allowed (allowed: {', '.join(sorted(self._allowed))})")

    def pin(self, image: str) -> str:
        """Returns the image reference pinned to the digest its tag currently points to."""
        registry, repo, reference = parse_image_ref(image)
        if reference.startswith("sha256:"):
            return image
        self._check_allowed(registry)
        _, digest = self._manifest(registry, repo, reference, self._tokens.access_token(registry, repo))
        return f"{image}@{digest}"

    def _select_platform(self, index: dict) -> dict:
        for wanted in self._platforms:
            os_, _, arch_variant = wanted.partition("/")
            arch, _, variant = arch_variant.partition("/")
            for entry in index.get("manifests", []):
                p = entry.get("platform", {})
                if p.get("os") == os_ and p.get("architecture") == arch and (not variant or p.get("variant") == variant):
                    return entry
        raise ImageError(f"multi-arch image has no manifest for platforms {self._platforms}")

    def resolve(self, image: str) -> dict:
        registry, repo, reference = parse_image_ref(image)
        self._check_allowed(registry)
        token = self._tokens.access_token(registry, repo)
        manifest, digest = self._manifest(registry, repo, reference, token)
        platform_digest = digest
        index_manifests = []
        if manifest.get("mediaType") in (OCI_INDEX, DOCKER_LIST) or "manifests" in manifest:
            index_manifests = [m["digest"] for m in manifest.get("manifests", []) if DIGEST_RE.match(m.get("digest", ""))]
            platform_digest = self._select_platform(manifest)["digest"]
            manifest, _ = self._manifest(registry, repo, platform_digest, token)
        config_digest = (manifest.get("config") or {}).get("digest")
        if not config_digest or not DIGEST_RE.match(config_digest):
            raise ImageError("image manifest has no valid config")
        cache_key = (registry, repo, config_digest)
        labels = self._labels_cache.get(cache_key)
        if labels is None:
            blob = self._get(f"https://{registry}/v2/{repo}/blobs/{config_digest}", token)
            if "sha256:" + hashlib.sha256(blob.content).hexdigest() != config_digest:
                raise ImageError("config blob digest mismatch")
            labels = (json.loads(blob.content).get("config") or {}).get("Labels") or {}
            self._labels_cache.set(cache_key, labels, ttl=24 * 3600)
        # The kubelet reports the platform manifest digest in status.imageID; indexManifests lets the
        # runtime audit match it against a Pod pinned to the index digest.
        return {"digest": digest, "platformDigest": platform_digest, "indexManifests": index_manifests, "labels": labels}


def build_response(keys: list, resolver: LabelResolver, pool: ThreadPoolExecutor) -> dict:
    def one(key):
        try:
            if not isinstance(key, str):
                raise ImageError("image reference must be a string")
            value = resolver.resolve(key)
            log.info("external-data resolved image=%s digest=%s labels=%s", key, value["digest"], json.dumps(value["labels"]))
            return {"key": key, "value": value}
        except ImageError as exc:
            log.warning("external-data rejected image=%s error=%s", key, exc)
            return {"key": key, "error": str(exc)}
        except Exception as exc:  # network errors, malformed registry responses, credential failures...
            log.exception("external-data failed image=%s", key)
            return {"key": key, "error": f"label lookup failed: {type(exc).__name__}"}

    return {
        "apiVersion": API_VERSION,
        "kind": "ProviderResponse",
        "response": {"idempotent": True, "items": list(pool.map(one, keys))},
    }


CONTAINER_FIELDS = ("initContainers", "containers", "ephemeralContainers")


def pin_patch(pod: dict, resolver: LabelResolver, pool: ThreadPoolExecutor, uid: str = "") -> list[dict]:
    """JSON patch replacing tag references by digest references.

    Images that cannot be pinned (registry not allowed, not found, registry error) are left untouched:
    the validating policy requires digests, so such Pods are denied there with an explicit reason.
    """
    spec = pod.get("spec") or {}
    targets = [
        (field, i, c.get("name", ""), c["image"])
        for field in CONTAINER_FIELDS
        for i, c in enumerate(spec.get(field) or [])
        if isinstance(c.get("image"), str)
    ]

    def one(target):
        field, i, name, image = target
        if "@" in image:
            log.info("mutate kept uid=%s container=%s/%s image=%s (already a digest)", uid, field, name, image)
            return None
        try:
            pinned = resolver.pin(image)
        except Exception as exc:
            log.warning("mutate not-pinned uid=%s container=%s/%s image=%s error=%s", uid, field, name, image, exc)
            return None
        log.info("mutate pinned uid=%s container=%s/%s image=%s -> %s", uid, field, name, image, pinned)
        return {"op": "replace", "path": f"/spec/{field}/{i}/image", "value": pinned}

    return [op for op in pool.map(one, targets) if op]


def create_app(resolver: LabelResolver | None = None) -> FastAPI:
    http = httpx.Client(timeout=HTTP_TIMEOUT)
    resolver = resolver or LabelResolver(http, AcrTokenProvider(http))
    pool = ThreadPoolExecutor(max_workers=8)
    app = FastAPI(title="image-label-provider", docs_url=None, redoc_url=None, openapi_url=None)

    def system_error(message: str) -> JSONResponse:
        body = {"apiVersion": API_VERSION, "kind": "ProviderResponse", "response": {"systemError": message}}
        return JSONResponse(body, status_code=400)

    @app.post("/labels")
    async def labels(request: Request):
        try:
            body = await request.json()
            keys = body["request"]["keys"]
        except Exception:
            return system_error("invalid ProviderRequest")
        if not isinstance(keys, list) or len(keys) > MAX_KEYS:
            return system_error(f"keys must be a list of at most {MAX_KEYS} images")
        return await run_in_threadpool(build_response, keys, resolver, pool)

    @app.post("/mutate")
    async def mutate(request: Request):
        review = await request.json()
        req = review.get("request") or {}
        uid = req.get("uid", "")
        response = {"uid": uid, "allowed": True}
        pod = req.get("object") or {}
        meta = pod.get("metadata") or {}
        name = req.get("name") or meta.get("name") or f"{meta.get('generateName', '')}<generated>"
        subresource = f"/{req['subResource']}" if req.get("subResource") else ""
        log.info("mutate request uid=%s op=%s resource=pods%s pod=%s/%s user=%s", uid, req.get("operation"),
                 subresource, req.get("namespace"), name, (req.get("userInfo") or {}).get("username"))
        patch = []
        if pod.get("kind") == "Pod":
            patch = await run_in_threadpool(pin_patch, pod, resolver, pool, uid)
            if patch:
                response["patchType"] = "JSONPatch"
                response["patch"] = base64.b64encode(json.dumps(patch).encode()).decode()
        log.info("mutate response uid=%s allowed=true patches=%d", uid, len(patch))
        return {"apiVersion": "admission.k8s.io/v1", "kind": "AdmissionReview", "response": response}

    @app.get("/healthz")
    def healthz():
        return {"status": "ok"}

    return app


def main():
    import uvicorn

    # Optional mTLS for Gatekeeper; cannot be combined with /mutate (the API server sends no client certificate).
    client_ca = os.getenv("CLIENT_CA_FILE")
    uvicorn.run(
        create_app(),
        host="0.0.0.0",
        port=int(os.getenv("PORT", "8443")),
        ssl_certfile=os.getenv("TLS_CERT_FILE", "/certs/tls.crt"),
        ssl_keyfile=os.getenv("TLS_KEY_FILE", "/certs/tls.key"),
        ssl_ca_certs=client_ca,
        ssl_cert_reqs=ssl.CERT_REQUIRED if client_ca else ssl.CERT_NONE,
        access_log=False,
    )


if __name__ == "__main__":
    main()
