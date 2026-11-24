import base64
import hashlib
import json
from concurrent.futures import ThreadPoolExecutor

import httpx
import pytest
from fastapi.testclient import TestClient

from app import DOCKER_LIST, OCI_MANIFEST, ImageError, LabelResolver, build_response, create_app, parse_image_ref

REGISTRY = "registry.example.com"


@pytest.mark.parametrize(
    "image, expected",
    [
        ("nginx", ("docker.io", "library/nginx", "latest")),
        ("nginx:1.27", ("docker.io", "library/nginx", "1.27")),
        ("bitnami/redis:7", ("docker.io", "bitnami/redis", "7")),
        ("Registry.Example.com/team/app:1.0", ("registry.example.com", "team/app", "1.0")),
        ("localhost:5000/app", ("localhost:5000", "app", "latest")),
        (f"registry.example.com/app:1.0@sha256:{'a' * 64}", ("registry.example.com", "app", f"sha256:{'a' * 64}")),
    ],
)
def test_parse_image_ref(image, expected):
    assert parse_image_ref(image) == expected


@pytest.mark.parametrize("image", ["", "registry.example.com/App:1", "registry.example.com/app@sha256:abc", "a/../b:1"])
def test_parse_image_ref_rejects_invalid(image):
    with pytest.raises(ImageError):
        parse_image_ref(image)


def _digest(content: bytes) -> str:
    return "sha256:" + hashlib.sha256(content).hexdigest()


def _registry(labels_by_arch: dict, tampered_config: bool = False):
    """Builds an in-memory registry with a multi-arch index tagged 'multi' and per-arch images."""
    blobs, manifests, index_entries = {}, {}, []
    for arch, labels in labels_by_arch.items():
        config = json.dumps({"architecture": arch, "config": {"Labels": labels}}).encode()
        blobs[_digest(config)] = b"tampered" if tampered_config else config
        manifest = json.dumps({"schemaVersion": 2, "mediaType": OCI_MANIFEST,
                               "config": {"digest": _digest(config)}, "layers": []}).encode()
        manifests[_digest(manifest)] = manifests[arch] = manifest
        index_entries.append({"digest": _digest(manifest), "platform": {"os": "linux", "architecture": arch}})
    manifests["multi"] = json.dumps({"schemaVersion": 2, "mediaType": DOCKER_LIST, "manifests": index_entries}).encode()

    def handler(request: httpx.Request) -> httpx.Response:
        kind, ref = request.url.path.split("/")[-2:]
        store = manifests if kind == "manifests" else blobs
        if ref not in store:
            return httpx.Response(404)
        return httpx.Response(200, content=store[ref])

    return httpx.Client(transport=httpx.MockTransport(handler))


class FakeTokens:
    def access_token(self, registry, repo):
        return "token"


def _resolver(http, platforms=None):
    return LabelResolver(http, FakeTokens(), allowed_registries=[REGISTRY], platforms=platforms or ["linux/amd64"])


def test_multiarch_index_uses_configured_platform():
    http = _registry({"arm64": {"team": "arm"}, "amd64": {"team": "payments"}})
    result = _resolver(http).resolve(f"{REGISTRY}/app:multi")
    assert result["labels"] == {"team": "payments"}
    assert result["platformDigest"] == _digest(http.get(f"https://{REGISTRY}/v2/app/manifests/amd64").content)
    assert len(result["indexManifests"]) == 2 and result["platformDigest"] in result["indexManifests"]
    assert _resolver(http, ["linux/arm64"]).resolve(f"{REGISTRY}/app:multi")["labels"] == {"team": "arm"}


def test_multiarch_index_without_matching_platform_is_rejected():
    with pytest.raises(ImageError, match="no manifest for platforms"):
        _resolver(_registry({"arm64": {}})).resolve(f"{REGISTRY}/app:multi")


def test_tampered_config_blob_is_rejected():
    with pytest.raises(ImageError, match="digest mismatch"):
        _resolver(_registry({"amd64": {"a": "b"}}, tampered_config=True)).resolve(f"{REGISTRY}/app:amd64")


def test_response_reports_errors_per_image():
    resolver = _resolver(_registry({"amd64": {"team": "payments"}}))
    keys = [f"{REGISTRY}/app:amd64", "docker.io/library/nginx:1", f"{REGISTRY}/app:missing"]
    items = build_response(keys, resolver, ThreadPoolExecutor(2))["response"]["items"]
    assert items[0]["value"]["labels"] == {"team": "payments"}
    assert "not allowed" in items[1]["error"]
    assert items[2]["error"] == "image not found in registry"


def test_mutate_pins_tags_to_the_index_digest():
    http = _registry({"amd64": {}, "arm64": {}})
    index_digest = _digest(http.get(f"https://{REGISTRY}/v2/app/manifests/multi").content)
    pinned = f"{REGISTRY}/app:1.0@sha256:{'b' * 64}"
    pod = {"kind": "Pod", "spec": {
        "initContainers": [{"name": "init", "image": f"{REGISTRY}/app:multi"}],
        "containers": [
            {"name": "already-pinned", "image": pinned},
            {"name": "public", "image": "nginx:1.27"},
            {"name": "missing", "image": f"{REGISTRY}/app:missing"},
            {"name": "tagged", "image": f"{REGISTRY}/app:multi"},
        ],
    }}
    client = TestClient(create_app(_resolver(http)))
    review = client.post("/mutate", json={"request": {"uid": "42", "object": pod}}).json()

    assert review["response"]["uid"] == "42" and review["response"]["allowed"] is True
    patch = json.loads(base64.b64decode(review["response"]["patch"]))
    expected = f"{REGISTRY}/app:multi@{index_digest}"
    assert patch == [
        {"op": "replace", "path": "/spec/initContainers/0/image", "value": expected},
        {"op": "replace", "path": "/spec/containers/3/image", "value": expected},
    ]


def test_mutate_without_changes_has_no_patch():
    pod = {"kind": "Pod", "spec": {"containers": [{"name": "c", "image": f"{REGISTRY}/app@sha256:{'c' * 64}"}]}}
    client = TestClient(create_app(_resolver(_registry({}))))
    response = client.post("/mutate", json={"request": {"uid": "1", "object": pod}}).json()["response"]
    assert response == {"uid": "1", "allowed": True}


def test_manifest_digest_header_mismatch_is_rejected():
    def handler(request):
        return httpx.Response(200, content=b"{}", headers={"Docker-Content-Digest": f"sha256:{'d' * 64}"})

    resolver = _resolver(httpx.Client(transport=httpx.MockTransport(handler)))
    with pytest.raises(ImageError, match="Docker-Content-Digest"):
        resolver.pin(f"{REGISTRY}/app:1.0")
