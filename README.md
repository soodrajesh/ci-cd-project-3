# DevSecOps Platform: Jenkins + SonarQube on a single EC2 host

[![CI](https://github.com/soodrajesh/DevSecOps-Platform-Jenkins-SonarQube/actions/workflows/ci.yml/badge.svg)](https://github.com/soodrajesh/DevSecOps-Platform-Jenkins-SonarQube/actions/workflows/ci.yml)

Terraform stands up one EC2 instance in an existing AWS VPC, and a user-data script turns it into a Jenkins + SonarQube box with a handful of security scanners installed alongside. Two Jenkinsfiles live in the repo: a small one that just validates the codebase (Terraform fmt/validate, Python syntax, some grep-based checks), and a longer one that models a fuller pipeline with SonarQube quality gates, Checkov, OWASP Dependency-Check, and Slack notifications.

This started as a basic Terraform CI/CD lab (deploying a demo Apache app) and was repurposed into a DevSecOps toolchain demo. Some of that history is still visible in the code — an old app deployment script, a couple of stale repo-name references — and I've called those out below instead of pretending they aren't there.

## What it actually does

`terraform apply` creates:

- A security group allowing inbound 22, 80, 443, 8080 (Jenkins), and 9000 (SonarQube) from `0.0.0.0/0`.
- An IAM role/instance profile attached to the instance with a policy that grants `*` on EC2, S3, IAM, Lambda, CloudFormation, logs, CloudWatch, SNS, SQS, DynamoDB, RDS, ELB, ASG, Route53, ACM, Secrets Manager, SSM, and STS.
- One EC2 instance (`t3.micro` by default) in an existing VPC/subnet looked up by tag (`devopslab` / `public-subnet-0`), with an encrypted gp3 root volume and IMDSv2 enforced.
- An Elastic IP attached to that instance.

The instance's user-data script (`scripts/devsecops-setup.sh`) does the rest: installs Java 17, Jenkins, Docker, Docker Compose, Python 3, Node.js, Terraform, and the AWS CLI; installs Checkov, Bandit, Safety, detect-secrets, Semgrep, and Snyk into the `ec2-user` home directory; brings up SonarQube Community Edition via Docker Compose; installs a small set of Jenkins plugins over the HTTP API; and creates one starter pipeline job (`DevSecOps-Test`). It also drops a `monitor-devsecops.sh` script on the box that prints service status - the Jenkins admin password used to print in plaintext every time you ran it, now it points you at the one-line command to fetch it yourself instead.

GitHub webhook registration is handled by a background script that sleeps 3 minutes, pulls a GitHub token and a webhook secret out of SSM Parameter Store, and calls the GitHub API to register a webhook pointed at the instance's public IP, signed with that secret (`config.secret`) so GitHub actually authenticates deliveries instead of anyone who finds the URL being able to POST a forged payload. Still plain HTTP, not HTTPS - see Known gaps.

## Architecture

```mermaid
flowchart TB
    dev[Developer push] -->|git push| gh[GitHub repo]
    gh -->|webhook, registered via SSM token| jenkins

    subgraph ec2["EC2 instance (t3.micro, single host)"]
        jenkins[Jenkins]
        sonar[SonarQube Community\nDocker container, H2 in-memory DB]
        tools[Checkov / Bandit / Safety\ndetect-secrets / Semgrep / Snyk]
        jenkins -->|sonar-scanner| sonar
        jenkins --> tools
    end

    tf[Terraform: main.tf,\ndevsecops-server.tf] -->|provisions| ec2
    vpc[(Existing VPC/subnet\nlooked up by tag)] --> ec2
    jenkins -->|terraform plan/apply| aws[(AWS account\nvia IAM instance role)]
    jenkins -.->|slackSend, in Jenkinsfile-DevSecOps only| slack[Slack]
```

Everything - Jenkins, SonarQube, and the scanning tools - runs on one host, which is the whole point: it's cheap and there's nothing to wire together beyond the user-data script. The tradeoff is that Jenkins and SonarQube compete for the same 1-2 vCPUs, SonarQube's data lives in an in-memory H2 database (the docker-compose file sets `SONAR_JDBC_URL: jdbc:h2:mem:sonar`), so a container restart loses all analysis history, and there's no separation between the build agent and the controller.

Compared to a managed alternative like SonarCloud or GitHub Advanced Security, this setup exists because it doesn't depend on a SaaS scanning quota or a GitHub Enterprise license, and everything - Jenkins config, SonarQube analysis, scanner versions - stays inside one box you fully control. You'd choose SonarCloud/CodeGuru instead if you wanted the scanning results to outlive a single EC2 instance, wanted proper RBAC and audit logging, or didn't want to own patching and backups for the scanning stack yourself.

## Deliberately out of scope

- Git history still has the credentials that used to sit in `terraform.tfstate`/`terraform.tfvars` - a proper purge needs `git filter-repo` and a force-push, a bigger call than a default action.
- The GitHub webhook is signed now, but Jenkins isn't yet configured to verify that signature, and transport is still plain HTTP - both need a domain name and a reverse proxy to close properly.
- `sonarqube_admin_password` isn't wired up yet - SonarQube CE needs a post-start API call to set it, not just a Terraform variable.

See the commit history and PR descriptions for the full writeup of what was found and fixed - IAM scoped from a wildcard down to one SSM read, a hard syntax error that broke every deploy, `user_data` over EC2's size limit, and duplicate Terraform files that broke `terraform validate` - all verified against real CI run history, not assumed.

## Project structure

```
.
├── .github/workflows/ci.yml      # GitHub Actions: terraform validate, shellcheck, checkov (soft-fail)
├── main.tf                       # Default AWS provider config, existing VPC/subnet data sources
├── devsecops-server.tf           # Security group, scoped IAM role/policy, EC2 instance, EIP, SSM secret
├── providers.tf                  # Secondary aliased provider (unused elsewhere)
├── backend.tf                    # Local state; S3 backend commented out
├── vars.tf                       # Variable definitions and defaults, incl. the 5 security-group CIDRs
├── outputs.tf                    # Workspace output
├── terraform.tfvars.example      # Template - copy to terraform.tfvars locally, never commit that copy
├── skip_checks.txt               # Checkov checks skipped by the pipeline
├── Jenkinsfile                   # Validation-only pipeline (fmt/validate, syntax checks)
├── Jenkinsfile-DevSecOps         # Fuller pipeline: SonarQube, Checkov, OWASP, Slack, approval gate
├── github-webhook-config.md      # Manual steps for wiring up the GitHub webhook in Jenkins
├── sample-app/
│   ├── app.py                    # Flask demo app (health check, metrics, security headers)
│   ├── requirements.txt
│   └── Dockerfile
└── scripts/
    ├── devsecops-setup.sh        # EC2 user-data: installs and configures everything
    ├── deploy.sh                 # Local wrapper around terraform init/plan/apply + Checkov
    ├── validate-dependencies.sh  # Checks local tooling (terraform, aws cli, python) before deploy
    ├── check-jenkins-status.sh   # Run on the instance: Jenkins/SonarQube/Docker health
    ├── check-setup-status.sh     # Run locally over SSH: polls the instance for setup completion
    ├── run-on-ec2.sh             # Uploads and runs the status/test scripts on the instance over SSH
    └── test-comprehensive-pipeline.sh  # Triggers DevSecOps-Pipeline via the Jenkins API and tails the result
```

## How to run this

You need an AWS account with an existing VPC tagged `Name=<var.vpc_name>` (default `devopslab`) and a public subnet tagged `Name=<var.vpc_name>-public-<var.region>a` (see `main.tf`'s data sources), an EC2 key pair, and the AWS CLI configured with a profile (defaults to `raj-private` in `vars.tf` - override it in `terraform.tfvars`).

```bash
git clone https://github.com/soodrajesh/DevSecOps-Platform-Jenkins-SonarQube.git
cd DevSecOps-Platform-Jenkins-SonarQube

cp terraform.tfvars.example terraform.tfvars
# edit terraform.tfvars: aws_profile, key-pair, region, etc.

terraform init
terraform plan
terraform apply
```

Deployment takes 5-10 minutes end to end (instance boot plus the user-data script). Once it's done:

```bash
terraform output    # public IP, Jenkins/SonarQube URLs, ssh command

ssh -i <your-key>.pem ec2-user@<public-ip>
./monitor-devsecops.sh    # prints service status; points you at the command to fetch the Jenkins admin password, doesn't print it
```

Jenkins is at `http://<public-ip>:8080`, SonarQube at `http://<public-ip>:9000`. From there, GitHub webhook setup (if you want push-triggered builds) is manual - either let the delayed script in `devsecops-setup.sh` pick up a token from SSM Parameter Store, or follow `github-webhook-config.md` and do it by hand in the GitHub UI.

To validate the Terraform and pipeline code locally without touching AWS:

```bash
./scripts/validate-dependencies.sh   # checks terraform/aws-cli/python are installed and configured
terraform fmt -check -diff
terraform validate
```

To tear everything down:

```bash
terraform destroy
```
