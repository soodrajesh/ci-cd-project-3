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

## Known gaps

Fixed, verified live rather than just claimed fixed - CI on `main` was actually red (checked the run history, not assumed) for exactly the reasons below, before this pass:

- **The IAM policy attached to the instance used to be `*` on 18 services** (EC2, S3, IAM, Lambda, CloudFormation, RDS, and 12 more, all on `Resource: "*"`) - `iam:*`/`Resource:"*"` alone is equivalent to full account takeover (create an admin role, attach `AdministratorAccess`, assume it). Checked what the instance's own role actually calls (`grep`'d every `aws` invocation across every script, not guessed): one SSM parameter read. The policy is now scoped to exactly that - `ssm:GetParameter` on the two specific parameter ARNs it needs, plus `kms:Decrypt` on the AWS-managed SSM key (needed for `--with-decryption`, verified this would otherwise fail even with the narrower policy).
- **`terraform.tfstate`, `terraform.tfstate.backup`, and `terraform.tfvars` were tracked in git and public**, despite `.gitignore` already excluding all three - they were committed before that rule existed, and gitignore doesn't retroactively untrack. `terraform.tfvars` had real-shaped values (24-25 chars, no placeholder pattern) for `sonarqube_admin_password` and `github_webhook_secret`; the state showed a real EC2 instance with a public Elastic IP. Untracked from git going forward (`git rm --cached`, files kept locally in case they're still needed). **Not fully fixed**: git history still has them - a proper purge needs `git filter-repo`/BFG and a force-push, which wasn't done here since it rewrites shared history and needs an explicit decision, not a default action. If that EC2 instance is still live, terminate it or rotate its SonarQube password; rotate the GitHub webhook secret regardless.
- **`scripts/devsecops-setup.sh` had a hard syntax error and would have failed at the OS level on every deploy.** Five `if...then` blocks were closed with `}` instead of `fi` (a copy-paste pattern, all in `install_jenkins`/`install_sonarqube`), and separately, ~380 lines of code after the script's own `exit 0`/`exit 1` (dead - `exit` terminates the process before that code is ever reached) ended in an orphaned `}` with nothing to match it. Bash parses an entire script before executing any of it, so this one error would have aborted the *whole* script, `main()` included, on a fresh instance - not just the unreachable part. Found by actually running `bash -n` and `shellcheck` locally, not assumed: CI's own ShellCheck job has been failing on `main` for exactly this reason. Fixed: the five `if`/`fi` typos, and the ~380 dead lines were triaged rather than deleted wholesale - about 140 lines duplicated `install_jenkins()`/`configure_docker()`/`install_security_tools()`/`install_sonarqube()` above via `yum` (which would have failed outright anyway - this is an apt-based Debian/Ubuntu setup), dropped; the rest (Jenkins plugin install, the `DevSecOps-Test` pipeline job, the monitor script, the GitHub webhook) wasn't duplicated anywhere, so it's now a real function (`finalize_jenkins_and_webhook`) called from `main()`, not unreachable trailing code.
- **`user_data` was 40,824 bytes - over EC2's hard 16,384-byte limit.** `terraform apply` would have failed outright on a fresh deploy (caught by `terraform validate`, not assumed). Fixed with the standard approach for this exact situation: `user_data_base64 = base64gzip(file(...))` instead of plain `user_data` - cloud-init (present by default on the AMI this uses) auto-detects and decompresses gzip'd user-data transparently. Compressed, the script is ~10.6KB.
- **`vpc.tf` duplicated `main.tf`'s VPC/subnet data sources** (with different filter logic, and unused `aws_subnet.private`/`aws_availability_zones.available` declarations nothing referenced), and **`vars-sg-cascade.tf`, `vars-tmp-cascade.tf`, and `vars.cascade-tmp.tf` declared 5 security-group CIDR variables that were never wired to anything** - two of those three files were byte-for-byte duplicates of each other. `terraform validate` failed outright on the duplicate resource/variable declarations (verified, not assumed - this is also why `main`'s Terraform CI job has been red). `vpc.tf` deleted (nothing referenced its unique data sources); the 5 CIDR variables consolidated into `vars.tf` and actually wired into the security group's `cidr_blocks`, replacing the hardcoded `0.0.0.0/0` that was there instead. **Security group still defaults open** (`0.0.0.0/0`, same as before) - the fix is that it's now something you can restrict via `terraform.tfvars` without editing `.tf` files, not that the default changed.
- **The GitHub webhook had no `config.secret`** - `github_webhook_secret` was declared in `vars.tf` (with a placeholder default) but never consumed anywhere, meaning GitHub signed nothing and anyone who found the webhook URL could POST a forged payload to trigger a Jenkins build. Fixed: the secret is now a real Terraform-managed SSM SecureString, fetched by the setup script and passed as `config.secret` when registering the webhook, with a variable validation block that refuses to apply if the placeholder default is left in place. **Still not fully closed**: this only means GitHub signs deliveries - Jenkins' GitHub plugin also needs the same secret configured (via the Jenkins UI/API) to actually verify the signature on the receiving end, which this script doesn't do. **Still plain HTTP, not HTTPS** - fixing that needs a domain name and a reverse proxy with a real cert (a self-signed one wouldn't help; GitHub would need `insecure_ssl` set to accept it, which only weakens *certificate* validation and does nothing for payload authenticity, which is what the secret now covers). Genuinely out of scope for this pass, not silently ignored.
- **`sonarqube_admin_password` is still declared in `vars.tf` but not consumed anywhere.** Unlike the webhook secret, wiring this up isn't a small fix: SonarQube Community Edition doesn't support setting the initial admin password via an environment variable in the Docker image, so it'd need a follow-up API call after the container starts (`POST /api/users/change_password`) rather than a Terraform/user-data change. Not done here.
- **Jenkins and SonarQube admin credentials aren't rotated or stored anywhere secure long-term.** `monitor-devsecops.sh` used to print the Jenkins initial admin password to the terminal every time you ran it - fixed (redacted, points at the one-line command to fetch it directly instead) since that script is meant to be run repeatedly and interactively, which is a real repeated-exposure risk a one-time provisioning log line isn't. The provisioning log (`/var/log/devsecops-setup-*.log`) still records the password once during initial setup - left as-is, since anyone who could read that log already has SSH access to the box and could read the password's source file directly; there's no separate security boundary being crossed there.
- **`Jenkinsfile-DevSecOps` assumes plugins and credentials that the setup script never installs.** It uses `withSonarQubeEnv`, `waitForQualityGate()`, the OWASP `dependencyCheck` step, `slackSend`, and a `github-repo-url` credential - none of which are configured by `devsecops-setup.sh`. You have to wire those up by hand in the Jenkins UI before that pipeline will run past the first stage.
- **Single point of failure, no HA.** One instance, no auto-recovery, no backups of Jenkins home or SonarQube data beyond what's on the root volume.
- **The sample Flask app isn't deployed by anything.** `sample-app/` gets a Python syntax check in the simple `Jenkinsfile` (`python3 -m py_compile app.py`) and that's it - there's no step that builds the Docker image, pushes it anywhere, or runs it.
- **Manual GitHub token setup.** The webhook automation only works if you've manually put a GitHub PAT into SSM Parameter Store first; there's no Terraform resource or script that does that for you.
- **Left over from an earlier version of this repo:** the README and a couple of scripts (`Jenkinsfile`'s `SONARQUBE_PROJECT_KEY`, `scripts/devsecops-setup.sh`'s `GITHUB_REPO`, `scripts/run-on-ec2.sh`) still reference the project's old name, `ci-cd-project-3`. They don't break anything functionally, but they're stale.
- **GitHub Actions CI only lints and validates, it doesn't deploy anything.** `.github/workflows/ci.yml` runs on every push/PR to `main` with three jobs, none of which need AWS credentials: `terraform fmt -check` + `terraform init -backend=false` + `terraform validate`; `shellcheck` (at `--severity=error`) against every `.sh` file; and a soft-failing `checkov` scan (`--framework terraform`) that reports findings without blocking the build. It never runs `terraform apply`, never provisions the EC2 instance, and doesn't exercise `sample-app/` or the Jenkinsfiles - which is exactly why the `user_data` size limit and the dead-code syntax error above went uncaught for as long as they did: nothing in CI ever actually installed or ran the script end to end. A `terraform plan` step (doesn't need real AWS credentials the way `apply` does, if run against a scratch account or with a static credential-check) would catch the `user_data` class of bug earlier than a live deploy does.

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
