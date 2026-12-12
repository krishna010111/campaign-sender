# Day 30: identities around the EKS cluster from infra/10-eks.
#
#   reader role     a person's read-only identity: an IAM role you assume (STS AssumeRole),
#                   mapped into Kubernetes by an EKS access entry -> group lab-readers -> RBAC "view"
#   OIDC provider   tells IAM/STS to trust tokens signed by this cluster's service-account issuer
#   irsa role       a pod's identity: assumed with the pod's own token (STS AssumeRoleWithWebIdentity),
#                   only by service account lab30/whoami
#   subnet tags     let Kubernetes find the subnets for a Service of type LoadBalancer
#
# Role names are variables because the playground may only allow certain names (Task 0 checks).

terraform {
  required_version = ">= 1.10"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.73"
    }
  }
}

provider "aws" {
  region = var.region
  default_tags {
    tags = { project = "campaign-sender", day = "30" }
  }
}

variable "region" {
  type    = string
  default = "us-east-1"
}

variable "cluster_name" {
  type    = string
  default = "campaign"
}

variable "reader_role_name" {
  type    = string
  default = "campaign-reader"
}

variable "irsa_role_name" {
  type    = string
  default = "campaign-irsa-whoami"
}

variable "create_oidc_provider" {
  description = "false if Task 0 showed iam:CreateOpenIDConnectProvider is denied"
  type        = bool
  default     = true
}

data "aws_caller_identity" "me" {}

data "aws_eks_cluster" "this" {
  name = var.cluster_name
}

locals {
  # e.g. oidc.eks.us-east-1.amazonaws.com/id/ABC123 (the issuer URL without https://)
  issuer_host = replace(data.aws_eks_cluster.this.identity[0].oidc[0].issuer, "https://", "")
}

# ---- A person's read-only identity ------------------------------------------------------------

# The trust policy names YOUR user ARN. In the same account, a role whose trust policy names a
# specific principal can be assumed by it without an identity policy granting sts:AssumeRole.
# (An explicit Deny anywhere still wins.)
resource "aws_iam_role" "reader" {
  name = var.reader_role_name
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { AWS = data.aws_caller_identity.me.arn }
      Action    = "sts:AssumeRole"
    }]
  })
  max_session_duration = 3600
}

# Access entry: "this IAM role may authenticate to the cluster, as a member of group lab-readers".
# What the group may DO is decided by Kubernetes RBAC (labs/day30/k8s/10-rbac-readers.yml).
resource "aws_eks_access_entry" "reader" {
  cluster_name      = var.cluster_name
  principal_arn     = aws_iam_role.reader.arn
  type              = "STANDARD"
  kubernetes_groups = ["lab-readers"]
}

# ---- A pod's identity (IRSA) ------------------------------------------------------------------

resource "aws_iam_openid_connect_provider" "cluster" {
  count = var.create_oidc_provider ? 1 : 0

  url            = data.aws_eks_cluster.this.identity[0].oidc[0].issuer
  client_id_list = ["sts.amazonaws.com"]
}

# Only the service account lab30/whoami, and only tokens meant for STS, may assume this role.
# No permission policy: `aws sts get-caller-identity` needs none, and that's all the demo calls.
resource "aws_iam_role" "irsa" {
  count = var.create_oidc_provider ? 1 : 0

  name = var.irsa_role_name
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = aws_iam_openid_connect_provider.cluster[0].arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "${local.issuer_host}:sub" = "system:serviceaccount:lab30:whoami"
          "${local.issuer_host}:aud" = "sts.amazonaws.com"
        }
      }
    }]
  })
}

# ---- Subnets a load balancer may use ----------------------------------------------------------

# infra/35-edge manages the same tags; see the note there before destroying either layer.
resource "aws_ec2_tag" "elb" {
  for_each    = toset(data.aws_eks_cluster.this.vpc_config[0].subnet_ids)
  resource_id = each.value
  key         = "kubernetes.io/role/elb"
  value       = "1"
}

# ---- Outputs ----------------------------------------------------------------------------------

output "reader_role_arn" {
  value = aws_iam_role.reader.arn
}

output "irsa_role_arn" {
  value = var.create_oidc_provider ? aws_iam_role.irsa[0].arn : ""
}

output "oidc_issuer" {
  value = data.aws_eks_cluster.this.identity[0].oidc[0].issuer
}
