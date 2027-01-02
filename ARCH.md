# Architecture

```
 git push ──> GitHub Actions ──OIDC──> AWS (no stored keys)
               test → build → Trivy → push to ECR by digest
               → SBOM attest → Cosign keyless sign
               → commit new digest to deploy/
                                  │
 EKS (eu-north-1)                 ▼
   ArgoCD ── watches deploy/ in Git, syncs it
   Kyverno ── admission: images in `prod` must carry this repo's signature
   Argo Rollouts ── canary 20% → health analysis → 100%, or abort to stable
   app (Go) ── /healthz, /version
```

## Components
- **app/**: tiny Go HTTP service. Owns `/healthz` (200 when healthy, 500 when started with `FAIL_HEALTH=1`, used to prove rollback) and `/version`. JSON logs with a request ID. Graceful shutdown on SIGTERM so rollouts don't drop requests.
- **infra/bootstrap/**: one-time Terraform; local state on the first apply, then moved into the bucket it creates. Creates the S3 state bucket, the GitHub OIDC provider, the CI role scoped to this repo's `main` branch, the ECR repository (immutable tags, scan on push), the two EKS roles, and `github-infra`, which trusts only the GitHub `infra` environment and has no IAM write access.
- **infra/cluster/**: Terraform with S3 state. VPC with two public subnets, EKS 1.37 and one managed node group. Its IAM roles live in bootstrap, so the workflow that applies it needs no IAM write. ArgoCD, Kyverno and Argo Rollouts come in M6. Destroyed after every work session.
- **deploy/**: plain Kubernetes YAML. `app/` (Deployment pinned by digest, Service) is what ArgoCD syncs; `argocd.yaml` and the Kyverno policy `verify-images.yaml` are applied by `infra.yml`, policy first. CI rewrites the digest after every verified release.
- **.github/workflows/**: `ci.yml` (gate, image build, smoke test and Trivy scan on every push; push to ECR only from `main`) and `infra.yml` (manual plan, apply or destroy).
- **scripts/**: `check.sh` (single gate), `slo.sh` (computes the SLIs from the GitHub API).

## Data model / state
- Terraform state: S3 bucket with native lock file (`use_lockfile`), no DynamoDB table.
- Desired cluster state: Git (`deploy/`). The cluster is disposable; Git and ECR survive.
- Image identity: ECR digest. Signature and SBOM attestation live next to the image in ECR as OCI artifacts.
- Pipeline history (for SLIs): GitHub Actions run records, read through the API.

## Interfaces
- HTTP: `GET /healthz` → 200 `ok` | 500; `GET /version` → `{"version":"<git sha>"}`.
- Config: env `PORT` (default 8080), `VERSION`, `FAIL_HEALTH`.
- Signing identity Kyverno trusts: issuer `https://token.actions.githubusercontent.com`, subject `https://github.com/IV-cmd/cloud-delivery-supply-chain-aws/.github/workflows/ci.yml@refs/heads/main`.

## Boundaries
- Input validated at: HTTP handlers (method), env parsing at startup (bad `PORT` exits non-zero), Terraform variables (`validation` blocks), the admission controller (signature check).
- AWS trust boundary: `github-ci` trusts only `repo:IV-cmd@205411834/cloud-delivery-supply-chain-aws@1519768394:ref:refs/heads/main` (GitHub's id-based subject). `github-infra` trusts only `...:environment:infra`; the `infra` environment is limited to the `main` branch in GitHub settings.

## Resources (rough, while the cluster is up)
| Part | Compute | Network | Cost/day |
|---|---|---|---|
| EKS control plane | managed | private API endpoint off, public on | ~$2.40 |
| 2 × c7i-flex.large (2 vCPU, 4 GiB) | ArgoCD, Kyverno, Rollouts, app | public subnets, no NAT | ~$4–5 |
| ECR, S3 state | small storage | pulls in-region | cents |
Components talk through the Kubernetes API (sync) and Git/ECR polling (ArgoCD pulls every 3 min).

## Decisions
| Choice | Alternatives | Reason |
|---|---|---|
| EKS 1.37, managed node group, AL2023 | Auto Mode, Fargate | Free plan allows only free-tier instance types; a node group pins them. Auto Mode picks types itself and adds a fee. Fargate can't run DaemonSets. |
| Nodes in public subnets, no NAT gateway | private subnets + NAT | NAT is ~$1.10/day plus data. Nodes accept no inbound from the internet (security group); trade-off written in README. |
| Self-installed ArgoCD via Helm | EKS managed Argo CD capability | Extra fee, and installing it ourselves is the part worth learning. |
| Cosign keyless (GitHub OIDC → Fulcio) | key pair in Secrets | No private key to leak or rotate; the identity is the workflow. |
| ECR | GHCR | Project is about AWS; ECR keeps pulls in-region. Cost: Kyverno needs ECR read credentials. |
| Trivy from its image pinned by digest (`scripts/scan.sh`) | `aquasecurity/trivy-action` | The action's tags were force-pushed to malicious commits in 2026; a digest can't move, and the same command runs locally and in CI. |
| Scan every push, push only from `main` | scan only on `main` | A bad base image fails on the branch, before it reaches `main`; PR runs never get AWS credentials. |
| Re-run skips the push if the commit's tag exists, then pulls that image and scans, signs and attests it | overwrite, or mutable tags | Tags are immutable, so the first image stays; builds aren't reproducible, so a re-run's own rebuild must never be what gets signed or described by the SBOM. |
| SBOM from the same pinned Trivy image (SPDX) | Syft, BuildKit `--sbom` | No new tool to pin and trust; works offline because it doesn't need the vulnerability DB. |
| Cosign v3, signatures as OCI referrers | v2 `sha256-<digest>.sig` tags | ECR tags are immutable, so tag-based signatures would block re-signing; referrers are untagged and attach to the digest. |
| ArgoCD and Kyverno from Terraform's helm provider | `helm install` by hand, ArgoCD app-of-apps | One `infra.yml apply` rebuilds everything and `destroy` removes it in order. |
| CI commits the digest to `deploy/` as the release commit's author | ArgoCD Image Updater, bot author | No extra controller; the owner wants every commit in their name. Runs only after both verify steps, from the latest `main`. |
| `ImageValidatingPolicy` on every image in `prod`, `failurePolicy: Fail`, 2 replicas | Audit mode, match only our repo | Fail closed: an unverified image never runs; two replicas so one pod down doesn't block rollbacks. |
| Kyverno's ECR role trusted by `pods.eks.amazonaws.com` without a cluster condition | `aws:SourceArn` pinned to the cluster | Fits the line budget; only associations in this account can use it, and there is one cluster. |
| Argo Rollouts canary + web analysis | ArgoCD alone | ArgoCD syncs; it doesn't judge health or roll back on its own. |
| Canary aborted by `progressDeadlineAbort` (60 s) | background analysis from step 0 | The inline analysis only starts once the canary is Ready, and a broken release never is. A deadline covers that case in two lines. |
| Release guard compares files outside `deploy/` since the release commit | matching `deploy:` in commit titles | Titles collided: my own `deploy: ...` commits and a drill commit made a real release skip its deploy. |
| SLIs from GitHub run history (`scripts/slo.sh`) | Prometheus and Grafana | Build, deploy and provisioning are all CI runs already; nothing new to run or pay for. |
| Hand-written VPC and EKS resources | community vpc/eks modules | Seven resources fit a 200-line milestone; the modules add dozens of resources and IAM that `github-infra` would then need to manage. |
| EKS roles and the node group service-linked role in bootstrap | created by the cluster stack | The CI role keeps no IAM write, so a leaked token can't mint an admin role. |

## Risks
1. Kyverno reads signatures from ECR via Pod Identity: done in M6 and verified (Kyverno 1.20 reads cosign v3 referrer bundles). If Kyverno is down, no prod pod starts.
2. Free plan limits: an unsupported instance type or service quota stops `apply`. Checked: c7i-flex.large is free-tier eligible in eu-north-1.
3. Cost if the cluster is left running. Mitigation: destroy at end of every session; budget alert in bootstrap.
4. Signatures and attestations are untagged in ECR. A lifecycle rule that expires untagged images would delete them, and Kyverno would then reject every deploy. No such rule exists; a future one must keep sigstore bundles.
5. Re-running a release from before the older-release guard in `ci.yml` would write its old digest and roll `prod` back; GitHub re-runs use the workflow of the commit they ran on. Only re-run the latest release from before that fix.
