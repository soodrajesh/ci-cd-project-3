# DevSecOps Server - EC2 instance with all tools pre-installed
# This creates a complete DevSecOps environment with Jenkins, SonarQube, OWASP, etc.

resource "aws_security_group" "devsecops_sg" {
  name_prefix = "devsecops-server-${terraform.workspace}"
  description = "Security group for DevSecOps server"
  vpc_id      = data.aws_vpc.existing.id

  # SSH access
  ingress {
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = [var.allowed_ssh_cidr]
    description = "SSH access"
  }

  # Jenkins
  ingress {
    from_port   = 8080
    to_port     = 8080
    protocol    = "tcp"
    cidr_blocks = [var.allowed_jenkins_cidr]
    description = "Jenkins web interface"
  }

  # SonarQube
  ingress {
    from_port   = 9000
    to_port     = 9000
    protocol    = "tcp"
    cidr_blocks = [var.allowed_sonarqube_cidr]
    description = "SonarQube web interface"
  }

  # HTTPS
  ingress {
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = [var.allowed_https_cidr]
    description = "HTTPS access"
  }

  # HTTP
  ingress {
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = [var.allowed_http_cidr]
    description = "HTTP access"
  }

  # All outbound traffic
  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
    description = "All outbound traffic"
  }

  tags = {
    Name        = "devsecops-server-sg-${terraform.workspace}"
    Environment = terraform.workspace
    Project     = "DevSecOps-Pipeline"
    ManagedBy   = "Terraform"
  }
}

# IAM role for DevSecOps server
resource "aws_iam_role" "devsecops_role" {
  name = "devsecops-server-role-${terraform.workspace}"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Action = "sts:AssumeRole"
        Effect = "Allow"
        Principal = {
          Service = "ec2.amazonaws.com"
        }
      }
    ]
  })

  tags = {
    Name        = "devsecops-server-role-${terraform.workspace}"
    Environment = terraform.workspace
    Project     = "DevSecOps-Pipeline"
    ManagedBy   = "Terraform"
  }
}

# IAM policy for DevSecOps operations.
#
# Scoped to what scripts/devsecops-setup.sh actually does on the instance, not a template of
# "things a DevOps box might plausibly need" - checked directly: the only AWS API call the
# instance itself makes (via this role) is the SSM read below, to fetch the GitHub token for
# webhook registration. Everything else previously granted here (ec2:*, s3:*, iam:*, lambda:*,
# cloudformation:*, rds:*, and 12 more, all on Resource: "*") was unused - iam:*/Resource:"*"
# alone is equivalent to full account takeover (create an admin role, attach
# AdministratorAccess, assume it). scripts/validate-dependencies.sh and run-on-ec2.sh also call
# the AWS CLI, but from the operator's own machine with a named profile - not from this role.
data "aws_caller_identity" "current" {}

# scripts/devsecops-setup.sh calls `aws ssm get-parameter --with-decryption`, implying the
# parameter is a SecureString - that needs kms:Decrypt on top of ssm:GetParameter, or the read
# fails with AccessDenied even with the narrower policy below. Scoped to the AWS-managed SSM
# key (alias/aws/ssm), the default for SecureString unless a customer-managed key was used when
# the parameter was created - if it was, point this at that key's ARN instead.
data "aws_kms_alias" "ssm_default" {
  name = "alias/aws/ssm"
}

# var.github_webhook_secret was declared in vars.tf but never actually used anywhere - the
# webhook registration in devsecops-setup.sh doesn't set config.secret at all, meaning GitHub
# signs nothing and Jenkins validates nothing: anyone who finds the webhook URL can POST a
# forged payload and trigger a build. Managed here as a real SSM parameter (same pattern the
# GitHub token already uses) so the setup script can fetch it and actually register the webhook
# with a secret, closing that gap instead of leaving the variable declared and ignored.
resource "aws_ssm_parameter" "github_webhook_secret" {
  name  = "/github-auto-commit/webhook-secret"
  type  = "SecureString"
  value = var.github_webhook_secret
}

resource "aws_iam_role_policy" "devsecops_policy" {
  name = "devsecops-server-policy-${terraform.workspace}"
  role = aws_iam_role.devsecops_role.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = "ssm:GetParameter"
        Resource = [
          "arn:aws:ssm:${var.region}:${data.aws_caller_identity.current.account_id}:parameter/github-auto-commit/github-token",
          aws_ssm_parameter.github_webhook_secret.arn
        ]
      },
      {
        Effect   = "Allow"
        Action   = "kms:Decrypt"
        Resource = data.aws_kms_alias.ssm_default.target_key_arn
      }
    ]
  })
}

# IAM instance profile
resource "aws_iam_instance_profile" "devsecops_profile" {
  name = "devsecops-server-profile-${terraform.workspace}"
  role = aws_iam_role.devsecops_role.name

  tags = {
    Name        = "devsecops-server-profile-${terraform.workspace}"
    Environment = terraform.workspace
    Project     = "DevSecOps-Pipeline"
    ManagedBy   = "Terraform"
  }
}

# DevSecOps Server EC2 Instance
resource "aws_instance" "devsecops_server" {
  ami                    = var.ami-name
  instance_type          = var.devsecops_instance_type
  subnet_id              = data.aws_subnet.public.id
  key_name               = var.key-pair
  iam_instance_profile   = aws_iam_instance_profile.devsecops_profile.name
  vpc_security_group_ids = [aws_security_group.devsecops_sg.id]

  # devsecops-setup.sh is 40,824 bytes raw - over EC2's hard 16,384-byte user_data limit.
  # `terraform validate` catches this directly (not guessed at): with the plain `user_data`
  # argument below, `terraform apply` would fail outright on a fresh deploy, script unchanged.
  # user_data_base64 + base64gzip() is the standard fix, not a workaround: cloud-init (present
  # by default on the Amazon Linux 2 AMI this uses) auto-detects gzip-compressed user-data via
  # its magic bytes and decompresses it before running, transparently. Compressed, this script
  # is ~10.6KB - comfortably under the limit with room to grow.
  user_data_base64 = base64gzip(file("${path.module}/scripts/devsecops-setup.sh"))

  root_block_device {
    volume_size           = 30
    volume_type           = "gp3"
    encrypted             = true
    delete_on_termination = true
  }

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  tags = {
    Name        = "DevSecOps-Server-${terraform.workspace}"
    Environment = terraform.workspace
    Project     = "DevSecOps-Pipeline"
    ManagedBy   = "Terraform"
    Role        = "DevSecOps-Tools"
  }
}

# Elastic IP for DevSecOps server
resource "aws_eip" "devsecops_eip" {
  instance = aws_instance.devsecops_server.id
  domain   = "vpc"

  tags = {
    Name        = "devsecops-server-eip-${terraform.workspace}"
    Environment = terraform.workspace
    Project     = "DevSecOps-Pipeline"
    ManagedBy   = "Terraform"
  }
}

# Output values
output "devsecops_server_public_ip" {
  description = "Public IP address of the DevSecOps server"
  value       = aws_eip.devsecops_eip.public_ip
}

output "devsecops_server_private_ip" {
  description = "Private IP address of the DevSecOps server"
  value       = aws_instance.devsecops_server.private_ip
}

output "jenkins_url" {
  description = "Jenkins web interface URL"
  value       = "http://${aws_eip.devsecops_eip.public_ip}:8080"
}

output "sonarqube_url" {
  description = "SonarQube web interface URL"
  value       = "http://${aws_eip.devsecops_eip.public_ip}:9000"
}

output "ssh_command" {
  description = "SSH command to connect to DevSecOps server"
  value       = "ssh -i ${var.key-pair}.pem ec2-user@${aws_eip.devsecops_eip.public_ip}"
}
