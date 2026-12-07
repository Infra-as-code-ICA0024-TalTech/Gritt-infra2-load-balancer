#!/usr/bin/env bash
# Deletes the ALB, Auto Scaling Group, servers, and network,
# then deregisters golden images and deletes their snapshots.
# Run from the repo folder.
set -e

export AWS_DEFAULT_REGION=eu-north-1

if [ -d terraform/.terraform ] || [ -f terraform/terraform.tfstate ]; then
  terraform -chdir=terraform init
  if [ -f terraform/terraform.tfvars ]; then
    terraform -chdir=terraform destroy -auto-approve -var="mysql_password=dummy"
  else
    terraform -chdir=terraform destroy -auto-approve -var="my_ip=127.0.0.1/32" -var="mysql_password=dummy"
  fi
fi

for ami in $(aws ec2 describe-images --owners self --filters "Name=name,Values=golden-image-German-*" --query "Images[].ImageId" --output text); do
  snapshots=$(aws ec2 describe-images --image-ids "$ami" --query "Images[0].BlockDeviceMappings[].Ebs.SnapshotId" --output text)
  aws ec2 deregister-image --image-id "$ami"
  for snap in $snapshots; do
    if [ "$snap" != "None" ]; then
      aws ec2 delete-snapshot --snapshot-id "$snap"
    fi
  done
  echo "deleted $ami and $snapshots"
done
