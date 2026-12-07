#!/usr/bin/env bash
# Builds the image (unless --skip-build is passed), creates the VPC, ALB,
# Auto Scaling Group (2-4 web VMs with ProxySQL + HAProxy + Docker AGAMA),
# db1, and deploy1, configures db1/deploy1 with Ansible, and runs test.yaml.
# Run from the repo folder.
set -e

ansible-galaxy collection install -r requirements.yml

if [ -z "$ANSIBLE_VAULT_PASSWORD_FILE" ]; then
  if [ -f "$HOME/.ansible/vault_password" ]; then
    export ANSIBLE_VAULT_PASSWORD_FILE="$HOME/.ansible/vault_password"
  else
    trap "rm -f .vault_pass.tmp" EXIT
    echo -n "Ansible Vault password: "
    read -s vault_pass
    echo ""
    echo -n "$vault_pass" > .vault_pass.tmp
    chmod 600 .vault_pass.tmp
    export ANSIBLE_VAULT_PASSWORD_FILE=".vault_pass.tmp"
  fi
fi

# Read MySQL password from Ansible Vault for Web ASG user_data (fails fast if vault password is wrong)
TF_VAR_mysql_password=$(ansible localhost -i localhost, -c local -e @group_vars/services.yaml -m debug -a "msg={{ mysql_password }}" | grep '"msg":' | sed 's/.*"msg": "\(.*\)"/\1/')
if [ -z "$TF_VAR_mysql_password" ]; then
  echo "Failed to decrypt mysql_password from group_vars/services.yaml"
  exit 1
fi
export TF_VAR_mysql_password

if [ ! -f terraform/terraform.tfvars ]; then
  my_ip=$(curl -s https://checkip.amazonaws.com)
  echo "my_ip = \"$my_ip/32\"" > terraform/terraform.tfvars
  echo "Created terraform/terraform.tfvars with my_ip = $my_ip/32"
fi

if [ "$1" != "--skip-build" ]; then
  packer init .
  packer build .
fi

terraform -chdir=terraform init
terraform -chdir=terraform apply -auto-approve

echo "Waiting for SSH on db1 and deploy1..."
attempts=0
until ansible all -m wait_for_connection -a "timeout=10" > /dev/null 2>&1; do
  attempts=$((attempts + 1))
  if [ "$attempts" -ge 24 ]; then
    echo "Timed out waiting for SSH."
    exit 1
  fi
  sleep 5
done

ansible-playbook services.yaml
ansible-playbook test.yaml
