variable "aws_profile" {
  description = "AWS CLI profile name to use for authentication"
  type        = string
  default     = "raj-private"
}

variable "region" {
  description = "AWS region for resource deployment"
  type        = string
  default     = "eu-west-1"
}

variable "ami-name" {
  description = "AMI ID for EC2 instance (Amazon Linux 2 in eu-west-1)"
  type        = string
  default     = "ami-0c02fb55956c7d316"
}

variable "instance-size" {
  description = "Instance type for application servers"
  type        = string
  default     = "t2.micro"
}

variable "private-subnet1" {
  description = "Private subnet ID for EC2 deployment"
  type        = string
  default     = "subnet-0123456789abcdef0" # Update with actual Ireland subnet
}

variable "key-pair" {
  description = "EC2 Key Pair name for SSH access"
  type        = string
  default     = "raj-private-ireland"
}

variable "security-group" {
  description = "Security Group ID for EC2 instance"
  type        = string
  default     = "sg-0123456789abcdef0" # Update with actual Ireland security group
}

variable "ec2-role" {
  description = "IAM instance profile for EC2"
  type        = string
  default     = "" # Will use the created IAM instance profile
}

variable "environment" {
  description = "Environment name (e.g., dev, staging, prod)"
  type        = string
  default     = "dev"
}

variable "vpc_name" {
  description = "Name of the existing VPC to deploy into"
  type        = string
  default     = "devopslab"
}

# Note: Using existing VPC and subnets from devopslab VPC
# Default VPC name is 'devopslab' - override if different

# DevSecOps Server Variables
variable "devsecops_instance_type" {
  description = "Instance type for DevSecOps server"
  type        = string
  default     = "t3.micro" # Free tier eligible
}

variable "github_webhook_secret" {
  description = "Secret for GitHub webhook validation - set a real value in terraform.tfvars before applying, the default is a placeholder and would ship as a well-known, predictable secret"
  type        = string
  default     = "your-webhook-secret-here"
  sensitive   = true

  validation {
    condition     = var.github_webhook_secret != "your-webhook-secret-here" && length(var.github_webhook_secret) >= 20
    error_message = "github_webhook_secret must be overridden with a real, random value (>= 20 chars) - e.g. `openssl rand -hex 20` - not left as the placeholder default."
  }
}

variable "sonarqube_admin_password" {
  description = "Admin password for SonarQube"
  type        = string
  default     = "admin123!"
  sensitive   = true
}

# CIDR blocks for security group restrictions. These were declared three times over (once
# correctly, twice as an exact-duplicate leftover in vars-tmp-cascade.tf / vars.cascade-tmp.tf)
# but never actually referenced anywhere - devsecops-server.tf's security group had
# cidr_blocks = ["0.0.0.0/0"] hardcoded into every rule instead of reading these. Consolidated
# here and wired into the security group; still defaults to 0.0.0.0/0 (same behavior as before)
# but is now something you can actually restrict without editing devsecops-server.tf.
variable "allowed_ssh_cidr" {
  description = "CIDR block allowed to SSH to the DevSecOps server (set to your IP for production)"
  type        = string
  default     = "0.0.0.0/0" # WARNING: Open to the world for demo. Restrict in production.
}

variable "allowed_jenkins_cidr" {
  description = "CIDR block allowed to access Jenkins web UI (set to your IP for production)"
  type        = string
  default     = "0.0.0.0/0" # WARNING: Open to the world for demo. Restrict in production.
}

variable "allowed_sonarqube_cidr" {
  description = "CIDR block allowed to access SonarQube web UI (set to your IP for production)"
  type        = string
  default     = "0.0.0.0/0" # WARNING: Open to the world for demo. Restrict in production.
}

variable "allowed_https_cidr" {
  description = "CIDR block allowed to access HTTPS (set to your IP for production)"
  type        = string
  default     = "0.0.0.0/0" # WARNING: Open to the world for demo. Restrict in production.
}

variable "allowed_http_cidr" {
  description = "CIDR block allowed to access HTTP (set to your IP for production)"
  type        = string
  default     = "0.0.0.0/0" # WARNING: Open to the world for demo. Restrict in production.
}

