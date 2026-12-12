# SNS + SQS fan-out for campaign batches (QUEUE=sqs). Redis stays for campaign state.
#
#   campaign-api --Publish--> SNS topic campaign-batches --+--> SQS campaign-work  --> campaign-worker
#                                                          |        | after 5 failed receives
#                                                          |        v
#                                                          |    SQS campaign-work-dlq  (poison batches)
#                                                          +--> SQS campaign-audit (every batch, kept 1 day)
#
# Fan-out: the API publishes ONCE. SNS copies each message to every subscribed queue, so adding a
# consumer (audit, analytics, billing) is a new subscription, not a change to the API.
#
# Who may do what. Two ways, both in this file:
#   irsa = false (default)  pods use the lab user's access keys from a Kubernetes Secret. Works in
#                           the playground; the keys can do anything the lab user can.
#   irsa = true             each pod gets its own IAM role through IRSA. The playground denies
#                           PutRolePolicy and most AttachRolePolicy, so the roles carry NO permission
#                           policy. Instead the topic and queue policies (resource policies) name the
#                           roles. Inside one account, an Allow in the resource policy is enough.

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
    tags = { project = "campaign-sender", layer = "40-queue" }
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

variable "irsa" {
  description = "true: per-pod IAM roles via IRSA, granted by the topic/queue policies. false: pods use the lab keys."
  type        = bool
  default     = false
}

variable "create_oidc_provider" {
  description = "With irsa = true: false if the cluster's OIDC provider already exists (e.g. infra/20-lab30 was applied in this lab)."
  type        = bool
  default     = true
}

variable "visibility_timeout_seconds" {
  description = "How long a received batch stays hidden from other workers. The worker extends it while it works."
  type        = number
  default     = 60
}

variable "max_receive_count" {
  description = "Receives before SQS moves a batch to the dead-letter queue."
  type        = number
  default     = 5
}

data "aws_caller_identity" "me" {}

locals {
  account_id = data.aws_caller_identity.me.account_id
}

# ---- Topic and queues -------------------------------------------------------------------------

resource "aws_sns_topic" "batches" {
  name = "campaign-batches"
}

resource "aws_sqs_queue" "dlq" {
  name                      = "campaign-work-dlq"
  message_retention_seconds = 1209600 # 14 days, the maximum: time to look at poison messages
  sqs_managed_sse_enabled   = true
}

resource "aws_sqs_queue" "work" {
  name                       = "campaign-work"
  visibility_timeout_seconds = var.visibility_timeout_seconds
  receive_wait_time_seconds  = 20     # long polling by default: fewer empty receives, lower cost
  message_retention_seconds  = 345600 # 4 days
  sqs_managed_sse_enabled    = true
  redrive_policy = jsonencode({
    deadLetterTargetArn = aws_sqs_queue.dlq.arn
    maxReceiveCount     = var.max_receive_count
  })
}

resource "aws_sqs_queue" "audit" {
  name                      = "campaign-audit"
  message_retention_seconds = 86400 # 1 day: a record of what was published, nobody consumes it
  sqs_managed_sse_enabled   = true
}

# raw_message_delivery: the SQS body is exactly what the API published (the batch JSON), not SNS's
# JSON envelope around it. Without it, the worker would have to unwrap {"Type":"Notification",...}.
resource "aws_sns_topic_subscription" "work" {
  topic_arn            = aws_sns_topic.batches.arn
  protocol             = "sqs"
  endpoint             = aws_sqs_queue.work.arn
  raw_message_delivery = true
}

resource "aws_sns_topic_subscription" "audit" {
  topic_arn            = aws_sns_topic.batches.arn
  protocol             = "sqs"
  endpoint             = aws_sqs_queue.audit.arn
  raw_message_delivery = true
}

# ---- Pod identities (irsa = true only) ---------------------------------------------------------

data "aws_eks_cluster" "this" {
  count = var.irsa ? 1 : 0
  name  = var.cluster_name
}

locals {
  issuer_url  = var.irsa ? data.aws_eks_cluster.this[0].identity[0].oidc[0].issuer : ""
  issuer_host = replace(local.issuer_url, "https://", "")
}

resource "aws_iam_openid_connect_provider" "cluster" {
  count          = var.irsa && var.create_oidc_provider ? 1 : 0
  url            = local.issuer_url
  client_id_list = ["sts.amazonaws.com"]
}

data "aws_iam_openid_connect_provider" "existing" {
  count = var.irsa && !var.create_oidc_provider ? 1 : 0
  url   = local.issuer_url
}

locals {
  oidc_provider_arn = !var.irsa ? "" : (
    var.create_oidc_provider ? aws_iam_openid_connect_provider.cluster[0].arn : data.aws_iam_openid_connect_provider.existing[0].arn
  )
  # Kubernetes service account -> role name. Only that service account's token can assume the role.
  pod_roles = var.irsa ? {
    api    = { name = "campaign-api-queue", sa = "system:serviceaccount:campaign:api" }
    worker = { name = "campaign-worker-queue", sa = "system:serviceaccount:workers:campaign-worker" }
  } : {}
}

resource "aws_iam_role" "pod" {
  for_each = local.pod_roles
  name     = each.value.name
  # Trust policy only. No permission policy: the topic and queues below grant access by naming
  # this role (the playground denies PutRolePolicy, and the right permission lives with the
  # resource anyway when one team owns the queue).
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = local.oidc_provider_arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "${local.issuer_host}:sub" = each.value.sa
          "${local.issuer_host}:aud" = "sts.amazonaws.com"
        }
      }
    }]
  })
}

locals {
  api_role_arn    = var.irsa ? aws_iam_role.pod["api"].arn : ""
  worker_role_arn = var.irsa ? aws_iam_role.pod["worker"].arn : ""
}

# ---- Resource policies --------------------------------------------------------------------------

# The topic policy REPLACES the default one, so it keeps the account owner's rights explicitly.
resource "aws_sns_topic_policy" "batches" {
  arn = aws_sns_topic.batches.arn
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat(
      [{
        Sid       = "AccountOwner"
        Effect    = "Allow"
        Principal = { AWS = "arn:aws:iam::${local.account_id}:root" }
        Action    = ["sns:Publish", "sns:Subscribe", "sns:GetTopicAttributes", "sns:SetTopicAttributes", "sns:ListSubscriptionsByTopic", "sns:DeleteTopic"]
        Resource  = aws_sns_topic.batches.arn
      }],
      [for st in [{
        Sid       = "ApiPublishes"
        Effect    = "Allow"
        Principal = { AWS = local.api_role_arn }
        Action    = "sns:Publish"
        Resource  = aws_sns_topic.batches.arn
      }] : st if var.irsa]
    )
  })
}

# SNS may deliver into a queue only from OUR topic (aws:SourceArn). Without this statement the
# subscription exists but every delivery is silently dropped: the most common SNS->SQS mistake.
locals {
  sns_send = {
    Sid       = "FromOurTopic"
    Effect    = "Allow"
    Principal = { Service = "sns.amazonaws.com" }
    Action    = "sqs:SendMessage"
    Condition = { ArnEquals = { "aws:SourceArn" = aws_sns_topic.batches.arn } }
  }
}

resource "aws_sqs_queue_policy" "work" {
  queue_url = aws_sqs_queue.work.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat(
      [merge(local.sns_send, { Resource = aws_sqs_queue.work.arn })],
      [for st in [
        {
          Sid       = "WorkerConsumes"
          Effect    = "Allow"
          Principal = { AWS = local.worker_role_arn }
          Action    = ["sqs:ReceiveMessage", "sqs:DeleteMessage", "sqs:ChangeMessageVisibility", "sqs:GetQueueAttributes"]
          Resource  = aws_sqs_queue.work.arn
        },
        {
          Sid       = "ApiReadsDepth"
          Effect    = "Allow"
          Principal = { AWS = local.api_role_arn }
          Action    = "sqs:GetQueueAttributes"
          Resource  = aws_sqs_queue.work.arn
        }
      ] : st if var.irsa]
    )
  })
}

resource "aws_sqs_queue_policy" "audit" {
  queue_url = aws_sqs_queue.audit.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat(
      [merge(local.sns_send, { Resource = aws_sqs_queue.audit.arn })],
      [for st in [{
        Sid       = "ApiReadsDepth"
        Effect    = "Allow"
        Principal = { AWS = local.api_role_arn }
        Action    = "sqs:GetQueueAttributes"
        Resource  = aws_sqs_queue.audit.arn
      }] : st if var.irsa]
    )
  })
}

resource "aws_sqs_queue_policy" "dlq" {
  count     = var.irsa ? 1 : 0
  queue_url = aws_sqs_queue.dlq.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "ApiReadsDepth"
      Effect    = "Allow"
      Principal = { AWS = local.api_role_arn }
      Action    = "sqs:GetQueueAttributes"
      Resource  = aws_sqs_queue.dlq.arn
    }]
  })
}

# ---- Outputs (read by ansible/deploy.yml when QUEUE=sqs) ---------------------------------------

output "topic_arn" {
  value = aws_sns_topic.batches.arn
}

output "work_queue_url" {
  value = aws_sqs_queue.work.id
}

output "dlq_url" {
  value = aws_sqs_queue.dlq.id
}

output "audit_queue_url" {
  value = aws_sqs_queue.audit.id
}

output "api_role_arn" {
  value = local.api_role_arn
}

output "worker_role_arn" {
  value = local.worker_role_arn
}
