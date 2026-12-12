# Cognito for the end-to-end lab: one user pool, a login domain, two app clients, tenant groups.
#
#   campaign-cli  scripts log in with username + password + TOTP (USER_PASSWORD_AUTH)
#   campaign-ui   the browser page logs in through Cognito's hosted UI (authorization code + PKCE)
#
# Pool settings follow the playground's rules: MFA required (authenticator app), 12+ character
# passwords with every character class, advanced security on, user-existence errors hidden.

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
    tags = { project = "campaign-sender", layer = "30-auth" }
  }
}

variable "region" {
  type    = string
  default = "us-east-1"
}

variable "name" {
  type    = string
  default = "campaign"
}

variable "user_pool_tier" {
  description = "Advanced security (threat protection) needs the PLUS tier. ESSENTIALS if the playground refuses PLUS."
  type        = string
  default     = "PLUS"
}

variable "advanced_security_mode" {
  description = "AUDIT logs risky sign-ins without blocking them; ENFORCED acts on them; OFF needs no PLUS tier."
  type        = string
  default     = "AUDIT"
}

variable "ui_url" {
  description = "Where the login page runs. Cognito allows http:// only for localhost."
  type        = string
  default     = "http://localhost:8080/"
}

data "aws_caller_identity" "me" {}

resource "aws_cognito_user_pool" "this" {
  name           = "${var.name}-users"
  user_pool_tier = var.user_pool_tier

  mfa_configuration = "ON"
  software_token_mfa_configuration {
    enabled = true
  }

  password_policy {
    minimum_length                   = 12
    require_lowercase                = true
    require_uppercase                = true
    require_numbers                  = true
    require_symbols                  = true
    temporary_password_validity_days = 1
  }

  # Only an admin (our script) creates users; nobody can sign themselves up.
  admin_create_user_config {
    allow_admin_create_user_only = true
  }

  user_pool_add_ons {
    advanced_security_mode = var.advanced_security_mode
  }

  deletion_protection = "INACTIVE"
}

# The hosted login pages live at https://<domain>.auth.<region>.amazoncognito.com. The domain
# prefix must be unique across AWS, hence the account ID. Version 1 = the classic hosted UI, which
# needs no branding setup.
resource "aws_cognito_user_pool_domain" "this" {
  domain                = "${var.name}-${data.aws_caller_identity.me.account_id}"
  user_pool_id          = aws_cognito_user_pool.this.id
  managed_login_version = 1
}

resource "aws_cognito_user_pool_client" "cli" {
  name                          = "${var.name}-cli"
  user_pool_id                  = aws_cognito_user_pool.this.id
  generate_secret               = false
  explicit_auth_flows           = ["ALLOW_USER_PASSWORD_AUTH", "ALLOW_REFRESH_TOKEN_AUTH"]
  prevent_user_existence_errors = "ENABLED"
  access_token_validity         = 60
  id_token_validity             = 60
  refresh_token_validity        = 1
  token_validity_units {
    access_token  = "minutes"
    id_token      = "minutes"
    refresh_token = "days"
  }
}

# A public client (no secret: a browser can't keep one) using the authorization code flow + PKCE.
resource "aws_cognito_user_pool_client" "ui" {
  name                                 = "${var.name}-ui"
  user_pool_id                         = aws_cognito_user_pool.this.id
  generate_secret                      = false
  allowed_oauth_flows_user_pool_client = true
  allowed_oauth_flows                  = ["code"]
  allowed_oauth_scopes                 = ["openid", "email", "profile"]
  callback_urls                        = [var.ui_url]
  logout_urls                          = [var.ui_url]
  supported_identity_providers         = ["COGNITO"]
  explicit_auth_flows                  = ["ALLOW_REFRESH_TOKEN_AUTH"]
  prevent_user_existence_errors        = "ENABLED"
  access_token_validity                = 15
  id_token_validity                    = 15
  refresh_token_validity               = 1
  token_validity_units {
    access_token  = "minutes"
    id_token      = "minutes"
    refresh_token = "days"
  }
}

# Tenants as groups: the access token's cognito:groups claim carries them, and only admins can
# change group membership.
resource "aws_cognito_user_group" "tenant" {
  for_each     = toset(["acme", "globex"])
  name         = "tenant-${each.key}"
  user_pool_id = aws_cognito_user_pool.this.id
}

output "user_pool_id" {
  value = aws_cognito_user_pool.this.id
}

output "cli_client_id" {
  value = aws_cognito_user_pool_client.cli.id
}

output "ui_client_id" {
  value = aws_cognito_user_pool_client.ui.id
}

output "issuer" {
  value = "https://cognito-idp.${var.region}.amazonaws.com/${aws_cognito_user_pool.this.id}"
}

output "auth_domain" {
  value = "https://${aws_cognito_user_pool_domain.this.domain}.auth.${var.region}.amazoncognito.com"
}
