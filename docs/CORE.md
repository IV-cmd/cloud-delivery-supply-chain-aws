# Core components

The parts where a bug costs the most. Everything else is covered by the gate.

**github-infra trust and policy** (`infra/bootstrap/main.tf`). The role `infra.yml` assumes to build and destroy the cluster. Depends on the GitHub OIDC provider and on jobs running in the `infra` environment. The cluster stack depends on it for every call. What can go wrong: too wide and a leaked workflow token owns the account, too narrow and apply fails halfway through (it did, three times: EKS checks the node role and the node group service-linked role with the caller's own `iam:GetRole` and `iam:ListAttachedRolePolicies`). It has no IAM write, so it can pass the two `eks-*` roles but never create one.

**github-ci trust** (`infra/bootstrap/main.tf`). The role every push to `main` gets. Only allowed to push to one ECR repository. Depends on GitHub's id-based OIDC subject, which breaks silently if the repo is renamed or transferred (AccessDenied, visible only in CloudTrail).

**State bucket** (`infra/bootstrap/main.tf`). Holds the Terraform state for both stacks, versioned, with S3's native lock file. Everything else depends on it. What can go wrong: a run killed mid-apply leaves a lock (`terraform force-unlock`), and deleting the bucket orphans every resource, so it has `prevent_destroy`.

**Cluster stack** (`infra/cluster/main.tf`). VPC, two public subnets, internet gateway, EKS and one node group. Depends on the roles above and on the state bucket. M4–M7 depend on it to run anything. What can go wrong: destroy order (the node group must go before the route and gateway, so it `depends_on` the route), free-tier instance limits, and cost if left running.

**Release job** (`.github/workflows/ci.yml`, `Dockerfile`, `scripts/scan.sh`). Builds the image on every push, smoke-tests `/healthz`, scans it with Trivy (image pinned by digest, fails on fixable CRITICAL or HIGH), and on `main` pushes it to ECR tagged with the commit SHA, signs the digest keyless with Cosign and attests the SPDX SBOM, then verifies both against this workflow's identity. Depends on `github-ci` and the ECR repo. M5 signs what it pushes and M6 deploys it. What can go wrong: a scan that errors looks the same as a scan that finds something (both exit 1, both block, which is the safe side); re-runs hit immutable tags, so the push is skipped and the first image stays; a scan passes today and fails tomorrow on the same image when new CVEs land.

**The gate** (`scripts/check.sh`). The one command CI and local runs share: gofmt, vet, race tests, terraform fmt and validate. Every merge depends on it. What can go wrong: a check that passes locally but not in CI because of local state; it runs `init -backend=false` so it needs no credentials.

**The app** (`app/main.go`). `/healthz`, `/version`, JSON request logs, graceful shutdown on SIGTERM. Later rollouts depend on `/healthz` being honest and on shutdown not dropping requests.

**Admission** (`deploy/verify-images.yaml`, Kyverno in `infra/cluster/main.tf`). Every pod image in `prod`, ephemeral containers included, must carry a keyless signature from `ci.yml` on `main`. Kyverno reads it from ECR with a Pod Identity role limited to the `delivery-app` repo. The infra smoke test proves both sides with server-side dry runs: the released digest is admitted, the unsigned M4 image is denied.

**GitOps** (`deploy/argocd.yaml`, `deploy/app/`, the `deploy` step in `ci.yml`). After verify passes, CI writes the new digest into `deploy/app/rollout.yaml` on the latest `main`; ArgoCD syncs `prod` to it within about 3 minutes. A re-run skips the commit if newer code is already on `main`. Pushes that only change `deploy/` skip CI, because there's no new image to build.

**Canary** (`deploy/app/rollout.yaml`, `deploy/app/analysis.yaml`, Argo Rollouts in `infra/cluster/main.tf`). A new release starts as one pod behind `delivery-app-canary` while users stay on the stable pods. Three good `/healthz` answers promote it. Two errors abort it, and so does not being Ready within 60 s. `scripts/rollback_drill.sh` proves the abort: it pushes a release that fails `/healthz`, times the abort, then reverts. What can go wrong: the analysis only checks `/healthz`, so a release that is healthy but wrong gets promoted.
