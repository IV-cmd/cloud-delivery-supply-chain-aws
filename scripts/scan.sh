#!/usr/bin/env bash
# Fails on CRITICAL or HIGH findings that have a fix. CI and local runs use this same command.
set -euo pipefail
image=${1:?usage: scan.sh IMAGE}
docker run --rm -v /var/run/docker.sock:/var/run/docker.sock -v trivy-cache:/root/.cache \
  aquasec/trivy@sha256:6c905f47039ccead7e05e9c452b9a880e02d5a410d7eb6b70fa71fd9f7f54a36 \
  image --severity CRITICAL,HIGH --ignore-unfixed --exit-code 1 --no-progress "$image"
