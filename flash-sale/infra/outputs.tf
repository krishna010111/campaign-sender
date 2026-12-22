output "cluster_name" {
  value = aws_eks_cluster.this.name
}

output "kubernetes_version" {
  value = aws_eks_cluster.this.version
}

output "app_asg_name" {
  value = aws_autoscaling_group.node["app"].name
}

output "data_ip" {
  description = "Postgres (5432) and Redis (6379) both run on this host"
  value       = aws_instance.data.private_ip
}

output "ecr_repository_url" {
  value = aws_ecr_repository.shop.repository_url
}

output "registry" {
  value = split("/", aws_ecr_repository.shop.repository_url)[0]
}

output "node_ami" {
  value = data.aws_ami.eks_node.name
}
