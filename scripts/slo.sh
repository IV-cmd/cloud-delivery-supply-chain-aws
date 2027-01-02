#!/usr/bin/env bash
# Prints each SLI from GitHub run history next to its target. Needs gh, logged in with read access to this repo.
set -euo pipefail
repo=$(git remote get-url origin | sed -E 's#.*github.com[:/]##; s#[.]git$##')
runs() { gh run list --repo "$repo" --limit 500 --status completed --json conclusion,startedAt,updatedAt,displayTitle "$@"; }
rate() { jq -r 'map(select(.conclusion != "cancelled")) | "\(map(select(.conclusion == "success")) | length)/\(length)"'; }
ci=$(runs --workflow ci.yml --branch main --event push)
build=$(jq -r 'map(select(.conclusion == "success") | (.updatedAt | fromdate) - (.startedAt | fromdate)) | sort
  | if length == 0 then "no runs" else "\(.[(length * 0.95 | ceil) - 1] / 60 * 10 | round / 10) min over \(length) runs" end' <<<"$ci")
echo "build P95 (target < 10 min):        $build"
echo "deploy success (target 99%):        $(rate <<<"$ci") main releases passed CI"
echo "provisioning success (target 99%):  $(runs --workflow infra.yml | jq 'map(select(.displayTitle == "infra apply"))' | rate) infra applies"
