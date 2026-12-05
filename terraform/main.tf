# =====================================================================
# Creates a private network and one server per name in var.servers,
# all from the newest golden AMI, then writes the Ansible inventory.
#
# Commands (run in this folder):
#   terraform init     download providers (once, and after adding one)
#   terraform plan     show what would change; changes nothing
#   terraform apply    make the changes (asks for "yes")
#   terraform destroy  delete everything this file created
# =====================================================================


# ---------------------------------------------------------------------
# 1. PROVIDERS
# Plugins Terraform uses: "aws" calls the AWS API, "local" writes files
# on your machine. "~> 6.0" = any 6.x version, never 7.0.
# ---------------------------------------------------------------------
terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
    local = {
      source  = "hashicorp/local"
      version = "~> 2.0"
    }
  }
}

# Every AWS resource below is created in this region.
# Credentials come from ~/.aws/credentials or env vars, never this file.
provider "aws" {
  region = "eu-north-1"
}


# ---------------------------------------------------------------------
# 2. VARIABLES
# Inputs you change without editing code. Values come from
# terraform.tfvars (loaded automatically). No default = must be set.
# ---------------------------------------------------------------------

# Who may SSH in (e.g. "203.0.113.10/32"). Must not be open to 0.0.0.0/0.
variable "my_ip" {
  type = string

  validation {
    condition     = can(cidrhost(var.my_ip, 0)) && var.my_ip != "0.0.0.0/0"
    error_message = "my_ip must be a specific CIDR block (e.g. 203.0.113.10/32), not 0.0.0.0/0."
  }
}

# SSH port is read from ../group_vars/all.yaml so Packer, Terraform, and Ansible share one value.
locals {
  ssh_port = yamldecode(file("${path.module}/../group_vars/all.yaml")).ssh_port
}

# One server per name. The name becomes its Role tag and inventory group.
# Add "batch" here, apply, and you get a new server + a [batch] group.
variable "servers" {
  type    = set(string)
  default = ["web", "db", "deploy"]
}


# ---------------------------------------------------------------------
# 3. DATA SOURCE: read something that already exists
# Finds the newest AMI built by Packer. Terraform doesn't own it,
# so terraform destroy never deletes it.
# ---------------------------------------------------------------------
data "aws_ami" "golden" {
  owners      = ["self"] # only AMIs from your own account
  most_recent = true     # every Packer build matches; take the newest

  filter {
    name   = "name"                    # filter on the AMI's name
    values = ["golden-image-German-*"] # Packer's ami_name; * = timestamp
  }
}
# ---------------------------------------------------------------------
# 4. NETWORK
# Your own private network instead of AWS's default VPC.
# ---------------------------------------------------------------------

# The whole private network: 10.0.0.0 - 10.0.255.255.
# AWS creates a main route table for it automatically.
resource "aws_vpc" "main" {
  cidr_block = "10.0.0.0/16"
}

# One segment of the VPC. Servers get private IPs 10.0.1.x from here.
# map_public_ip_on_launch: subnets you create give no public IP by
# default; without one, Ansible on your laptop can't reach the servers.
resource "aws_subnet" "main" {
  vpc_id                  = aws_vpc.main.id
  cidr_block              = "10.0.1.0/24"
  map_public_ip_on_launch = true
}

# The router between your VPC and the internet.
resource "aws_internet_gateway" "main" {
  vpc_id = aws_vpc.main.id
}

# Default route: everything not inside the VPC goes to the internet
# gateway. Added to the VPC's main route table, which the subnet uses
# automatically because it has no route table of its own.
resource "aws_route" "internet" {
  route_table_id         = aws_vpc.main.main_route_table_id
  destination_cidr_block = "0.0.0.0/0"
  gateway_id             = aws_internet_gateway.main.id
}


# ---------------------------------------------------------------------
# 5. FIREWALL (security group)
# Stateful: replies to allowed traffic are always let back in.
# ---------------------------------------------------------------------
resource "aws_security_group" "servers" {
  name   = "gritt-servers"
  vpc_id = aws_vpc.main.id # a security group belongs to one VPC

  # SSH on your custom port, from the addresses in my_ip.
  ingress {
    from_port   = local.ssh_port
    to_port     = local.ssh_port
    protocol    = "tcp"
    cidr_blocks = [var.my_ip]
  }

  # HTTP (nginx): public AGAMA app on web; authenticated Grafana and Prometheus on deploy.
  ingress {
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  # All traffic between servers that have this same security group.
  # protocol "-1" = every protocol (ping too); ports must then be 0.
  ingress {
    from_port = 0
    to_port   = 0
    protocol  = "-1"
    self      = true
  }

  # All outgoing traffic. Terraform removes AWS's default outgoing rule,
  # so without this the servers can't reach the internet (apt fails).
  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}


# ---------------------------------------------------------------------
# 6. SERVERS
# One per name in var.servers: server["web"], ["db"], ["deploy"].
# A newer golden AMI = these get replaced (-/+) on the next apply.
# No key_name: your SSH keys are already baked into the AMI.
# ---------------------------------------------------------------------
resource "aws_instance" "server" {
  for_each = var.servers

  ami                    = data.aws_ami.golden.id # newest golden AMI
  instance_type          = "t3.micro"             # 2 vCPU, 1 GB RAM
  subnet_id              = aws_subnet.main.id     # inside your subnet
  vpc_security_group_ids = [aws_security_group.servers.id]

  tags = {
    Name = each.key # name shown in the EC2 console
    Role = each.key # for an Ansible dynamic inventory later
  }
}


# ---------------------------------------------------------------------
# 7. ANSIBLE INVENTORY
# Written to ../inventory once the servers have IPs, and rewritten
# whenever the IPs change. Edit this template, never the file itself.
# Hosts are named web1, db1, deploy1 (the course roles use names for DNS).
# path.module = the folder this file is in.
# ---------------------------------------------------------------------
resource "local_file" "inventory" {
  filename = "${path.module}/../inventory"
  content  = join("\n", [for role, server in aws_instance.server : "[${role}]\n${role}1 ansible_host=${server.public_ip}\n"])
}


# ---------------------------------------------------------------------
# 8. OUTPUTS
# Printed after apply, and anytime with: terraform output
# ---------------------------------------------------------------------

# For you and Ansible, connecting from outside AWS.
output "public_ips" {
  value = { for role, server in aws_instance.server : role => server.public_ip }
}

# For the servers to reach each other inside the VPC.
output "private_ips" {
  value = { for role, server in aws_instance.server : role => server.private_ip }
}
