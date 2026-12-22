# The EKS cluster. Same shape as campaign-sender's last-lab branch, which is what the KodeKloud
# playground actually allows (15 Nov findings):
#   - default VPC, public subnets (no NAT gateway needed)
#   - self-managed node ASGs (eks:CreateNodegroup is not granted): nodes.tf
#   - eksClusterRole / AmazonEKSNodeRole created when the lab lacks them: iam.tf
#
#   app ASG: 1..3 x t3.small  shop pods (one per node, anti-affinity) + coredns + metrics-server
#
# Instance budget: the playground kills instances beyond ~5 running at once, so the whole lab is
# runner + 1 data host (Postgres and Redis) + at most 3 nodes.

data "aws_caller_identity" "current" {}

data "aws_vpc" "default" {
  default = true
}

data "aws_subnets" "default" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default.id]
  }
  filter {
    name   = "availability-zone"
    values = var.availability_zones
  }
  filter {
    name   = "default-for-az"
    values = ["true"]
  }
}

resource "aws_eks_cluster" "this" {
  name     = var.cluster_name
  version  = var.kubernetes_version
  role_arn = local.cluster_role_arn

  vpc_config {
    subnet_ids              = data.aws_subnets.default.ids
    endpoint_public_access  = true
    endpoint_private_access = true
  }

  access_config {
    authentication_mode                         = "API"
    bootstrap_cluster_creator_admin_permissions = true
  }

  depends_on = [aws_iam_role_policy_attachment.cluster]
}

# The runner (an EC2 instance in the same VPC) sends load to the NodePort and scrapes each pod's
# /actuator/prometheus directly on its VPC IP (the VPC CNI gives pods real VPC addresses).
resource "aws_vpc_security_group_ingress_rule" "nodeports_from_vpc" {
  security_group_id = aws_eks_cluster.this.vpc_config[0].cluster_security_group_id
  cidr_ipv4         = data.aws_vpc.default.cidr_block
  ip_protocol       = "tcp"
  from_port         = 30000
  to_port           = 32767
  description       = "k6 on the runner to the shop NodePort"
}

resource "aws_vpc_security_group_ingress_rule" "pods_from_vpc" {
  security_group_id = aws_eks_cluster.this.vpc_config[0].cluster_security_group_id
  cidr_ipv4         = data.aws_vpc.default.cidr_block
  ip_protocol       = "tcp"
  from_port         = 8080
  to_port           = 8080
  description       = "runner scrapes pod metrics"
}

resource "aws_ecr_repository" "shop" {
  name                 = "shop"
  image_tag_mutability = "MUTABLE"
  force_delete         = true
}
