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

golden_ami=$(aws ec2 describe-images --owners self --filters "Name=name,Values=golden-image-German-*" --query "Images[0].ImageId" --output text)
if [ -z "$golden_ami" ] || [ "$golden_ami" = "None" ]; then
  echo "No golden-image-German-* AMI found, building base golden image..."
  packer init packer-gold-image.pkr.hcl
  packer build packer-gold-image.pkr.hcl
fi

if [ "$1" != "--skip-build" ]; then
  packer init packer-web-image.pkr.hcl
  packer build packer-web-image.pkr.hcl
fi

# IAM roles & policies (managed via AWS CLI because the shared student SSO role
# allows Create/List/PutRolePolicy/PassRole, but omits GetInstanceProfile & DeleteRole):
# - gritt-web-role: ONLY reads /gritt/mysql_password from SSM (+ KMS decrypt via SSM).
# - gritt-deploy-role: ONLY read-only ec2:DescribeInstances for Prometheus ec2_sd_configs.
# - db1 gets NO IAM role at all.
account_id=$(aws sts get-caller-identity --query Account --output text)
ec2_trust='{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ec2.amazonaws.com"},"Action":"sts:AssumeRole"}]}'

# Web VM IAM Role + least-privilege SSM read policy + Instance Profile
if ! aws iam get-role --role-name gritt-web-role > /dev/null 2>&1; then
  aws iam create-role --role-name gritt-web-role --assume-role-policy-document "$ec2_trust" > /dev/null
fi
aws iam put-role-policy \
  --role-name gritt-web-role \
  --policy-name gritt-web-ssm-read-policy \
  --policy-document "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Action\":[\"ssm:GetParameter\"],\"Resource\":\"arn:aws:ssm:eu-north-1:${account_id}:parameter/gritt/mysql_password\"},{\"Effect\":\"Allow\",\"Action\":[\"kms:Decrypt\"],\"Resource\":\"*\",\"Condition\":{\"StringEquals\":{\"kms:ViaService\":\"ssm.eu-north-1.amazonaws.com\"}}}]}"

if [ -z "$(aws iam list-instance-profiles --query "InstanceProfiles[?InstanceProfileName=='gritt-web-profile'].InstanceProfileName" --output text)" ]; then
  aws iam create-instance-profile --instance-profile-name gritt-web-profile > /dev/null
fi
if [ -z "$(aws iam list-instance-profiles-for-role --role-name gritt-web-role --query "InstanceProfiles[?InstanceProfileName=='gritt-web-profile'].InstanceProfileName" --output text)" ]; then
  aws iam add-role-to-instance-profile --instance-profile-name gritt-web-profile --role-name gritt-web-role
  sleep 10
fi

# Monitoring (deploy1) IAM Role + read-only EC2 discovery policy + Instance Profile
if ! aws iam get-role --role-name gritt-deploy-role > /dev/null 2>&1; then
  aws iam create-role --role-name gritt-deploy-role --assume-role-policy-document "$ec2_trust" > /dev/null
fi
aws iam put-role-policy \
  --role-name gritt-deploy-role \
  --policy-name gritt-deploy-prometheus-ec2-sd \
  --policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":["ec2:DescribeInstances"],"Resource":"*"}]}'

if [ -z "$(aws iam list-instance-profiles --query "InstanceProfiles[?InstanceProfileName=='gritt-deploy-profile'].InstanceProfileName" --output text)" ]; then
  aws iam create-instance-profile --instance-profile-name gritt-deploy-profile > /dev/null
fi
if [ -z "$(aws iam list-instance-profiles-for-role --role-name gritt-deploy-role --query "InstanceProfiles[?InstanceProfileName=='gritt-deploy-profile'].InstanceProfileName" --output text)" ]; then
  aws iam add-role-to-instance-profile --instance-profile-name gritt-deploy-profile --role-name gritt-deploy-role
  sleep 10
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
