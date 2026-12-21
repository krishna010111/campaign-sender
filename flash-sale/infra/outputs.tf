output "cluster_name" {
  value = aws_eks_cluster.this.name
}

output "kubernetes_version" {
  value = aws_eks_cluster.this.version
}

output "app_asg_name" {
  value = aws_autoscaling_group.node["app"].name
}

output "postgres_ip" {
  value = aws_instance.postgres.private_ip
}

output "redis_ip" {
  value = aws_instance.redis.private_ip
}

output "data_instance_ids" {
  value = [aws_instance.postgres.id, aws_instance.redis.id]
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
