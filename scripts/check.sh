#!/usr/bin/env bash
# Single gate for local runs and CI. Any failure exits non-zero.
set -euo pipefail
cd "$(dirname "$0")/.."
unformatted=$(gofmt -l .)
[ -z "$unformatted" ] || { echo "gofmt needed: $unformatted" >&2; exit 1; }
go vet ./...
go test -race -count=1 -timeout 60s ./...
terraform fmt -check -recursive infra
for dir in infra/*/; do
  terraform -chdir="$dir" init -backend=false -input=false >/dev/null
  terraform -chdir="$dir" validate -no-color
done
