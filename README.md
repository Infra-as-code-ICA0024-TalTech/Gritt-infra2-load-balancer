# Gritt-infra

This repo builds a server image on AWS, creates 3 servers from it, provisions services with Ansible, and verifies the stack.

- Packer builds the image (golden AMI) with base setup inside.
- Terraform creates the network and 3 servers: `web`, `db`, `deploy`.
- Ansible configures the servers (`services.yaml`) and verifies them (`test.yaml`).

```mermaid
flowchart LR
    Packer -- builds --> AMI[Golden AMI]
    AMI --> Terraform
    Terraform -- creates --> Servers[web, db, deploy servers]
    Terraform -- writes --> Inventory[inventory file]
    Inventory --> Ansible
    Ansible -- configures --> Servers
```

## Infrastructure

```mermaid
flowchart LR
    You["You / Internet"] -- "SSH :2222 (my_ip)<br/>HTTP :80 (public)" --> FW["Firewall<br/>(security group)"]
    subgraph VPC["AWS private network 10.0.1.0/24"]
        web1["web1<br/>nginx -> HAProxy -> Docker AGAMA (x2)"]
        db1["db1<br/>MySQL + DNS (bind)"]
        deploy1["deploy1<br/>Prometheus + Grafana"]
        web1 -- "database" --> db1
        deploy1 -- "collects metrics" --> web1
        deploy1 -- "collects metrics" --> db1
    end
    FW --> web1
    FW --> db1
    FW --> deploy1
```

3 servers in one private network. They talk to each other over private IPs, and the firewall allows all traffic between them.

- `web1`: runs 2 AGAMA Docker containers (`:8001`, `:8002`), load-balanced by HAProxy (`:88`), behind nginx on port 80.
- `db1`: MySQL database for AGAMA, and the DNS server (bind) for the `pied.piper` zone. All 3 servers use it for DNS.
- `deploy1`: Prometheus collects metrics from all servers, Grafana shows them.
- Every server runs node exporter (`exporters` role). nginx, HAProxy, MySQL, and bind have their own exporters too.

From outside only 2 ports are open:

- SSH on port 2222 (configured via `ssh_port` in `group_vars/all.yaml`), restricted to `my_ip` on all servers.
- HTTP on port 80 (public):
  - AGAMA at `http://<web1 ip>/` (Nginx `:80` -> HAProxy `:88` -> AGAMA Docker containers `:8001`–`:8002`).
  - Grafana at `http://<deploy1 ip>/grafana` (anonymous access disabled; log in with `grafana_admin_user` / `grafana_admin_password` from `group_vars/services.yaml`).
  - Prometheus at `http://<deploy1 ip>/prometheus` (protected by Nginx HTTP Basic Auth using `prometheus_user` / `prometheus_password` from `group_vars/services.yaml`).

MySQL, DNS, and the exporters are reachable only inside the network.

These services are installed with `ansible-playbook services.yaml --ask-vault-pass` (after the servers are created) and verified with `ansible-playbook test.yaml --ask-vault-pass`.

## Files

- `packer-gold-image.pkr.hcl` - builds the golden AMI from the latest Ubuntu 24.04 image (`source_ami_filter`)
- `site.yaml` - image playbook (role `init`), run by Packer during the AMI build
- `services.yaml` - main playbook: installs and configures all services on the servers
- `test.yaml` - test playbook: verifies services, internal DNS, AGAMA, auth enforcement (`401`/`200`), Prometheus targets, and Grafana
- `full_provision.sh` - single command to install collections, build the AMI, create infra, provision services, and run `test.yaml`
- `full_deprovision.sh` - cleanup script: destroys Terraform infra, deregisters golden AMIs, and deletes their EBS snapshots
- `groups.ini` - maps Terraform's server groups (`web`, `db`, `deploy`) to the service groups
- `group_vars/services.yaml` - service settings, with database, Grafana, and Prometheus passwords encrypted with Ansible Vault
- `roles/` - Ansible roles: `init` (base AMI), `exporters`, `bind`, `dns_clients`, `docker`, `agama`, `haproxy`, `nginx`, `mysql`, `prometheus`, `grafana`
- `group_vars/all.yaml` - SSH port (`ssh_port`), `ansible_user`, and `ssh_public_keys` (single source of truth shared with Terraform)
- `ansible.cfg` - Ansible settings (`inventory = inventory, groups.ini`)
- `requirements.yml` - required Ansible collections (`ansible.posix`, `community.mysql`, `community.docker`)
- `terraform/main.tf` - network, firewall, servers, and dynamic `inventory` generation
- `terraform/terraform.tfvars.example` - template for `terraform/terraform.tfvars` (`my_ip` for SSH access; `*.tfvars` is ignored in `.gitignore`)
- `inventory` - list of servers written automatically by Terraform (ignored in `.gitignore`)

## What you need

- Packer, Terraform, Ansible, and AWS CLI installed
- Required Ansible collections installed: `ansible-galaxy collection install -r requirements.yml`
- AWS credentials: run `aws configure`
- **`my_ip` configured in `terraform/terraform.tfvars`** with your `/32` public IP (for SSH access; `0.0.0.0/0` is rejected). `./full_provision.sh` creates this automatically if missing, or copy `terraform/terraform.tfvars.example`.
- **Your SSH public key added to `ssh_public_keys` in `group_vars/all.yaml` before building the AMI.** Terraform creates the EC2 instances without an AWS `key_name`, so the keys baked into the AMI by Packer are the only way SSH and Ansible can connect.
- **Ansible Vault password** (for `group_vars/services.yaml`):
  - `ansible.cfg` does **not** hardcode `vault_password_file`, so fresh clones and `packer build .` work without requiring `~/.ansible/vault_password`.
  - When running playbooks against the Terraform inventory (`services.yaml`, `test.yaml`, or `site.yaml`), either pass `--ask-vault-pass`, or store your vault password in `~/.ansible/vault_password` (`chmod 600`) and export `ANSIBLE_VAULT_PASSWORD_FILE=~/.ansible/vault_password`.
  - `./full_provision.sh` uses `ANSIBLE_VAULT_PASSWORD_FILE` or `~/.ansible/vault_password` if present, and otherwise prompts once at the start and verifies the password before running Packer/Terraform.

## Quick start (single command)

Run everything from the repo folder:

```bash
./full_provision.sh
```

What `./full_provision.sh` does automatically:
1. Installs Ansible collections from `requirements.yml`.
2. Checks or prompts for the Ansible Vault password upfront.
3. Detects your public IP (`https://checkip.amazonaws.com`) and writes `terraform/terraform.tfvars` if missing.
4. Builds the golden AMI with Packer, applies Terraform, waits for SSH, and runs `services.yaml` + `test.yaml`.

To update Terraform/services/tests without rebuilding the golden AMI:

```bash
./full_provision.sh --skip-build
```

## How to run step by step

Run everything from the repo folder.

1. Install required Ansible collections and build the image. It takes about 5–10 minutes. Packer runs `site.yaml` (role `init`) inside the image.

```bash
ansible-galaxy collection install -r requirements.yml
packer init .
packer build .
```

2. Set `my_ip` (for SSH access) and create the network and the servers.

```bash
echo "my_ip = \"$(curl -s https://checkip.amazonaws.com)/32\"" > terraform/terraform.tfvars
terraform -chdir=terraform init
terraform -chdir=terraform apply
```

Type `yes` when it asks. At the end it shows the server IPs.

3. Wait about 1 minute so the servers finish booting SSH.

4. Install the services (main playbook). It asks for the vault password.

```bash
ansible-playbook services.yaml --ask-vault-pass
```

5. Run the test playbook to verify services, internal DNS, web/DB connectivity, Grafana/Prometheus authentication (`401` unauthenticated, `200` authenticated), and that all Prometheus scrape targets are `up`.

```bash
ansible-playbook test.yaml --ask-vault-pass
```

6. Connect to a server.

```bash
ssh -p 2222 ubuntu@<server ip>
```

To see the IPs again:

```bash
terraform -chdir=terraform output
```

To apply the image setup (`site.yaml`) to running servers without rebuilding the image:

```bash
ansible-playbook site.yaml --ask-vault-pass
```

## Delete everything (if needed)

To destroy the servers and network **and** deregister the golden AMIs and delete their EBS snapshots:

```bash
./full_deprovision.sh
```

To destroy only the servers and network (keeping the golden AMI):

```bash
terraform -chdir=terraform destroy
```

## What is inside the image

- Base image: latest official Ubuntu 24.04 LTS (`noble`), selected dynamically via `source_ami_filter`
- Packages: `python3`, `curl`
- Authorized SSH keys from `ssh_public_keys` for the `ubuntu` user
- SSH settings: custom port (`ssh_port`), no root login, max 3 login tries, no password login

## What Terraform creates

- A private network `10.0.0.0/16` with one subnet `10.0.1.0/24`
- Internet access for the subnet
- A firewall: SSH on `ssh_port` (read from `group_vars/all.yaml`) restricted to `my_ip`, public HTTP on port 80, plus all traffic between servers
- 3 servers (`t3.micro`): `web`, `db`, `deploy`
- The `inventory` file with the server IPs

## Change settings

- SSH keys: `group_vars/all.yaml`
- SSH port: `group_vars/all.yaml` (`ssh_port`) — `terraform/main.tf` reads it from there automatically
- Who can connect with SSH: `my_ip` in `terraform/terraform.tfvars` (must be a specific CIDR like `203.0.113.10/32`, not `0.0.0.0/0`)
- Database, Grafana, and Prometheus credentials: `group_vars/services.yaml` (encrypt new passwords with `ansible-vault encrypt_string --ask-vault-pass '<password>' --name '<var_name>'`)
- Server list: `servers` in `terraform/main.tf`

## After changes

- Changed the service roles or `services.yaml`: run steps 4 and 5 again (or `./full_provision.sh --skip-build`).
- Changed the image (`packer-gold-image.pkr.hcl`, `site.yaml`, or `roles/init`): run steps 1 to 5 (or `./full_provision.sh`). Terraform makes new servers from the new image, so the IPs change and `inventory` updates automatically.

## Add a new server type

1. Add the name to `servers` in `terraform/main.tf`, for example `"batch"`.
2. Add `batch` under `[services:children]` in `groups.ini` (so it gets `group_vars/services.yaml` for DNS/monitoring).
3. Create `roles/batch/tasks/main.yaml`.
4. Add this to `services.yaml`:

```yaml
- name: install batch
  hosts: batch
  roles:
    - batch
```

5. Run steps 2 to 5 (or `./full_provision.sh --skip-build`).

## Common problems

- **Ansible says `UNREACHABLE`**: the servers are still starting. Wait a moment and try again.
- **Terraform can't find the AMI**: build the image first (step 1).
- **Ansible says `Attempting to decrypt but no vault secrets found`**: pass `--ask-vault-pass`, or set `ANSIBLE_VAULT_PASSWORD_FILE=~/.ansible/vault_password`.
- **Ansible or SSH fails with `Permission denied (publickey)`**: make sure your public key is in `group_vars/all.yaml` and you rebuilt the AMI. If your private key has a non-default filename, set `ANSIBLE_PRIVATE_KEY_FILE=/path/to/key` or configure it in `~/.ssh/config`.
- **SSH does not connect**: check `my_ip` in `terraform/terraform.tfvars` and verify the port matches `ssh_port` in `group_vars/all.yaml`.
- **SSH says `Too many authentication failures`**: use `ssh -p 2222 -i ~/.ssh/<your-key> -o IdentitiesOnly=yes ubuntu@<server ip>`.
