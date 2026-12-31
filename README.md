# Cloud Delivery Pipeline with Supply-Chain Security (AWS)

A small Go service and the pipeline that ships it to AWS EKS: Terraform, GitHub Actions, Trivy, Cosign, Kyverno, ArgoCD and Argo Rollouts. Work in progress; see [SPEC.md](SPEC.md) and [ARCH.md](ARCH.md). Run the checks with `./scripts/check.sh`.

## Bootstrap (once per AWS account)

`infra/bootstrap` creates the state bucket, ECR repo, GitHub OIDC role and a budget alert.
The bucket it stores state in doesn't exist yet on the first run, so apply with local state, then move it:

```bash
cd infra/bootstrap
printf 'terraform {\n  backend "local" {}\n}\n' > backend_override.tf   # gitignored
terraform init && terraform apply -var budget_email=you@example.com
bucket=$(terraform output -raw state_bucket)
rm backend_override.tf && terraform init -migrate-state -backend-config=bucket=$bucket && rm terraform.tfstate*
```
