variable "region" {
  type    = string
  default = "us-east-1"
}

variable "cluster_name" {
  type    = string
  default = "campaign"
}

variable "kubernetes_version" {
  description = "EKS Kubernetes minor version. Keep the Cluster Autoscaler image on the same minor (ansible/group_vars)."
  type        = string
  default     = "1.36"
}

variable "availability_zones" {
  description = "AZs whose default-VPC subnets the cluster uses. us-east-1e is left out: EKS control planes are not offered there."
  type        = list(string)
  default     = ["us-east-1a", "us-east-1b", "us-east-1c"]
}

variable "public_access_cidrs" {
  description = "Who may reach the Kubernetes API. Set to [\"<your-ip>/32\"] to lock it down."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "worker_max_nodes" {
  description = "Upper bound for the worker node group. The playground allows at most 3 nodes per node group."
  type        = number
  default     = 3

  validation {
    condition     = var.worker_max_nodes >= 1 && var.worker_max_nodes <= 3
    error_message = "The KodeKloud playground allows 1 to 3 nodes per node group."
  }
}

variable "manage_autoscaler_iam" {
  description = "Attach the Cluster Autoscaler policy to the pre-made node role. Set false if the playground denies iam:PutRolePolicy."
  type        = bool
  default     = true
}
