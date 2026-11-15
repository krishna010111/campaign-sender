# Layer 10: the EKS cluster. Its nodes are in nodes.tf (self-managed Auto Scaling groups, because
# the KodeKloud playground does not allow eks:CreateNodegroup), its IAM roles in iam.tf.
#
#   system  ASG: 1 x t3.medium, always on. API, provider, Redis, KEDA, metrics-server.
#   workers ASG: 0..3 x t3.small, tainted so only campaign-worker pods land there.
#                scripts/node-scaler.sh changes its size; KEDA changes the worker pod count.
#
# Networking: the default VPC's public subnets. Nodes get public IPs, so they can pull images
# and reach AWS APIs without a NAT gateway. Fine for a throwaway lab; in a real account nodes go
# in private subnets (your own VPC from Day 4-5 of the plan).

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
    public_access_cidrs     = var.public_access_cidrs
  }

  # Access entries (the EKS API), not the old aws-auth ConfigMap. Whoever runs terraform apply
  # becomes cluster admin, which is what lets Ansible run kubectl/helm right after.
  # Policies must be attached before EKS uses the role, or cluster creation fails / hangs.
  depends_on = [aws_iam_role_policy_attachment.cluster]

  access_config {
    authentication_mode                         = "API"
    bootstrap_cluster_creator_admin_permissions = true
  }
}
