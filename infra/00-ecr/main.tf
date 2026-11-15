# Layer 00: container registries. Applied first because it takes seconds, so images can be
# pushed while the EKS layer (15+ minutes) is still being created.
#
# Throwaway local state: the KodeKloud account is wiped after every lab, so the state file is
# deleted at the start of each session (make reset).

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
    tags = { project = "campaign-sender" }
  }
}

variable "region" {
  type    = string
  default = "us-east-1"
}

locals {
  repositories = ["campaign-api", "campaign-worker", "fake-sms-provider"]
}

data "aws_caller_identity" "current" {}

resource "aws_ecr_repository" "this" {
  for_each = toset(local.repositories)

  name                 = each.key
  image_tag_mutability = "MUTABLE" # we re-push the same git SHA tag if a build is retried
  force_delete         = true      # lets `terraform destroy` remove repos that still hold images
}

output "registry" {
  description = "Registry host to tag images with, e.g. <registry>/campaign-api:<tag>"
  value       = "${data.aws_caller_identity.current.account_id}.dkr.ecr.${var.region}.amazonaws.com"
}

output "repository_urls" {
  value = { for k, r in aws_ecr_repository.this : k => r.repository_url }
}
