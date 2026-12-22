# Self-managed nodes (the playground denies eks:CreateNodegroup). See campaign-sender's
# infra/10-eks/nodes.tf on the last-lab branch for the long explanation; this is the same pattern.

data "aws_ami" "eks_node" {
  owners      = ["amazon"]
  most_recent = true
  filter {
    name   = "name"
    values = ["amazon-eks-node-al2023-x86_64-standard-${var.kubernetes_version}-v*"]
  }
}

# The only instance profile name the playground lets us create.
resource "aws_iam_instance_profile" "node" {
  name = "ecsInstanceRole"
  role = local.node_role_ref
}

resource "aws_eks_access_entry" "node" {
  cluster_name  = aws_eks_cluster.this.name
  principal_arn = local.node_role_arn
  type          = "EC2_LINUX"
}

locals {
  # ONE node group. The playground kills instances beyond ~5 running at once (seen 22 Dec: a 6th
  # instance was terminated every 2-4 minutes). Runner + data host + 3 app nodes = 5, so there is
  # no separate system node: coredns and metrics-server run on the app nodes too.
  node_groups = {
    app = {
      instance_type = "t3.small"
      min           = 1
      max           = var.app_nodes_max
      desired       = var.app_nodes_max
      kubelet_flags = ["--node-labels=role=app"]
    }
  }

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

  vpc_security_group_ids = [aws_eks_cluster.this.vpc_config[0].cluster_security_group_id]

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
  tag {
    key                 = "kubernetes.io/cluster/${var.cluster_name}"
    value               = "owned"
    propagate_at_launch = true
  }

  depends_on = [aws_eks_access_entry.node]

  lifecycle {
    # The runner owns desired capacity during the experiments (scenario 6 starts from 1 node).
    ignore_changes = [desired_capacity, min_size]
  }
}
