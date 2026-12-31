# Cloud delivery pipeline with IaC and supply-chain security

Goal: take a small Go service from commit to AWS so that only scanned, signed images run and bad releases roll back.
Users: a developer shipping the service; an operator running the cluster.

## Must-haves
- Given an empty AWS account with the state bucket and CI role bootstrapped, when the infra workflow applies, then network, EKS and registry exist.
- Given a commit on main, when CI runs, then it builds, tests and Trivy-scans the image and fails on fixable critical or high findings.
- Given a passing image, when it is published, then it has an SBOM and a Cosign signature from this repo's workflow.
- Given an unsigned image, when it is deployed to the production namespace, then Kyverno rejects it.
- Given a new image digest in Git, when ArgoCD syncs, then the release rolls out without manual kubectl.
- Given an unhealthy release, when the canary check fails, then it rolls back within 5 minutes.

## Targets (claimed only once measured)
- 99% provisioning success, P95 build under 10 minutes, 99% deployment success.
- 100% of release images scanned and signed.

## Non-goals
Multiple regions or accounts, custom domain and TLS, service mesh, database, web UI.

## Constraints
Terraform, Go, GitHub Actions, AWS (one region, one cluster). AWS access from CI through OIDC, no stored keys.
Cluster is destroyed between work sessions. At most 200 changed lines per milestone, generated files excluded.

## Done when
- `./scripts/check.sh` exits 0.
- The infra workflow applies and destroys cleanly.
- Deploying an unsigned image is rejected; deploying a broken release rolls back.
