#!/usr/bin/env bash
# Deletes the ALB, Auto Scaling Group, servers, network, SSM parameter,
# and ONLY Lab 2's web-image-German-* AMIs (leaves Lab 1's golden-image-German-* alone).
# Run from the repo folder.
set -e

export AWS_DEFAULT_REGION=eu-north-1

if [ -d terraform/.terraform ] || [ -f terraform/terraform.tfstate ]; then
  terraform -chdir=terraform init
  if [ -f terraform/terraform.tfvars ]; then
    terraform -chdir=terraform destroy -auto-approve
  else
    terraform -chdir=terraform destroy -auto-approve -var="my_ip=127.0.0.1/32"
  fi
fi

aws ssm delete-parameter --name /gritt/mysql_password 2>/dev/null || true
aws iam delete-role-policy --role-name gritt-web-role --policy-name gritt-web-ssm-read-policy 2>/dev/null || true
aws iam delete-role-policy --role-name gritt-deploy-role --policy-name gritt-deploy-prometheus-ec2-sd 2>/dev/null || true

for ami in $(aws ec2 describe-images --owners self --filters "Name=name,Values=web-image-German-*" --query "Images[].ImageId" --output text); do
  snapshots=$(aws ec2 describe-images --image-ids "$ami" --query "Images[0].BlockDeviceMappings[].Ebs.SnapshotId" --output text)
  aws ec2 deregister-image --image-id "$ami"
  for snap in $snapshots; do
    if [ "$snap" != "None" ]; then
      aws ec2 delete-snapshot --snapshot-id "$snap"
    fi
  done
  echo "deleted $ami and $snapshots"
done
