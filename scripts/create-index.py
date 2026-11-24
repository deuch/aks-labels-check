"""Create a multi-arch image index in ACR from existing per-platform tags (no Docker needed).

Usage: python create-index.py <registry> <repository> <target-tag> <tag>=<os/arch> [<tag>=<os/arch> ...]
Example: python create-index.py <registry>.azurecr.io labeltest/good-multiarch 1.0 amd64=linux/amd64 arm64=linux/arm64
"""

import hashlib
import json
import subprocess
import sys

import httpx

DOCKER_LIST = "application/vnd.docker.distribution.manifest.list.v2+json"
ACCEPT = "application/vnd.docker.distribution.manifest.v2+json, application/vnd.oci.image.manifest.v1+json"


def main():
    registry, repo, target, *entries = sys.argv[1:]
    refresh_token = subprocess.run(
        ["az", "acr", "login", "-n", registry.split(".")[0], "--expose-token", "--query", "accessToken", "-o", "tsv"],
        check=True, capture_output=True, text=True, shell=sys.platform == "win32",
    ).stdout.strip()
    with httpx.Client(timeout=30) as http:
        token = http.post(
            f"https://{registry}/oauth2/token",
            data={"grant_type": "refresh_token", "service": registry,
                  "scope": f"repository:{repo}:pull,push", "refresh_token": refresh_token},
        ).raise_for_status().json()["access_token"]
        auth = {"Authorization": f"Bearer {token}"}

        manifests = []
        for entry in entries:
            tag, platform = entry.split("=", 1)
            os_, arch = platform.split("/", 1)
            resp = http.get(f"https://{registry}/v2/{repo}/manifests/{tag}", headers={**auth, "Accept": ACCEPT})
            resp.raise_for_status()
            manifests.append({
                "mediaType": resp.headers["Content-Type"],
                "size": len(resp.content),
                "digest": "sha256:" + hashlib.sha256(resp.content).hexdigest(),
                "platform": {"architecture": arch, "os": os_},
            })

        index = json.dumps({"schemaVersion": 2, "mediaType": DOCKER_LIST, "manifests": manifests}).encode()
        http.put(f"https://{registry}/v2/{repo}/manifests/{target}", content=index,
                 headers={**auth, "Content-Type": DOCKER_LIST}).raise_for_status()
        print(f"pushed {registry}/{repo}:{target} -> sha256:{hashlib.sha256(index).hexdigest()}")


if __name__ == "__main__":
    main()
