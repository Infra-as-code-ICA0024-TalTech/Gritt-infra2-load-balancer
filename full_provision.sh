#!/usr/bin/env bash
# Builds the Lab 2 Web AMI (unless --skip-build is passed), uploads the MySQL
# password into AWS SSM Parameter Store, creates the VPC, ALB, Auto Scaling
# Group, db1, and deploy1, configures db1/deploy1 with Ansible, and runs tests.
# Run from the repo folder.
set -e

export AWS_DEFAULT_REGION=eu-north-1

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

mysql_password=$(ansible localhost -i localhost, -c local -e @group_vars/services.yaml -m debug -a "msg={{ mysql_password }}" | grep '"msg":' | sed 's/.*"msg": "\(.*\)"/\1/')
if [ -z "$mysql_password" ]; then
  echo "Failed to decrypt mysql_password from group_vars/services.yaml"
  exit 1
fi

aws ssm put-parameter \
  --name /gritt/mysql_password \
  --type SecureString \
  --value "$mysql_password" \
  --overwrite > /dev/null
unset mysql_password

if [ ! -f terraform/terraform.tfvars ]; then
  my_ip=$(curl -s https://checkip.amazonaws.com)
  echo "my_ip = \"$my_ip/32\"" > terraform/terraform.tfvars
  echo "Created terraform/terraform.tfvars with my_ip = $my_ip/32"
fi

if [ "$1" != "--skip-build" ]; then
  packer init packer-web-image.pkr.hcl
  packer build packer-web-image.pkr.hcl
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
