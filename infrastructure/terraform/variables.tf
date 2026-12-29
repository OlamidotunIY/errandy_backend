variable "aws_region" {
  description = "AWS Region for Errandy deployment"
  type        = string
  default     = "eu-north-1"
}

variable "instance_type" {
  description = "EC2 instance type for Errandy K3s cluster (t4g.medium = 2 vCPU, 4 GiB ARM64)"
  type        = string
  default     = "t4g.medium"
}

variable "ami_arch" {
  description = "Ubuntu AMI architecture: arm64 (for t4g.*) or amd64 (for t3a.* / t3.*)"
  type        = string
  default     = "arm64"
}

variable "use_spot" {
  description = "Use a persistent EC2 Spot instance with stop-on-interruption"
  type        = bool
  default     = false
}

variable "root_volume_size" {
  description = "EBS gp3 root disk size in GiB"
  type        = number
  default     = 30
}

variable "ssh_public_key" {
  description = "SSH public key string for accessing the EC2 VM"
  type        = string
}

variable "auto_shutdown_minutes" {
  description = "Auto-shutdown safety timer in minutes after boot (0 disables)."
  type        = number
  default     = 360
}

variable "allowed_ssh_cidr" {
  description = "CIDR block allowed to SSH (port 22)"
  type        = string
  default     = "0.0.0.0/0"
}

variable "allowed_k3s_cidr" {
  description = "CIDR block allowed to access K3s API (port 6443)"
  type        = string
  default     = "0.0.0.0/0"
}
