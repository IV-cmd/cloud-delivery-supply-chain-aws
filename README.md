# Cloud Delivery Pipeline with Supply-Chain Security (AWS)

[![ci](https://github.com/IV-cmd/cloud-delivery-supply-chain-aws/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/IV-cmd/cloud-delivery-supply-chain-aws/actions/workflows/ci.yml)

A small Go service and the pipeline that ships it to AWS EKS. Every image is scanned, gets an SBOM, and is signed in CI. The cluster refuses anything CI didn't sign. ArgoCD deploys from Git, and Argo Rollouts releases each version as a canary that aborts itself if `/healthz` fails.

Built with Terraform, GitHub Actions, Trivy, Cosign, Kyverno, ArgoCD and Argo Rollouts. The design notes are in [SPEC.md](SPEC.md), [ARCH.md](ARCH.md) and [docs/CORE.md](docs/CORE.md).

## At a glance

All measured on 2 Jan 2027 from GitHub run history, ECR and the live cluster, not estimated.

| | |
|---|---|
| Push to signed image in ECR | **2.1 min** median, 4.0 min worst, over 38 releases (target under 10) |
| Broken release to automatic abort | **165 to 226 s** in 3 live drills (target under 300), stable Service still `ok` after each |
| Images in `prod` that CI didn't sign | **0**: Kyverno denies them at admission, fail closed |
| Canary analyses on the cluster | **5 of 5** on the cluster promoted after 3 good `/healthz` checks each |
| Final image | **3.8 MB** compressed in ECR, distroless, non-root, read-only root filesystem |
| Throughput of one instance (local) | **~44k req/s** at 50 clients, p99 5.1 ms ([details](#load-test)) |
| Long-lived AWS keys in CI | **0**: GitHub OIDC only, one role per workflow |
| Go test coverage | **77.3%** of statements, run with `-race` |
| Code | 172 lines of Go, 374 of Terraform, 149 of workflows, 121 of Kubernetes YAML, 66 of bash |

## Architecture

```mermaid
flowchart TD
    dev([git push]) --> ci
    subgraph gha["GitHub Actions"]
        ci["ci.yml<br/>gate, build, smoke test"] --> trivy["Trivy<br/>SBOM + CVE gate"]
        trivy --> cosign["Cosign keyless<br/>sign + attest SBOM"]
        infra["infra.yml<br/>plan / apply / destroy"]
    end
    subgraph aws["AWS eu-north-1"]
        ecr[("ECR<br/>immutable tags")]
        s3[("S3 state")]
        subgraph eks["EKS 1.37, 2 nodes"]
            argocd["ArgoCD"]
            kyv["Kyverno<br/>verify-images"]
            ro["Argo Rollouts<br/>canary + analysis"]
            app["delivery-app pods"]
        end
    end
    git[("deploy/app on main")]
    ci -- "OIDC: github-ci" --> ecr
    cosign --> ecr
    cosign -- "commit new digest" --> git
    infra -- "OIDC: github-infra" --> s3
    infra -- terraform --> eks
    argocd -- "polls" --> git
    argocd --> ro --> app
    kyv -- "checks signature" --> ecr
    kyv -. "admits or denies" .-> app
```

- **No NAT gateway.** The nodes sit in public subnets with public IPs, which saves about $32 a month. Pods get no inbound traffic, because both Services are ClusterIP.
- **CI never talks to the cluster.** It writes a digest into Git, and ArgoCD pulls it. The `github-ci` role can push to one ECR repo and nothing else.
- **Roles live in a separate bootstrap stack**, so the role that applies the cluster can't create IAM roles.

## How a release ships

```mermaid
sequenceDiagram
    participant Dev as git push
    participant CI as ci.yml
    participant ECR
    participant Git as main
    participant Argo as ArgoCD
    participant K as Kyverno
    participant R as Rollouts
    Dev->>CI: check.sh (fmt, vet, race tests, terraform validate, workflow lint)
    CI->>CI: docker build, smoke test /healthz, Trivy SBOM + CVE gate
    CI->>ECR: push, then sign and attest the digest (keyless, OIDC)
    CI->>ECR: cosign verify + verify-attestation
    CI->>Git: commit "deploy: sha7" (the new digest in rollout.yaml)
    Argo->>Git: poll, within about 3 min
    Argo->>R: apply the new Rollout spec
    R->>K: create the canary pod
    K->>ECR: is it signed by ci.yml on main?
    K-->>R: admitted
    R->>R: canary Ready, then /healthz x3, 10 s apart
    R-->>Argo: promoted, old pods scaled down
```

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/img/release-steps-dark.svg">
  <img alt="Bar chart of one release's step times: check.sh 30 s, docker build 27 s, ECR push 21 s, Trivy 21 s, setup 17 s, cosign sign 8 s, verify 6 s, deploy commit 1 s" src="docs/img/release-steps-light.svg">
</picture>

## Canary and rollback

```mermaid
stateDiagram-v2
    [*] --> Healthy
    Healthy --> Canary: new digest synced
    Canary --> Aborted: not Ready within 60 s
    Canary --> Analysing: canary pod Ready
    Analysing --> Aborted: 2 failed checks in a row
    Analysing --> Healthy: 3 good checks, promoted
    Aborted --> Healthy: Git reverted, stable never stopped serving
```

One canary pod runs beside the two stable pods, and users only ever reach the stable Service. A release whose pods never get Ready is aborted by the progress deadline. One that gets Ready but then fails `/healthz` is aborted by the analysis.

`scripts/rollback_drill.sh` tests this for real: it pushes a release that answers `/healthz` with 500, waits for the abort, checks that the stable Service still answers `ok`, and reverts its own commit.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/img/rollback-dark.svg">
  <img alt="Bar chart of three rollback drills: 196 s, 165 s and 226 s from push to abort, all under the 300 s target" src="docs/img/rollback-light.svg">
</picture>

The time includes ArgoCD noticing the commit (it polls about every 3 minutes), which is why it varies.

Every analysis the cluster has run, read from the live cluster:

![AnalysisRuns: five successful, each with measurements ok,ok,ok](docs/img/term-canary.png)

## Supply-chain check, live

Kyverno checks every pod in `prod`, including init and ephemeral containers. An image passes only if it has a keyless Cosign signature whose certificate says `ci.yml` on `main` of this repo. CI signs only after the Trivy gate passes, so "signed" also means "scanned". Both checks below are server-side dry runs, so nothing is created:

![kubectl dry runs: an unsigned image is denied by Kyverno, the CI-signed digest is admitted](docs/img/term-admission.png)

## Running on EKS

![kubectl: two Ready nodes, Rollout 2/2, two Running pods, /version returns the release commit, /healthz ok, ArgoCD Synced and Healthy](docs/img/term-cluster.png)

`/version` answers with the commit that built the running image, `3e129b2` here, so you can check what's live against Git.

## Numbers

### Build time

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/img/build-time-dark.svg">
  <img alt="Line chart of build time for 38 releases: under 1 minute before the image job existed, then between 1.3 and 4.0 minutes" src="docs/img/build-time-light.svg">
</picture>

### SLOs

| SLI | Target | Measured |
|---|---|---|
| Build time, P95 of successful `main` runs | under 10 min | 3.6 min over 38 runs |
| Deploy success, `main` runs that passed | 99% | 38/42 (90%), a miss; see [docs/slo.md](docs/slo.md) |
| Provisioning success, `infra apply` runs | 99% | 6/7 |
| Rollback time, push to abort | under 5 min | 196 s, 165 s, 226 s |
| Images scanned and signed | 100% | enforced at admission |

Deploy success misses its target, and I've left it that way on purpose: the 4 failures are real failed runs on `main`, among them a commit I pushed with half its files. [docs/slo.md](docs/slo.md) explains each number and how it's measured. `./scripts/slo.sh` reprints them from run history.

### Load test

`hey` against `GET /version`, 15 s at each level. The client and the server ran on the same 4-vCPU dev machine with no network in between, so read this as a ceiling for the code, not as a number for the cluster. No request failed at any level, and the process used 18 MB of RAM after the run.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/img/load-dark.svg">
  <img alt="Two charts: throughput peaks at about 44 thousand requests per second at 50 clients; p99 latency rises from 0.4 ms at 1 client to 19.9 ms at 200" src="docs/img/load-light.svg">
</picture>

| Clients | Requests/s | p50 | p95 | p99 | Errors |
|---:|---:|---:|---:|---:|---:|
| 1 | 4,237 | 0.2 ms | 0.3 ms | 0.4 ms | 0 |
| 10 | 33,927 | 0.2 ms | 0.7 ms | 1.3 ms | 0 |
| 50 | 44,160 | 0.9 ms | 3.0 ms | 5.1 ms | 0 |
| 100 | 38,587 | 2.0 ms | 7.1 ms | 10.9 ms | 0 |
| 200 | 39,708 | 4.0 ms | 13.4 ms | 19.9 ms | 0 |

Past 50 clients, throughput stops growing and only the latency rises: at that point the load generator and the server are fighting over the same 4 cores.

## Visual references by milestone

Pictures from each tool's official docs, each with a note on where this repo does it differently. They're linked, not copied, so each one stays with its source.

### M1–M2: the service, the gate, and AWS login from CI

<img alt="Go net/http client timeouts" src="https://blog.cloudflare.com/_emdash/api/media/file/01KW451114VD7S5MBSQ8QYV9VA.png" width="720">

[Source](https://blog.cloudflare.com/the-complete-guide-to-golang-net-http-timeouts/). This is the client side. The server in `app/main.go` sets the matching `ReadHeaderTimeout`, against slow clients, and `IdleTimeout`, the grey "Idle" block.

<img alt="GitHub Actions OIDC with a cloud provider" src="https://raw.githubusercontent.com/github/docs/main/assets/images/help/actions/oidc-architecture.png" width="720">

[Source](https://github.com/github/docs/blob/main/assets/images/help/actions/oidc-architecture.png). Our cloud provider is AWS STS. CI swaps its OIDC token for the `github-ci` role, which only trusts `main` of this repo, so there are no long-lived keys in GitHub.

### M3: the EKS cluster

<img alt="EKS subnets, public and private" src="https://raw.githubusercontent.com/aws/aws-eks-best-practices/mainline/latest/bpg/images/networking/subnet_image.png" width="720">

[Source](https://github.com/aws/aws-eks-best-practices/blob/mainline/latest/bpg/images/networking/subnet_image.png). The recommended design keeps nodes in private subnets behind NAT. We put them in public subnets to save about $32 a month, so each node has a public IP. Production would go private.

<img alt="Kubernetes components" src="https://raw.githubusercontent.com/kubernetes/website/main/static/images/docs/components-of-kubernetes.png" width="720">

[Source](https://github.com/kubernetes/website/blob/main/static/images/docs/components-of-kubernetes.png). On EKS, AWS runs the whole control plane box and we never see it. We run only the nodes: 2 of them, with kubelet and kube-proxy.

<img alt="EKS authentication flow" src="https://raw.githubusercontent.com/aws/aws-eks-best-practices/mainline/latest/bpg/images/eks-auth-flow.jpg" width="720">

[Source](https://github.com/aws/aws-eks-best-practices/blob/mainline/latest/bpg/images/eks-auth-flow.jpg). We use the top path, the access API (`authentication_mode = "API"`). `github-infra` gets admin as the cluster creator, and a human role gets an access entry. There is no `aws-auth` ConfigMap.

### M4: image build and scan

<img alt="Trivy overview" src="https://raw.githubusercontent.com/aquasecurity/trivy/main/docs/imgs/overview.png" width="720">

[Source](https://github.com/aquasecurity/trivy/blob/main/docs/imgs/overview.png). We use one cell of this: a container image, checked for vulnerabilities. It fails on any CRITICAL or HIGH finding that has a fix. The config and secret scanners are off.

<img alt="Docker GitHub builder architecture" src="https://raw.githubusercontent.com/docker/docs/main/content/manuals/build/ci/github-actions/github-builder-architecture/images/architecture-overview.png" width="720">

[Source](https://github.com/docker/docs/blob/main/content/manuals/build/ci/github-actions/github-builder-architecture/images/architecture-overview.png). This builder adds provenance, an SBOM and a signed cache. We use a plain `docker build` on the runner to keep the job small and easy to read, and add the SBOM and signing ourselves with Trivy and Cosign.

### M5: SBOM and keyless signing

<img alt="Fulcio authentication" src="https://raw.githubusercontent.com/sigstore/docs/main/static/fulcio-2-authentication.png" width="720">

[Source](https://github.com/sigstore/docs/blob/main/static/fulcio-2-authentication.png). Our issuer isn't an email provider. It's `token.actions.githubusercontent.com`, and the subject is the workflow (`ci.yml` on `main`), not a person. The same OIDC token that logs in to AWS also gets the signing certificate.

<img alt="Rekor transparency log inclusion" src="https://raw.githubusercontent.com/sigstore/docs/main/static/fulcio-6-transparency-log-inclusion.png" width="720">

[Source](https://github.com/sigstore/docs/blob/main/static/fulcio-6-transparency-log-inclusion.png). The flow is the same here. The signature and the SBOM attestation each get a public Rekor entry, so every release leaves 2 records.

### M6: admission control and GitOps

<img alt="Kubernetes admission phases" src="https://raw.githubusercontent.com/kyverno/website/main/src/content/docs/docs/guides/assets/kubernetes-admission-controllers.png" width="720">

[Source](https://github.com/kyverno/website/blob/main/src/content/docs/docs/guides/assets/kubernetes-admission-controllers.png). Our deny happens in the last box, validating admission. `--dry-run=server` runs every box except "Persisted to etcd", which is why the smoke test can check admission without creating anything.

<img alt="ArgoCD architecture" src="https://raw.githubusercontent.com/argoproj/argo-cd/master/docs/assets/argocd_architecture.png" width="720">

[Source](https://github.com/argoproj/argo-cd/blob/master/docs/assets/argocd_architecture.png). One cluster here, not dev, staging and several regions. There is no webhook from Git: ArgoCD polls about every 3 minutes. The "PR merge" box is our CI deploy commit.

### M7: canary releases

<img alt="Argo Rollouts canary" src="https://raw.githubusercontent.com/argoproj/argo-rollouts/v1.11.0/docs/concepts-assets/canary-deployments.png" width="720">

[Source](https://github.com/argoproj/argo-rollouts/blob/v1.11.0/docs/concepts.md). We have no traffic router, so the 50% weight is a pod count: 1 canary pod beside 2 stable ones. Users only ever reach the stable Service, and the analysis judges the canary.

<img alt="Argo Rollouts architecture" src="https://raw.githubusercontent.com/argoproj/argo-rollouts/v1.11.0/docs/architecture-assets/argo-rollout-architecture.png" width="720">

[Source](https://github.com/argoproj/argo-rollouts/blob/v1.11.0/docs/architecture.md). There's no ingress or service mesh box here, and the metric provider is a web call to `/healthz`, not Prometheus.

<img alt="Argo Rollouts blue-green" src="https://raw.githubusercontent.com/argoproj/argo-rollouts/v1.11.0/docs/concepts-assets/blue-green-deployments.png" width="720">

[Source](https://github.com/argoproj/argo-rollouts/blob/v1.11.0/docs/concepts.md). The strategy we didn't pick. Blue-green needs a full second set of pods, which on two small nodes doubles the cost.

## Repo layout

```
app/                  Go service: /healthz, /version, JSON logs, graceful shutdown
infra/bootstrap/      once per account: state bucket, ECR, OIDC, IAM roles, budget
infra/cluster/        per session: VPC, EKS, nodes, ArgoCD, Kyverno, Rollouts
deploy/               Kyverno policy and the ArgoCD app
deploy/app/           what ArgoCD syncs: Rollout, Services, AnalysisTemplate
scripts/              check.sh (the gate), scan.sh, slo.sh, rollback_drill.sh
.github/workflows/    ci.yml (every push), infra.yml (by hand)
```

## Cluster

Run the `infra` workflow by hand (Actions → infra → Run workflow) with `plan`, `apply` or `destroy`.
Apply also installs ArgoCD, Kyverno and Argo Rollouts, applies the image policy and then the ArgoCD app, and ends with these checks:

- both nodes are `Ready` and the app is `Healthy` in ArgoCD
- the released digest is admitted to `prod` and an unsigned image is denied (server-side dry runs, nothing is created)
- every running pod runs the digest `main` names, and the app answers `/version`

Releases need no manual step: every push to `main` that passes CI commits its digest to `deploy/app/`, and ArgoCD rolls it out within about 3 minutes.

kubectl from your machine, as the role that has an access entry:

```bash
aws eks update-kubeconfig --name delivery --region eu-north-1
```

Destroy the cluster before ever destroying bootstrap: the cluster uses roles from bootstrap, and the node group role can't be deleted while a node group uses it.
