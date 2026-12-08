# Gritt-infra2-load-balancer (Lab 2)

Continuation of Lab 1 adding **AWS Application Load Balancer (ALB)**, **Auto Scaling Group (`2–4` private Web VMs across 2 Availability Zones)**, **1-min CloudWatch Step Scaling (CPU >50% out / <20% in)**, **baked Web AMI with pinned AGAMA**, **SSM Parameter Store + IAM Roles**, **ProxySQL**, and **Prometheus EC2 auto-discovery (`ec2_sd_configs`)**.

## Architecture

```mermaid
flowchart LR
    Users["You / Internet"] -- "HTTP :80 (public)" --> ALB["AWS ALB<br/>(gritt-alb-sg)"]

    subgraph VPC["AWS VPC 10.0.0.0/16"]
        subgraph PUB["Public Subnets (10.0.1.0/24, 10.0.2.0/24)"]
            ALB
            DB["db1 (AZ-a, gritt-db-sg)<br/>MySQL :3306 + Bind9 DNS :53"]
            DEP["deploy1 (AZ-a, gritt-deploy-sg)<br/>Nginx :80 -> Prometheus + Grafana"]
        end

        subgraph PRIV["Private Subnets (10.0.11.0/24, 10.0.12.0/24 — No Public IPs, SSH only via deploy1 ProxyJump)"]
            subgraph ASG["Web Auto Scaling Group (min=2, desired=2, max=4, gritt-web-sg)"]
                W1["Web VM #1 (AZ-a)<br/>HAProxy :80 -> AGAMA x2 -> ProxySQL :6033"]
                W2["Web VM #2 (AZ-b)<br/>HAProxy :80 -> AGAMA x2 -> ProxySQL :6033"]
            end
            SSM["SSM VPC Interface Endpoint<br/>(com.amazonaws.eu-north-1.ssm :443)"]
        end

        W1 & W2 -- "SQL :3306 (web_sg -> db_sg)" --> DB
        W1 & W2 -. "Read /gritt/mysql_password :443" .-> SSM
        DEP -. "ec2_sd_configs scrapes :9100 & :9101" .-> W1 & W2
    end

    ALB -- "HTTP :80 (alb_sg -> web_sg)" --> W1 & W2
```

### Key Design & Security Controls

- **Baked Web AMI (`packer-web-image.pkr.hcl` -> `web-image-German-*`):**
  - Built directly on top of Lab 1's base AMI (`golden-image-German-*`).
  - Pre-installs Docker, HAProxy, Prometheus exporters, and AWS CLI v2, pre-pulls `proxysql/proxysql:2.7.3`, and pre-builds AGAMA pinned to Git commit `be1afee5f12a1ec7142d677f2a3e2255c3ef2d9c`.
- **Zero Plaintext Secrets in Terraform / Launch Template / Logs:**
  - `full_provision.sh` decrypts `mysql_password` from Ansible Vault and writes it to AWS SSM Parameter Store (`/gritt/mysql_password`, KMS-encrypted `SecureString`).
  - Web VMs assume `gritt-web-role` (least-privilege `ssm:GetParameter` on `/gritt/mysql_password` only) and fetch it at boot via the private SSM VPC Interface Endpoint—without `set -x` logging.
- **Private Web VMs + Tight Security Groups:**
  - Web ASG VMs live in private subnets with **no public IP**; SSH (`:2222`) is reachable **only** via `deploy1` ProxyJump (`gritt-deploy-sg -> gritt-web-sg`).
  - Every security group (`alb`, `web`, `db`, `deploy`, `ssm_endpoint`) allows only exact required ports from exact source security groups (no broad `10.0.0.0/16` allow-all rules).
  - ProxySQL metrics (`:6070`) and admin (`:6032`) are bound to `127.0.0.1` only.
- **Automatic Monitoring Discovery (`ec2_sd_configs`):**
  - `deploy1` assumes `gritt-deploy-role` (read-only `ec2:DescribeInstances`) so Prometheus automatically discovers and scrapes `:9100` (`web_node`) and `:9101` (`web_haproxy`) on every running `Role = web` / `Name = gritt-web-asg` instance as it scales `2 -> 4 -> 2`.
- **Lab 1 Isolation on Cleanup:**
  - `full_deprovision.sh` deregisters only `web-image-German-*` AMIs and deletes `/gritt/mysql_password`, leaving Lab 1's `golden-image-German-*` AMI intact.

## Quick Start

Reuses Lab 1's `golden-image-German-*` AMI if present in AWS `eu-north-1` (or builds it automatically if missing).

```bash
# Build the Lab 2 Web AMI, store secret in SSM, apply Terraform, run Ansible & tests:
./full_provision.sh

# Reuse an already-built web-image-German-* AMI (skip Packer):
./full_provision.sh --skip-build
```

## Live Demo Commands

```bash
terraform -chdir=terraform output

# 1. Prove load balancing across AZ-a and AZ-b Web VMs:
for i in 1 2 3 4; do curl -sI "$(terraform -chdir=terraform output -raw alb_url)/" | grep -i x-served-by; done

# 2. Trigger scale-out (2 -> 4 VMs) with k6 (>50% CPU):
ALB_URL="$(terraform -chdir=terraform output -raw alb_url)/" k6 run loadtest.js
```

## Cleanup

```bash
./full_deprovision.sh
```
