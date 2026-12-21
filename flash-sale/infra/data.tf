# Postgres and Redis on their own EC2 instances, in Docker.
#
# Why not in the cluster? The playground caps pods at 256m CPU / 512Mi: a database in that box
# would be the bottleneck for everything, and you couldn't tell the scenarios apart.
# Why not RDS / ElastiCache? ElastiCache is explicitly denied in the playground, RDS is untested,
# and both take 10+ minutes to create. On EC2 they're up in ~3 minutes, and each host also serves
# its own CPU/memory/disk numbers (vmstat) on port 9100 for the runner to collect.
#
#   postgres: t3.medium (2 vCPU, 4 GB), max_connections=60 (like a small RDS instance)
#   redis:    t3.small, the container limited to var.redis_cpus of a core (see variables.tf)

data "aws_ami" "al2023" {
  owners      = ["amazon"]
  most_recent = true
  filter {
    name   = "name"
    values = ["al2023-ami-2023.*-x86_64"]
  }
  filter {
    name   = "architecture"
    values = ["x86_64"]
  }
}

resource "aws_security_group" "data" {
  name_prefix = "${var.cluster_name}-data-"
  description = "Postgres, Redis and host metrics, from inside the VPC only"
  vpc_id      = data.aws_vpc.default.id
}

resource "aws_vpc_security_group_ingress_rule" "data" {
  for_each = { postgres = 5432, redis = 6379, metrics = 9100 }

  security_group_id = aws_security_group.data.id
  cidr_ipv4         = data.aws_vpc.default.cidr_block
  ip_protocol       = "tcp"
  from_port         = each.value
  to_port           = each.value
  description       = each.key
}

resource "aws_vpc_security_group_egress_rule" "data" {
  security_group_id = aws_security_group.data.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
  description       = "pull images"
}

locals {
  # Common part of both hosts' user data: Docker, a vmstat log with timestamps, and a tiny web
  # server so the runner can download the log.
  host_common = <<-EOT
    #!/bin/bash
    set -x
    dnf install -y docker
    systemctl enable --now docker
    mkdir -p /var/log/metrics
    nohup bash -c 'vmstat -n 5 | while read -r l; do echo "$(date +%s) $l"; done' >> /var/log/metrics/vmstat.log 2>&1 &
    nohup python3 -m http.server 9100 --directory /var/log/metrics >/dev/null 2>&1 &
    pull() { for t in "$@"; do docker pull "public.ecr.aws/docker/library/$t" && { echo "public.ecr.aws/docker/library/$t"; return 0; }; done; return 1; }
  EOT

  postgres_user_data = <<-EOT
    ${local.host_common}
    IMG=$(pull postgres:18 postgres:17 postgres:16 | tail -1)
    # No volume: the container's own disk is fine for a throwaway lab (and Postgres 18 images
    # changed their data path, which a /var/lib/postgresql/data mount would break).
    docker run -d --name pg --restart unless-stopped --network host --shm-size=512m \
      -e POSTGRES_PASSWORD='${var.db_password}' -e POSTGRES_DB=shop "$IMG" \
      -c listen_addresses='*' \
      -c max_connections=${var.pg_max_connections} \
      -c superuser_reserved_connections=3 \
      -c shared_buffers=1GB -c effective_cache_size=2GB -c work_mem=8MB \
      -c shared_preload_libraries=pg_stat_statements -c pg_stat_statements.track=top \
      -c track_io_timing=on -c log_lock_waits=on -c deadlock_timeout=1s \
      -c max_wal_size=4GB -c checkpoint_timeout=15min
    echo "$IMG" > /var/log/metrics/image.txt
    touch /var/log/metrics/ready
  EOT

  redis_user_data = <<-EOT
    ${local.host_common}
    IMG=$(pull redis:8 redis:7.4 redis:7 | tail -1)
    # CPU limit with a 10 ms CFS period (docker's default is 100 ms): a small quota with a long period
    # makes Redis stall for tens of ms whenever it bursts, which would look like a different problem.
    QUOTA=$(awk 'BEGIN { printf "%d", ${var.redis_cpus} * 10000 }')
    # allkeys-lfu: needed for hot-key detection (OBJECT FREQ). slowlog: commands over 1 ms.
    docker run -d --name redis --restart unless-stopped --network host --cpu-period=10000 --cpu-quota="$QUOTA" "$IMG" \
      redis-server --save '' --appendonly no --protected-mode no \
      --maxmemory 512mb --maxmemory-policy allkeys-lfu \
      --slowlog-log-slower-than 1000 --slowlog-max-len 512 --latency-monitor-threshold 5
    echo "$IMG" > /var/log/metrics/image.txt
    touch /var/log/metrics/ready
  EOT
}

resource "aws_instance" "postgres" {
  ami                         = data.aws_ami.al2023.id
  instance_type               = "t3.medium"
  subnet_id                   = data.aws_subnets.default.ids[0]
  vpc_security_group_ids      = [aws_security_group.data.id]
  associate_public_ip_address = true
  user_data                   = local.postgres_user_data
  user_data_replace_on_change = true

  root_block_device {
    volume_size = 30
    volume_type = "gp3"
  }

  metadata_options {
    http_tokens = "required"
  }

  tags = { Name = "${var.cluster_name}-postgres" }
}

resource "aws_instance" "redis" {
  ami                         = data.aws_ami.al2023.id
  instance_type               = "t3.small"
  subnet_id                   = data.aws_subnets.default.ids[0]
  vpc_security_group_ids      = [aws_security_group.data.id]
  associate_public_ip_address = true
  user_data                   = local.redis_user_data
  user_data_replace_on_change = true

  root_block_device {
    volume_size = 20
    volume_type = "gp3"
  }

  metadata_options {
    http_tokens = "required"
  }

  tags = { Name = "${var.cluster_name}-redis" }
}
