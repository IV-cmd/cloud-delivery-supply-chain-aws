# One-time foundations that outlive every cluster: state bucket, image registry,
# the role GitHub Actions assumes, and a budget alarm. First apply runs with
# local state, then the state is moved into the bucket it created (see README).
terraform {
  required_version = ">= 1.11" # S3 use_lockfile is GA from 1.11
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 6.0" }
  }
  backend "s3" {
    key          = "bootstrap.tfstate"
    region       = "eu-north-1"
    use_lockfile = true
  }
}

provider "aws" {
  region = "eu-north-1"
  default_tags {
    tags = { project = "cloud-delivery-supply-chain-aws" }
  }
}

# GitHub puts owner and repo ids in the OIDC subject, so a renamed or re-created repo can't match.
variable "github_repo" {
  default = "IV-cmd@205411834/cloud-delivery-supply-chain-aws@1519768394"
}

variable "budget_email" {
  type = string
  validation {
    condition     = can(regex("^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$", var.budget_email))
    error_message = "budget_email must be an email address."
  }
}

data "aws_caller_identity" "me" {}

# New buckets already block public access and encrypt by default; versioning lets us recover a bad state write.
resource "aws_s3_bucket" "state" {
  bucket = "tfstate-${data.aws_caller_identity.me.account_id}-eu-north-1"
  lifecycle { prevent_destroy = true }
}

resource "aws_s3_bucket_versioning" "state" {
  bucket = aws_s3_bucket.state.id
  versioning_configuration { status = "Enabled" }
}

resource "aws_ecr_repository" "app" {
  name                 = "delivery-app"
  image_tag_mutability = "IMMUTABLE"
  image_scanning_configuration { scan_on_push = true }
}

resource "aws_iam_openid_connect_provider" "github" {
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
}

# ci: jobs on main of this repo. infra: only jobs that run in the GitHub "infra" environment.
data "aws_iam_policy_document" "trust" {
  for_each = { ci = "ref:refs/heads/main", infra = "environment:infra" }
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["repo:${var.github_repo}:${each.value}"]
    }
  }
}

resource "aws_iam_role" "ci" {
  name               = "github-ci"
  assume_role_policy = data.aws_iam_policy_document.trust["ci"].json
}

data "aws_iam_policy_document" "push" {
  statement {
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"] # this action has no resource-level scoping
  }
  statement {
    actions = ["ecr:BatchCheckLayerAvailability", "ecr:BatchGetImage", "ecr:CompleteLayerUpload", "ecr:DescribeImages",
    "ecr:GetDownloadUrlForLayer", "ecr:InitiateLayerUpload", "ecr:PutImage", "ecr:UploadLayerPart"]
    resources = [aws_ecr_repository.app.arn]
  }
}

resource "aws_iam_role_policy" "push" {
  role   = aws_iam_role.ci.id
  policy = data.aws_iam_policy_document.push.json
}

# EKS roles live here, not in the cluster stack, so github-infra needs no IAM write access at all.
data "aws_iam_policy_document" "assume" {
  for_each = { cluster = "eks.amazonaws.com", node = "ec2.amazonaws.com", kyverno = "pods.eks.amazonaws.com" }
  statement {
    actions = ["sts:AssumeRole", "sts:TagSession"]
    principals {
      type        = "Service"
      identifiers = [each.value]
    }
  }
}

resource "aws_iam_role" "cluster" {
  name               = "eks-delivery-cluster"
  assume_role_policy = data.aws_iam_policy_document.assume["cluster"].json
}

resource "aws_iam_role_policy_attachment" "cluster" {
  role       = aws_iam_role.cluster.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKSClusterPolicy"
}

resource "aws_iam_role" "node" {
  name               = "eks-delivery-node"
  assume_role_policy = data.aws_iam_policy_document.assume["node"].json
}

resource "aws_iam_role_policy_attachment" "node" {
  for_each   = toset(["AmazonEKSWorkerNodePolicy", "AmazonEKS_CNI_Policy", "AmazonEC2ContainerRegistryReadOnly"])
  role       = aws_iam_role.node.name
  policy_arn = "arn:aws:iam::aws:policy/${each.key}"
}

# Kyverno's admission controller reads signatures from ECR through EKS Pod Identity.
resource "aws_iam_role" "kyverno" {
  name               = "eks-delivery-kyverno"
  assume_role_policy = data.aws_iam_policy_document.assume["kyverno"].json
}

data "aws_iam_policy_document" "kyverno" {
  statement {
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }
  statement {
    actions   = ["ecr:BatchGetImage", "ecr:GetDownloadUrlForLayer", "ecr:DescribeImages", "ecr:ListImages"]
    resources = [aws_ecr_repository.app.arn]
  }
}

resource "aws_iam_role_policy" "kyverno" {
  role   = aws_iam_role.kyverno.id
  policy = data.aws_iam_policy_document.kyverno.json
}

# Managed node groups need this account-wide role; create it here rather than from CI.
resource "aws_iam_service_linked_role" "nodegroup" { aws_service_name = "eks-nodegroup.amazonaws.com" }

# infra.yml's role: builds VPCs and EKS, and may only pass the two eks-* roles above.
resource "aws_iam_role" "infra" {
  name               = "github-infra"
  assume_role_policy = data.aws_iam_policy_document.trust["infra"].json
}

data "aws_iam_policy_document" "infra" {
  statement {
    actions   = ["ec2:*", "eks:*"]
    resources = ["*"]
  }
  statement {
    actions   = ["iam:GetRole", "iam:ListAttachedRolePolicies"] # EKS checks these roles with the caller's rights
    resources = ["arn:aws:iam::${data.aws_caller_identity.me.account_id}:role/eks-*", "arn:aws:iam::${data.aws_caller_identity.me.account_id}:role/aws-service-role/*"]
  }
  statement {
    actions   = ["iam:PassRole"]
    resources = ["arn:aws:iam::${data.aws_caller_identity.me.account_id}:role/eks-*"]
    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["eks.amazonaws.com", "pods.eks.amazonaws.com"]
    }
  }
  statement {
    actions   = ["iam:CreateServiceLinkedRole"]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "iam:AWSServiceName"
      values   = ["eks.amazonaws.com", "eks-nodegroup.amazonaws.com", "autoscaling.amazonaws.com"]
    }
  }
  statement {
    actions   = ["s3:ListBucket", "s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
    resources = [aws_s3_bucket.state.arn, "${aws_s3_bucket.state.arn}/cluster.tfstate*"]
  }
}

resource "aws_iam_role_policy" "infra" {
  role   = aws_iam_role.infra.id
  policy = data.aws_iam_policy_document.infra.json
}

# Credits hide real spend, so the budget ignores them.
resource "aws_budgets_budget" "monthly" {
  name         = "monthly"
  budget_type  = "COST"
  limit_amount = "100"
  limit_unit   = "USD"
  time_unit    = "MONTHLY"
  cost_types { include_credit = false }
  dynamic "notification" {
    for_each = [50, 80]
    content {
      comparison_operator        = "GREATER_THAN"
      threshold                  = notification.value
      threshold_type             = "PERCENTAGE"
      notification_type          = "ACTUAL"
      subscriber_email_addresses = [var.budget_email]
    }
  }
}

output "state_bucket" { value = aws_s3_bucket.state.bucket }
output "ci_role_arn" { value = aws_iam_role.ci.arn }
output "infra_role_arn" { value = aws_iam_role.infra.arn }
output "ecr_repository_url" { value = aws_ecr_repository.app.repository_url }
