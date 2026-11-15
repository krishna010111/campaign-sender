# Layer 10: the EKS cluster and its two node groups.
#
#   system  node group: 1 x t3.medium, always on. API, provider, Redis, KEDA, Cluster Autoscaler.
#   workers node group: 0..3 x t3.small, tainted so only campaign-worker pods land there.
#                       Cluster Autoscaler changes its size; KEDA changes the worker pod count.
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

# Launch templates only to set two things the defaults get wrong for us:
#  - IMDS hop limit 2: pods (Cluster Autoscaler) reach the instance metadata service through one
#    extra network hop; with the default of 1 they cannot get the node role's credentials.
#  - a 20 GB gp3 root volume (the playground allows up to 30 GB).
# No AMI is set, so EKS still picks the right Amazon Linux 2023 image for the cluster version.
resource "aws_launch_template" "node" {
  for_each = toset(["system", "workers"])

  name_prefix = "${var.cluster_name}-${each.key}-"

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 2
  }

  block_device_mappings {
    device_name = "/dev/xvda"
    ebs {
      volume_size           = 20
      volume_type           = "gp3"
      delete_on_termination = true
    }
  }

  tag_specifications {
    resource_type = "instance"
    tags          = { Name = "${var.cluster_name}-${each.key}" }
  }
}

resource "aws_eks_node_group" "system" {
  cluster_name    = aws_eks_cluster.this.name
  node_group_name = "system"
  node_role_arn   = local.node_role_arn
  subnet_ids      = data.aws_subnets.default.ids
  instance_types  = ["t3.medium"]
  ami_type        = "AL2023_x86_64_STANDARD"

  launch_template {
    id      = aws_launch_template.node["system"].id
    version = aws_launch_template.node["system"].latest_version
  }

  scaling_config {
    min_size     = 1
    desired_size = 1
    max_size     = 1
  }

  labels = { role = "system" }

  depends_on = [aws_iam_role_policy_attachment.node]
}

resource "aws_eks_node_group" "workers" {
  cluster_name    = aws_eks_cluster.this.name
  node_group_name = "workers"
  node_role_arn   = local.node_role_arn
  subnet_ids      = data.aws_subnets.default.ids
  instance_types  = ["t3.small"]
  ami_type        = "AL2023_x86_64_STANDARD"

  launch_template {
    id      = aws_launch_template.node["workers"].id
    version = aws_launch_template.node["workers"].latest_version
  }

  # Created EMPTY. After that, Ansible owns min/desired per scaling stage (docs/scaling-stages.md):
  # stages 1-3 pin it at 1 node, stages 4-5 set min 0 and let Cluster Autoscaler move desired.
  scaling_config {
    min_size     = 0
    desired_size = 0
    max_size     = var.worker_max_nodes
  }

  labels = { role = "workers" }

  depends_on = [aws_iam_role_policy_attachment.node]

  taint {
    key    = "dedicated"
    value  = "workers"
    effect = "NO_SCHEDULE"
  }

  lifecycle {
    # Ansible (min) and Cluster Autoscaler (desired) own these from now on. Without this, every
    # terraform apply would reset the group to 0 nodes in the middle of a campaign.
    ignore_changes = [scaling_config[0].desired_size, scaling_config[0].min_size]
  }
}

# Scale-from-zero: when the group has 0 nodes, Cluster Autoscaler has no node to look at, so it
# reads these ASG tags to learn what a new node WOULD look like (its label and taint), and
# therefore whether a Pending worker pod would fit on it.
# (EKS already tags managed node group ASGs with k8s.io/cluster-autoscaler/enabled and
# k8s.io/cluster-autoscaler/<cluster>, which is how the autoscaler discovers them.)
locals {
  workers_asg_name = aws_eks_node_group.workers.resources[0].autoscaling_groups[0].name
  workers_asg_tags = {
    "k8s.io/cluster-autoscaler/node-template/label/role"      = "workers"
    "k8s.io/cluster-autoscaler/node-template/taint/dedicated" = "workers:NoSchedule"
  }
}

resource "aws_autoscaling_group_tag" "workers_template" {
  for_each = local.workers_asg_tags

  autoscaling_group_name = local.workers_asg_name
  tag {
    key                 = each.key
    value               = each.value
    propagate_at_launch = false
  }
}

# Cluster Autoscaler runs as a pod and, without IRSA, uses the NODE role's credentials.
# That means every pod on every node could resize node groups: too broad for production
# (there you'd use IRSA or Pod Identity, plan Day 18). The write actions are at least limited
# to ASGs tagged as belonging to this cluster.
resource "aws_iam_role_policy" "cluster_autoscaler" {
  count = var.manage_autoscaler_iam ? 1 : 0

  name = "${var.cluster_name}-cluster-autoscaler"
  role = local.node_role_ref

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "Read"
        Effect = "Allow"
        Action = [
          "autoscaling:DescribeAutoScalingGroups",
          "autoscaling:DescribeAutoScalingInstances",
          "autoscaling:DescribeLaunchConfigurations",
          "autoscaling:DescribeScalingActivities",
          "autoscaling:DescribeTags",
          "ec2:DescribeImages",
          "ec2:DescribeInstanceTypes",
          "ec2:DescribeLaunchTemplateVersions",
          "ec2:GetInstanceTypesFromInstanceRequirements",
          "eks:DescribeNodegroup",
        ]
        Resource = "*"
      },
      {
        Sid    = "ResizeOnlyThisClustersGroups"
        Effect = "Allow"
        Action = [
          "autoscaling:SetDesiredCapacity",
          "autoscaling:TerminateInstanceInAutoScalingGroup",
        ]
        Resource = "*"
        Condition = {
          StringEquals = {
            "aws:ResourceTag/k8s.io/cluster-autoscaler/${var.cluster_name}" = "owned"
          }
        }
      },
    ]
  })
}
