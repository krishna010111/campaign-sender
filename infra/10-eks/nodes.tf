# Self-managed worker nodes: our own Auto Scaling groups of EKS-optimised EC2 instances that
# register themselves with the cluster.
#
# Why not managed node groups (aws_eks_node_group)? The KodeKloud playground does not grant
# eks:CreateNodegroup. This file does by hand what a managed node group does for you:
#
#   managed node group does...                     here
#   picks the EKS AMI for the cluster version      data "aws_ami" "eks_node"
#   creates an instance profile for the role       aws_iam_instance_profile (name forced: see below)
#   lets the role's nodes join the cluster         aws_eks_access_entry type EC2_LINUX
#   writes the bootstrap user data                 local.node_user_data (nodeadm NodeConfig)
#   creates and tags an Auto Scaling group         aws_autoscaling_group
#   drains nodes before replacing them             (nothing: we lose this)

# Amazon Linux 2023 EKS-optimised AMI for this Kubernetes version.
data "aws_ami" "eks_node" {
  owners      = ["amazon"]
  most_recent = true
  filter {
    name   = "name"
    values = ["amazon-eks-node-al2023-x86_64-standard-${var.kubernetes_version}-v*"]
  }
}

# The playground lets us create exactly one instance profile, and only under this name
# (policy AWS_EKSECSWithConditions, statement IAMIP). The name says ECS; the role inside is our
# EKS node role. In a real account you'd call it e.g. campaign-node.
resource "aws_iam_instance_profile" "node" {
  name = "ecsInstanceRole"
  role = local.node_role_ref
}

# Access entry: "instances using this role are Kubernetes nodes". EKS maps the role to the
# system:nodes group so the kubelet can register. (Managed node groups create this for you.)
resource "aws_eks_access_entry" "node" {
  cluster_name  = aws_eks_cluster.this.name
  principal_arn = local.node_role_arn
  type          = "EC2_LINUX"
}

locals {
  node_groups = {
    system = {
      instance_type = "t3.medium"
      min           = 1
      max           = 1
      desired       = 1
      kubelet_flags = ["--node-labels=role=system"]
    }
    workers = {
      instance_type = "t3.small"
      min           = 0
      max           = var.worker_max_nodes
      desired       = 0
      kubelet_flags = ["--node-labels=role=workers", "--register-with-taints=dedicated=workers:NoSchedule"]
    }
  }

  # AL2023 nodes bootstrap with nodeadm, which reads a NodeConfig from user data. It needs what a
  # kubelet needs to find and trust the control plane: name, endpoint, CA, service CIDR.
  node_user_data = { for k, g in local.node_groups : k => <<-EOT
    MIME-Version: 1.0
    Content-Type: multipart/mixed; boundary="//"

    --//
    Content-Type: application/node.eks.aws

    ---
    apiVersion: node.eks.aws/v1alpha1
    kind: NodeConfig
    spec:
      cluster:
        name: ${aws_eks_cluster.this.name}
        apiServerEndpoint: ${aws_eks_cluster.this.endpoint}
        certificateAuthority: ${aws_eks_cluster.this.certificate_authority[0].data}
        cidr: ${aws_eks_cluster.this.kubernetes_network_config[0].service_ipv4_cidr}
      kubelet:
        flags:
    %{for f in g.kubelet_flags~}
          - "${f}"
    %{endfor~}

    --//--
    EOT
  }
}

resource "aws_launch_template" "node" {
  for_each = local.node_groups

  name_prefix   = "${var.cluster_name}-${each.key}-"
  image_id      = data.aws_ami.eks_node.id
  instance_type = each.value.instance_type
  user_data     = base64encode(local.node_user_data[each.key])

  iam_instance_profile {
    arn = aws_iam_instance_profile.node.arn
  }

  # The cluster security group: EKS lets the control plane and every member of this group talk
  # to each other. Pods use their node's network interfaces, so they inherit it too.
  vpc_security_group_ids = [aws_eks_cluster.this.vpc_config[0].cluster_security_group_id]

  # Hop limit 2 so pods can reach the instance metadata service through the extra network hop.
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
}

resource "aws_autoscaling_group" "node" {
  for_each = local.node_groups

  name                = "${var.cluster_name}-${each.key}"
  min_size            = each.value.min
  max_size            = each.value.max
  desired_capacity    = each.value.desired
  vpc_zone_identifier = data.aws_subnets.default.ids

  launch_template {
    id      = aws_launch_template.node[each.key].id
    version = aws_launch_template.node[each.key].latest_version
  }

  tag {
    key                 = "Name"
    value               = "${var.cluster_name}-${each.key}"
    propagate_at_launch = true
  }
  # Marks the instances as belonging to this cluster (used by the AWS cloud provider and by
  # Cluster Autoscaler's auto-discovery in accounts where it can run).
  tag {
    key                 = "kubernetes.io/cluster/${var.cluster_name}"
    value               = "owned"
    propagate_at_launch = true
  }

  # Nodes must not boot before they are allowed to join.
  depends_on = [aws_eks_access_entry.node]

  lifecycle {
    # Ansible (min, per stage) and scripts/node-scaler.sh (desired) own these after creation.
    ignore_changes = [desired_capacity, min_size]
  }
}
