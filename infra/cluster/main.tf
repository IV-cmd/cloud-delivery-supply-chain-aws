# EKS cluster on public subnets with no NAT gateway (saves ~$32/month), two free-tier nodes.
terraform {
  required_version = ">= 1.11"
  required_providers {
    aws  = { source = "hashicorp/aws", version = "~> 6.0" }
    helm = { source = "hashicorp/helm", version = "~> 3.0" }
  }
  backend "s3" {
    bucket       = "tfstate-452630323452-eu-north-1"
    key          = "cluster.tfstate"
    region       = "eu-north-1"
    use_lockfile = true
  }
}

provider "aws" {
  region = "eu-north-1"
  default_tags { tags = { project = "cloud-delivery-supply-chain-aws" } }
}

locals {
  name = "delivery"
  azs  = ["eu-north-1a", "eu-north-1b"] # EKS needs subnets in at least two zones
  # set on the chart and on the Pod Identity mapping, so a chart default can't drift from the mapping
  kyverno_sa = "kyverno-admission-controller"
}

resource "aws_vpc" "main" {
  cidr_block           = "10.0.0.0/16"
  enable_dns_hostnames = true # nodes must resolve the cluster endpoint
}

resource "aws_internet_gateway" "main" { vpc_id = aws_vpc.main.id }

resource "aws_subnet" "public" {
  count                   = length(local.azs)
  vpc_id                  = aws_vpc.main.id
  availability_zone       = local.azs[count.index]
  cidr_block              = cidrsubnet(aws_vpc.main.cidr_block, 4, count.index)
  map_public_ip_on_launch = true # without NAT, nodes reach ECR and the API through their own public IP
  tags                    = { "kubernetes.io/role/elb" = "1" }
}

# Subnets with no explicit route table use the VPC's main one.
resource "aws_route" "internet" {
  route_table_id         = aws_vpc.main.main_route_table_id
  destination_cidr_block = "0.0.0.0/0"
  gateway_id             = aws_internet_gateway.main.id
}

resource "aws_eks_cluster" "main" {
  name     = local.name
  version  = "1.37"
  role_arn = "arn:aws:iam::452630323452:role/eks-delivery-cluster" # roles live in bootstrap
  vpc_config { subnet_ids = aws_subnet.public[*].id }
  access_config {
    authentication_mode                         = "API"
    bootstrap_cluster_creator_admin_permissions = true # the CI infra role
  }
}

resource "aws_eks_node_group" "main" {
  cluster_name   = aws_eks_cluster.main.name
  node_role_arn  = "arn:aws:iam::452630323452:role/eks-delivery-node"
  subnet_ids     = aws_subnet.public[*].id
  ami_type       = "AL2023_x86_64_STANDARD"
  instance_types = ["c7i-flex.large"] # free-tier eligible on this plan
  scaling_config {
    desired_size = 2
    min_size     = 1
    max_size     = 2
  }
  depends_on = [aws_route.internet] # on destroy, nodes go before the route and gateway
}

# kubectl access for my own role; CI keeps admin as the cluster creator.
resource "aws_eks_access_entry" "human" {
  cluster_name  = aws_eks_cluster.main.name
  principal_arn = "arn:aws:iam::452630323452:role/managed/AccountFullAccessRole" # the path is part of the ARN
}

resource "aws_eks_access_policy_association" "human" {
  cluster_name  = aws_eks_cluster.main.name
  principal_arn = aws_eks_access_entry.human.principal_arn
  policy_arn    = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"
  access_scope { type = "cluster" }
}

data "aws_eks_cluster_auth" "main" { name = aws_eks_cluster.main.name }

provider "helm" {
  kubernetes = {
    host                   = aws_eks_cluster.main.endpoint
    cluster_ca_certificate = base64decode(aws_eks_cluster.main.certificate_authority[0].data)
    token                  = data.aws_eks_cluster_auth.main.token
  }
}

resource "helm_release" "argocd" {
  name             = "argocd"
  repository       = "oci://ghcr.io/argoproj/argo-helm"
  chart            = "argo-cd"
  version          = "10.21.2"
  namespace        = "argocd"
  create_namespace = true
  depends_on       = [aws_eks_node_group.main] # on destroy, uninstall while nodes still run
}

# Pod Identity gives Kyverno the ECR read role from bootstrap; it must exist before Kyverno's pods start.
resource "aws_eks_addon" "pod_identity" {
  cluster_name = aws_eks_cluster.main.name
  addon_name   = "eks-pod-identity-agent"
  depends_on   = [aws_eks_node_group.main]
}

resource "aws_eks_pod_identity_association" "kyverno" {
  cluster_name    = aws_eks_cluster.main.name
  namespace       = "kyverno"
  service_account = local.kyverno_sa
  role_arn        = "arn:aws:iam::452630323452:role/eks-delivery-kyverno"
}

resource "helm_release" "kyverno" {
  name       = "kyverno"
  repository = "oci://ghcr.io/kyverno/charts"
  chart      = "kyverno"
  version    = "3.10.0"
  set = [
    { name = "admissionController.replicas", value = "2" }, # failurePolicy Fail: one pod down must not block prod
    { name = "admissionController.rbac.serviceAccount.name", value = local.kyverno_sa },
  ]
  namespace        = "kyverno"
  create_namespace = true
  depends_on       = [aws_eks_addon.pod_identity, aws_eks_pod_identity_association.kyverno]
}

resource "helm_release" "rollouts" {
  name             = "argo-rollouts"
  repository       = "oci://ghcr.io/argoproj/argo-helm"
  chart            = "argo-rollouts"
  version          = "2.44.3"
  namespace        = "argo-rollouts"
  create_namespace = true
  depends_on       = [aws_eks_node_group.main]
}
