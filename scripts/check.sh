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
# bash -e ignores a failing `! cmd` and anything left of `&&`, so a broken step can pass. Guards may end in `&& exit N`.
bad=$(grep -HnE '^\s+! |&&' .github/workflows/*.yml | sed 's/\${{[^}]*}}//g' | grep -E ':\s+! |&&' | grep -vE '&& exit [0-9]' || true)
[ -z "$bad" ] || { printf 'shell steps must not use ! or && chains; use if ... then exit 1, or one command per line:\n%s\n' "$bad" >&2; exit 1; }
