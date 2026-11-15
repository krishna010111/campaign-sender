# ElastiCache for the queue and campaign state, replacing the Redis pod.
#
# It lives in the same layer as EKS on purpose: Terraform creates independent resources in
# parallel, so the cache (~8-12 min) builds while the EKS control plane (~10-15 min) does, and
# adds almost nothing to `make up`. Only the security group rule waits for the cluster, because it
# needs the cluster's security group ID.
#
# OFF by default: the KodeKloud playground explicitly denies elasticache:CreateReplicationGroup
# (policy AWSDATAServicesWithDateCondtions). With it off, Ansible deploys a Redis pod instead.
# Set -var use_elasticache=true in an account that allows it; nothing else changes.

variable "use_elasticache" {
  type    = bool
  default = false
}

variable "redis_engine" {
  description = "redis (Redis OSS, max 7.1 on ElastiCache) or valkey (the open-source fork, ~20% cheaper). Same commands."
  type        = string
  default     = "redis"
}

variable "redis_engine_version" {
  description = "7.1 for redis; e.g. 8.2 for valkey. BLMOVE (used by the worker) needs >= 6.2."
  type        = string
  default     = "7.1"
}

variable "redis_node_type" {
  type    = string
  default = "cache.t3.micro"
}

locals {
  redis_family = "${var.redis_engine}${split(".", var.redis_engine_version)[0]}" # redis7, valkey8
}

resource "aws_security_group" "redis" {
  count = var.use_elasticache ? 1 : 0

  name_prefix = "${var.cluster_name}-redis-"
  description = "ElastiCache: reachable only from the EKS cluster"
  vpc_id      = data.aws_vpc.default.id
}

# Only the cluster security group may connect. EKS attaches that group to the cluster's managed
# nodes, and pods (VPC CNI) use their node's network interfaces, so every pod in the cluster can
# reach Redis, and nothing else in the VPC can. A /16 CIDR rule would also let in any other
# instance in the default VPC.
resource "aws_vpc_security_group_ingress_rule" "redis_from_cluster" {
  count = var.use_elasticache ? 1 : 0

  security_group_id            = aws_security_group.redis[0].id
  referenced_security_group_id = aws_eks_cluster.this.vpc_config[0].cluster_security_group_id
  ip_protocol                  = "tcp"
  from_port                    = 6379
  to_port                      = 6379
  description                  = "Redis from EKS cluster SG"
}

resource "aws_elasticache_subnet_group" "redis" {
  count = var.use_elasticache ? 1 : 0

  name       = "${var.cluster_name}-redis"
  subnet_ids = data.aws_subnets.default.ids
}

# The default eviction policy (volatile-lru) is built for CACHES: under memory pressure, drop
# something. This Redis is a QUEUE and a record of who got which SMS. Silently evicting a batch or
# a delivered-set is data loss. noeviction makes writes fail loudly instead.
resource "aws_elasticache_parameter_group" "redis" {
  count = var.use_elasticache ? 1 : 0

  name   = "${var.cluster_name}-redis-${local.redis_family}"
  family = local.redis_family

  parameter {
    name  = "maxmemory-policy"
    value = "noeviction"
  }
}

# One node, cluster mode DISABLED. Cluster mode shards keys across nodes, and a command that
# touches two keys (our BLMOVE from queue:jobs to queue:processing:<worker>) fails with
# CROSSSLOT unless both keys hash to the same slot (e.g. {queue}:jobs, {queue}:processing:x).
resource "aws_elasticache_replication_group" "redis" {
  count = var.use_elasticache ? 1 : 0

  replication_group_id = "${var.cluster_name}-redis"
  description          = "campaign-sender queue and state"
  engine               = var.redis_engine
  engine_version       = var.redis_engine_version
  node_type            = var.redis_node_type
  num_cache_clusters   = 1 # a real deployment: 2+ with automatic failover across AZs
  port                 = 6379
  parameter_group_name = aws_elasticache_parameter_group.redis[0].name
  subnet_group_name    = aws_elasticache_subnet_group.redis[0].name
  security_group_ids   = [aws_security_group.redis[0].id]

  automatic_failover_enabled = false
  multi_az_enabled           = false
  at_rest_encryption_enabled = true
  transit_encryption_enabled = true # clients must use TLS: REDIS_SSL=true in the apps
  snapshot_retention_limit   = 0    # no backups: the lab is wiped anyway
  apply_immediately          = true
}

output "redis_host" {
  description = "ElastiCache primary endpoint, or empty when use_elasticache = false"
  value       = var.use_elasticache ? aws_elasticache_replication_group.redis[0].primary_endpoint_address : ""
}
