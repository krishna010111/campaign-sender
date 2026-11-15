output "cluster_name" {
  value = aws_eks_cluster.this.name
}

output "region" {
  value = var.region
}

output "kubernetes_version" {
  value = aws_eks_cluster.this.version
}

output "workers_asg_name" {
  description = "Watch it with: aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names <this>"
  value       = aws_autoscaling_group.node["workers"].name
}

output "node_ami" {
  value = "${data.aws_ami.eks_node.name} (${data.aws_ami.eks_node.id})"
}

output "update_kubeconfig" {
  value = "aws eks update-kubeconfig --region ${var.region} --name ${aws_eks_cluster.this.name}"
}
