#!/usr/bin/env bash
# Writes sbom.spdx.json, then fails on CRITICAL or HIGH findings that have a fix. CI and local runs use this same script.
set -euo pipefail
image=${1:?usage: scan.sh IMAGE}
trivy() {
  docker run --rm -v /var/run/docker.sock:/var/run/docker.sock -v "$PWD:/work" -w /work \
    aquasec/trivy@sha256:6c905f47039ccead7e05e9c452b9a880e02d5a410d7eb6b70fa71fd9f7f54a36 "$@"
}
trivy image --format spdx-json --output sbom.spdx.json "$image"
trivy image --severity CRITICAL,HIGH --ignore-unfixed --exit-code 1 --no-progress "$image"
