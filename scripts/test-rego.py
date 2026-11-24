"""Offline tests of the ConstraintTemplates' Rego with a mocked Gatekeeper external_data() function.

Azure Policy rollouts take ~15 minutes, so this gives fast feedback when changing the Rego.
Requires the OPA CLI (https://www.openpolicyagent.org/docs/latest/#running-opa): set OPA=<path> or put opa in PATH.
Usage: python test-rego.py
"""

import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile

POLICY_DIR = pathlib.Path(__file__).parent.parent / "policy"
PARAMS = {"labelRules": [
    {"name": "org.opencontainers.image.source", "allowedValues": []},
    {"name": "com.contoso.team", "allowedValues": ["payments", "platform", "data"]},
    {"name": "com.contoso.classification", "allowedValues": ["public", "internal", "confidential"]},
]}
GOOD = {"org.opencontainers.image.source": "https://x", "com.contoso.team": "payments", "com.contoso.classification": "internal"}


def image(labels, digest="sha256:x", index_manifests=()):
    return {"labels": labels, "digest": digest, "indexManifests": list(index_manifests)}


# Mocked provider: image -> value (dict) or error (str). "SYSTEM_ERROR" makes the whole call fail.
REGISTRY = {
    "good@sha256:g": image(GOOD, "sha256:g"),
    "good:1.0": image(GOOD),
    "missing@sha256:m": image({k: v for k, v in GOOD.items() if k != "com.contoso.classification"}),
    "badvalue@sha256:b": image({**GOOD, "com.contoso.team": "marketing"}),
    "empty@sha256:e": image({**GOOD, "org.opencontainers.image.source": "  "}),
    "nolabels@sha256:n": image({}),
    "docker.io/nginx@sha256:d": "registry 'docker.io' is not allowed",
    # Multi-arch index pinned in the spec, and the platform manifest reported by the kubelet.
    "multi:1.0@sha256:idx": image(GOOD, "sha256:idx", ["sha256:amd", "sha256:arm"]),
    "acr/multi@sha256:amd": image(GOOD, "sha256:amd"),
    "acr/good@sha256:other": image(GOOD, "sha256:other"),
    "acr/app@sha256:bad": image({**GOOD, "com.contoso.team": "marketing"}, "sha256:bad"),
}


def pod(images, init_images=(), statuses=None):
    spec = {"containers": [{"name": f"c{i}", "image": img} for i, img in enumerate(images)]}
    if init_images:
        spec["initContainers"] = [{"name": f"i{i}", "image": img} for i, img in enumerate(init_images)]
    obj = {"spec": spec}
    if statuses is not None:
        obj["status"] = {"containerStatuses": [{"name": f"c{i}", "imageID": s} for i, s in enumerate(statuses)]}
    return obj


ADMISSION_CASES = [
    ("good image by digest", pod(["good@sha256:g"]), 0),
    ("tag reference", pod(["good:1.0"]), 1),
    ("missing label", pod(["missing@sha256:m"]), 1),
    ("disallowed value", pod(["badvalue@sha256:b"]), 1),
    ("empty value", pod(["empty@sha256:e"]), 1),
    ("no labels", pod(["nolabels@sha256:n"]), 3),
    ("provider error", pod(["docker.io/nginx@sha256:d"]), 1),
    ("bad init container", pod(["good@sha256:g"], ["nolabels@sha256:n"]), 3),
    ("provider unavailable", pod(["SYSTEM_ERROR@sha256:s"]), 1),
]
AUDIT_CASES = [
    ("not started yet", pod(["good@sha256:g"]), 0),
    ("runs the pinned digest", pod(["good@sha256:g"], statuses=["acr/good@sha256:g"]), 0),
    ("runs a platform manifest of the pinned index", pod(["multi:1.0@sha256:idx"], statuses=["acr/multi@sha256:amd"]), 0),
    ("docker-pullable prefix", pod(["multi:1.0@sha256:idx"], statuses=["docker-pullable://acr/multi@sha256:amd"]), 0),
    ("runs another digest than admitted", pod(["good@sha256:g"], statuses=["acr/good@sha256:other"]), 1),
    ("tag moved to a bad image (unpinned)", pod(["app:1.0"], statuses=["acr/app@sha256:bad"]), 1),
    ("running image unknown to the provider", pod(["app:1.0"], statuses=["docker.io/nginx@sha256:d"]), 1),
]

MOCK = """
mock_external_data(req) := {"responses": [[k, data.registry[k]] | k := req.keys[_]; is_object(data.registry[k])],
                            "errors": [[k, data.registry[k]] | k := req.keys[_]; is_string(data.registry[k])],
                            "system_error": se}
se := "connection refused" { startswith(input.review.object.spec.containers[_].image, "SYSTEM_ERROR") } else := ""
"""


def load_rego(template: str) -> tuple[str, str]:
    text = (POLICY_DIR / template).read_text()
    rego = "\n".join(line[8:] for line in re.search(r"rego: \|\n(.*)", text, re.S).group(1).splitlines())
    package = re.search(r"^package (\S+)", rego, re.M).group(1)
    return rego.replace("external_data(", "mock_external_data(") + MOCK, package


def run(opa: str, template: str, cases) -> int:
    rego, package = load_rego(template)
    failures = 0
    print(f"== {template}")
    with tempfile.TemporaryDirectory() as tmp:
        tmp = pathlib.Path(tmp)
        (tmp / "policy.rego").write_text(rego)
        (tmp / "data.json").write_text(json.dumps({"registry": REGISTRY}))
        for name, obj, expected in cases:
            (tmp / "input.json").write_text(json.dumps({"review": {"object": obj}, "parameters": PARAMS}))
            proc = subprocess.run(
                [opa, "eval", "--v0-compatible", "-f", "json", "-d", str(tmp / "policy.rego"), "-d", str(tmp / "data.json"),
                 "-i", str(tmp / "input.json"), f"data.{package}.violation"],
                capture_output=True, text=True,
            )
            if proc.returncode != 0:
                print(proc.stderr)
                return failures + 1
            violations = json.loads(proc.stdout)["result"][0]["expressions"][0]["value"]
            ok = len(violations) == expected
            failures += not ok
            print(f"{'PASS' if ok else 'FAIL'} {name}: {len(violations)} violation(s) (expected {expected})")
            for v in violations:
                print(f"       {v['msg']}")
    return failures


def main():
    opa = os.getenv("OPA", "opa")
    return run(opa, "constraint-template.yaml", ADMISSION_CASES) + run(opa, "running-images-template.yaml", AUDIT_CASES)


if __name__ == "__main__":
    sys.exit(main())
