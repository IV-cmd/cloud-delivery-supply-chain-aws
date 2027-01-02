# SLOs

Each target is measured, not assumed. `./scripts/slo.sh` prints the first three from GitHub run history; the rollback time comes from `./scripts/rollback_drill.sh`.

| SLI | How it's measured | Target | Measured (2 Jan 2027) |
|---|---|---|---|
| Build time | P95 (nearest rank) of successful `ci.yml` runs on `main`, start to finish | under 10 min | 3.6 min over 38 runs, worst 4.0 |
| Deploy success | successful / completed `ci.yml` runs on `main` (cancelled ones left out) | 99% | 38/42 (90%) |
| Provisioning success | successful / completed `infra apply` runs | 99% | 6/7 |
| Rollback time | from pushing a release whose `/healthz` returns 500 to the Rollout reporting it aborted | under 5 min | 196 s, 165 s, 226 s (three drills) |
| Images scanned and signed | every image `prod` will admit | 100% | enforced, not sampled: Kyverno denies any image without a `ci.yml`-on-`main` signature, and CI only signs after the scan passes |

## Reading the numbers

- Build time meets its target with room to spare. Most of a run is the Trivy scan and the ECR push.
- Deploy success misses. All 4 failures are real failed runs on `main`, among them a commit I pushed with half its files and the M5 red test that should have gone to a branch. 42 runs is too few for a 99% target to mean much: one more failure costs more than 2 points.
- Provisioning success has only 7 runs because the workflow only started naming its action (`infra apply`) in M7. Earlier runs say only `infra`, so plans and destroys can't be separated from applies. The one failure was the smoke test waiting for a stale release, a bug in the check, which is fixed.
- Rollback time includes ArgoCD noticing the commit (it polls Git about every 3 minutes), so it varies from run to run. The canary aborts when it isn't Ready within 60 s (`progressDeadlineAbort`), and users keep hitting the stable pods the whole time.

## Not covered

- No error budget or alerting: nothing pages anyone when an SLI drifts. The numbers come from someone running the script.
- Request-level SLIs (latency, error rate) need metrics from the app, which it doesn't export yet.
