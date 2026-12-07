# Gritt-infra2-load-balancer (Lab 2)

Continuation of Lab 1 adding **AWS Application Load Balancer (ALB)**, **Auto Scaling Group (`2–4` Web VMs across 2 Availability Zones)**, **Scaling Policies**, and **ProxySQL** in front of MySQL—all reusing the Lab 1 Golden AMI.

## Architecture

```mermaid
flowchart LR
    Users["You / Internet"] -- "HTTP :80 (public)" --> ALB["AWS ALB<br/>(gritt-alb-sg)"]

    subgraph VPC["AWS VPC 10.0.0.0/16 (eu-north-1a + eu-north-1b)"]
        subgraph ASG["Web Auto Scaling Group (min=2, desired=2, max=4)"]
            W1["Web VM #1 (AZ-a)<br/>HAProxy :80 -> Docker AGAMA x2 -> ProxySQL :6033"]
            W2["Web VM #2 (AZ-b)<br/>HAProxy :80 -> Docker AGAMA x2 -> ProxySQL :6033"]
        end

        DB["db1 (Fixed, AZ-a)<br/>MySQL :3306 + Bind9 DNS :53"]
        DEP["deploy1 (Fixed, AZ-a)<br/>Nginx :80 -> Prometheus + Grafana"]

        W1 & W2 -- "SQL via ProxySQL -> :3306" --> DB
        DEP -. "scrapes exporters" .-> DB & DEP
    end

    ALB -- "HTTP :80 (chained SG only)" --> W1 & W2
```

### What Runs Where

- **AWS ALB (`aws_lb.web`):** Public HTTP `:80` front door across `eu-north-1a` (`10.0.1.0/24`) and `eu-north-1b` (`10.0.2.0/24`), using `least_outstanding_requests`, `drop_invalid_header_fields = true`, and `GET /` HTTP `200` health checks.
- **2 Auto-Scaled Web VMs (`aws_autoscaling_group.web`, scales `2 -> 4`):**
  - Launched from your **Lab 1 Golden AMI** via `aws_launch_template.web` (`IMDSv2`, encrypted `gp3` root disk).
  - Self-configured on first boot by `cloud-init` (`terraform/web_userdata.sh.tftpl`):
    - **HAProxy (`:80`):** Accepts traffic **only from the ALB Security Group** (never directly from the internet!), balances across 2 local Docker AGAMA containers (`:8001`, `:8002`), and sets `X-Served-By: <hostname>`.
    - **Docker AGAMA (`agama1`, `agama2`):** Connects to local `ProxySQL` on `proxysql:6033`.
    - **ProxySQL (`:6033`, Docker container):** Connection pools and splits writes (`hostgroup 10`) vs `SELECT` reads (`hostgroup 20`), routing to `db1` now and ready for read replicas in `hostgroup 20`.
  - **Scaling Policies:** Target Tracking on both average CPU (`50%`) and ALB requests per target (`50 req/min/VM`), with `ignore_changes = [desired_capacity]` and `instance_refresh` for zero-downtime rolling updates.
- **1 Fixed SQL & DNS Server (`db1`):** MySQL (`:3306`, VPC-only, `mysql_native_password` for ProxySQL) + Bind9 DNS (`pied.piper`) + exporters (`:9100`, `:9104`, `:9119`), configured by `services.yaml`.
- **1 Fixed Monitoring Server (`deploy1`):** Nginx `:80` reverse-proxying Grafana (anonymous access disabled) and Prometheus (HTTP Basic Auth required) + exporters (`:9100`, `:9113`), configured by `services.yaml`.

## Files

- `packer-gold-image.pkr.hcl` - Lab 1 golden AMI template (`source_ami_filter`, Ubuntu 24.04)
- `terraform/main.tf` - 2-AZ VPC, chained SGs, ALB + Target Group + Listener, Launch Template, Auto Scaling Group, Target Tracking policies, `db1` & `deploy1`
- `terraform/web_userdata.sh.tftpl` - `cloud-init` startup script for auto-scaled Web VMs (ProxySQL + Docker AGAMA + HAProxy)
- `terraform/terraform.tfvars.example` - template for `my_ip` (SSH `:2222` access only; `0.0.0.0/0` rejected)
- `services.yaml` - configures fixed servers (`db1`, `deploy1`)
- `test.yaml` - verifies `db1`, `deploy1`, Grafana/Prometheus auth (`401`/`200`), and live AWS ALB (`200` + `X-Served-By`)
- `full_provision.sh` - single command to provision and verify the entire stack (pass `--skip-build` to reuse the existing Lab 1 AMI!)
- `full_deprovision.sh` - destroys all Terraform resources, deregisters golden AMIs, and deletes their snapshots

## Quick Start

If you **already built your Golden AMI in Lab 1** (reusing Lab 1 AMI):

```bash
./full_provision.sh --skip-build
```

To also build a fresh Golden AMI first:

```bash
./full_provision.sh
```

## Live Demo Commands

After provisioning completes, print the URLs:

```bash
terraform -chdir=terraform output
```

1. **Prove load balancing across both Web VMs** (watch `X-Served-By` alternate between AZ-a and AZ-b hostnames):
   ```bash
   for i in 1 2 3 4; do curl -sI "$(terraform -chdir=terraform output -raw alb_url)/" | grep -i x-served-by; done
   ```
2. **Open AGAMA in your browser:** `http://<alb_url>/` (add an item -> saved via ProxySQL into `db1` -> visible from every Web VM!).
3. **Prove self-healing:** Terminate one `web-asg` instance in AWS Console -> keep refreshing `alb_url` (zero downtime) -> ASG automatically launches a replacement VM.
4. **Trigger live Scale-Out (`2 -> 4` VMs):** Send >50 requests/min per VM against `alb_url` (e.g. `ab -n 500 -c 10 "$(terraform -chdir=terraform output -raw alb_url)/"`).

## Cleanup

```bash
./full_deprovision.sh
```
