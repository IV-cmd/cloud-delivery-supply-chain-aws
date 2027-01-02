# Cloud Delivery Pipeline with Supply-Chain Security (AWS)

A small Go service and the pipeline that ships it to AWS EKS: Terraform, GitHub Actions, Trivy, Cosign, Kyverno, ArgoCD and Argo Rollouts. Work in progress; see [SPEC.md](SPEC.md) and [ARCH.md](ARCH.md). Run the checks with `./scripts/check.sh`.

## Bootstrap (once per AWS account)

`infra/bootstrap` creates the state bucket, ECR repo, the two GitHub OIDC roles, the EKS roles and a budget alert.
The bucket it stores state in doesn't exist yet on the first run, so apply with local state, then move it:

```bash
cd infra/bootstrap
printf 'terraform {\n  backend "local" {}\n}\n' > backend_override.tf   # gitignored
terraform init && terraform apply -var budget_email=you@example.com
bucket=$(terraform output -raw state_bucket)
rm backend_override.tf && terraform init -migrate-state -backend-config=bucket=$bucket && rm terraform.tfstate*
```

If the account already has `AWSServiceRoleForAmazonEKSNodegroup` (any earlier EKS node group creates it), import it before the first apply:
`terraform import aws_iam_service_linked_role.nodegroup arn:aws:iam::<account>:role/aws-service-role/eks-nodegroup.amazonaws.com/AWSServiceRoleForAmazonEKSNodegroup`

## Cluster

Run the `infra` workflow by hand (Actions → infra → Run workflow) with `plan`, `apply` or `destroy`.
Apply also installs ArgoCD and Kyverno, applies the image policy and then the ArgoCD app, and ends with checks:

- both nodes are `Ready` and the app is `Healthy` in ArgoCD
- the released digest is admitted to `prod` and an unsigned image is denied (server-side dry runs, nothing is created)
- `prod` serves the release named by the newest `deploy:` commit

Releases need no manual step: every push to `main` that passes CI commits its digest to `deploy/app/`, and ArgoCD rolls it out within about 3 minutes.

kubectl from your machine, as the role that has an access entry:

```bash
aws eks update-kubeconfig --name delivery --region eu-north-1
```

Destroy the cluster before ever destroying bootstrap: the cluster uses roles from bootstrap, and the node group role can't be deleted while a node group uses it.

## SLOs

Targets, how each is measured and the latest numbers are in [docs/slo.md](docs/slo.md). `./scripts/slo.sh` reprints them from run history, and `./scripts/rollback_drill.sh` re-measures rollback time against the live cluster.
