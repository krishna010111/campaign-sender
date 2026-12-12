# The edge for the end-to-end lab.
#
#   subnet tags   kubernetes.io/role/elb on the cluster's subnets, so the load balancer that EKS
#                 creates for Kong's proxy Service lands in them. Apply BEFORE installing Kong.
#   private zone  campaign.internal, visible only inside the default VPC.
#   api record    api.campaign.internal -> the load balancer's hostname. Applied a second time,
#                 once the load balancer exists: -var kong_lb_hostname=<hostname>.

terraform {
  required_version = ">= 1.10"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.73"
    }
  }
}

provider "aws" {
  region = var.region
  default_tags {
    tags = { project = "campaign-sender", layer = "35-edge" }
  }
}

variable "region" {
  type    = string
  default = "us-east-1"
}

variable "cluster_name" {
  type    = string
  default = "campaign"
}

variable "zone_name" {
  type    = string
  default = "campaign.internal"
}

variable "kong_lb_hostname" {
  description = "Hostname of Kong's load balancer (kubectl -n kong get svc kong-kong-proxy). Empty on the first apply."
  type        = string
  default     = ""
}

data "aws_vpc" "default" {
  default = true
}

data "aws_eks_cluster" "this" {
  name = var.cluster_name
}

# infra/20-lab30 tags the same subnets. Both states then own the tag: destroying either layer
# removes it, and the next LoadBalancer Service may land in untagged subnets. Re-apply this layer
# after destroying 20-lab30 (the lab account is wiped anyway, so usually nobody destroys).
resource "aws_ec2_tag" "elb" {
  for_each    = toset(data.aws_eks_cluster.this.vpc_config[0].subnet_ids)
  resource_id = each.value
  key         = "kubernetes.io/role/elb"
  value       = "1"
}

# Private: answered only by the VPC's resolver, so only for clients inside this VPC (pods, nodes).
resource "aws_route53_zone" "private" {
  name          = var.zone_name
  force_destroy = true
  vpc {
    vpc_id = data.aws_vpc.default.id
  }
}

# CNAME, not an alias: an alias record needs the load balancer's own hosted-zone ID, which the lab
# user may not be allowed to look up. A CNAME costs one extra DNS lookup and can't sit at the zone
# apex (campaign.internal itself), which is fine for api.campaign.internal.
resource "aws_route53_record" "api" {
  count   = var.kong_lb_hostname == "" ? 0 : 1
  zone_id = aws_route53_zone.private.zone_id
  name    = "api.${var.zone_name}"
  type    = "CNAME"
  ttl     = 60
  records = [var.kong_lb_hostname]
}

output "zone_id" {
  value = aws_route53_zone.private.zone_id
}

output "api_fqdn" {
  value = "api.${var.zone_name}"
}
