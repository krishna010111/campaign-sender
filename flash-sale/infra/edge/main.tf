# The public way in: an Application Load Balancer in front of the app nodes, open ONLY to your
# laptop's IP. A separate root module (own throwaway state) applied after the main one, and
# non-fatal: if the playground refuses a load balancer, the experiments still run.
#
# Target group = the app node ASG on the shop's NodePort (30080): nodes join and leave the
# target group with the ASG, which is what scenario B does. Any node forwards to any shop pod.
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
  region = "us-east-1"
  default_tags {
    tags = { project = "flash-sale" }
  }
}

variable "laptop_cidr" {
  description = "Your laptop's public IP as a /32, e.g. 203.0.113.7/32"
  type        = string
}

data "aws_vpc" "default" {
  default = true
}

data "aws_subnets" "default" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default.id]
  }
  filter {
    name   = "availability-zone"
    values = ["us-east-1a", "us-east-1b", "us-east-1c"]
  }
  filter {
    name   = "default-for-az"
    values = ["true"]
  }
}

resource "aws_security_group" "alb" {
  name_prefix = "shop-alb-"
  description = "Shop load balancer: HTTP from the learner's laptop only"
  vpc_id      = data.aws_vpc.default.id
}

resource "aws_vpc_security_group_ingress_rule" "laptop" {
  security_group_id = aws_security_group.alb.id
  cidr_ipv4         = var.laptop_cidr
  ip_protocol       = "tcp"
  from_port         = 80
  to_port           = 80
  description       = "laptop"
}

resource "aws_vpc_security_group_egress_rule" "to_nodes" {
  security_group_id = aws_security_group.alb.id
  cidr_ipv4         = data.aws_vpc.default.cidr_block
  ip_protocol       = "tcp"
  from_port         = 30080
  to_port           = 30080
  description       = "shop NodePort"
}

resource "aws_lb" "shop" {
  name               = "shop"
  load_balancer_type = "application"
  security_groups    = [aws_security_group.alb.id]
  subnets            = data.aws_subnets.default.ids
  idle_timeout       = 30
}

resource "aws_lb_target_group" "shop" {
  name                 = "shop"
  port                 = 30080
  protocol             = "HTTP"
  target_type          = "instance"
  vpc_id               = data.aws_vpc.default.id
  deregistration_delay = 10

  health_check {
    path                = "/actuator/health/readiness"
    interval            = 10
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 3
    matcher             = "200"
  }
}

resource "aws_autoscaling_attachment" "app" {
  autoscaling_group_name = "shop-app"
  lb_target_group_arn    = aws_lb_target_group.shop.arn
}

resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.shop.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.shop.arn
  }
}

output "shop_url" {
  value = "http://${aws_lb.shop.dns_name}"
}
