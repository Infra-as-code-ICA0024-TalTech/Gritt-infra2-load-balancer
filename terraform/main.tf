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

provider "aws" {
  region = "eu-north-1"
}

variable "my_ip" {
  type = string

  validation {
    condition     = can(cidrhost(var.my_ip, 0)) && var.my_ip != "0.0.0.0/0"
    error_message = "my_ip must be a specific CIDR block (e.g. 203.0.113.10/32), not 0.0.0.0/0."
  }
}

variable "fixed_servers" {
  type    = set(string)
  default = ["db", "deploy"]
}

data "aws_caller_identity" "current" {}

locals {
  all_vars         = yamldecode(file("${path.module}/../group_vars/all.yaml"))
  ssh_port         = local.all_vars.ssh_port
  proxysql_version = local.all_vars.proxysql_version
  mysql_user       = "agama"
  ssm_param_name   = "/gritt/mysql_password"
}

data "aws_ami" "golden" {
  owners      = ["self"]
  most_recent = true

  filter {
    name   = "name"
    values = ["golden-image-German-*"]
  }
}

data "aws_ami" "web" {
  owners      = ["self"]
  most_recent = true

  filter {
    name   = "name"
    values = ["web-image-German-*"]
  }
}

resource "aws_vpc" "main" {
  cidr_block           = "10.0.0.0/16"
  enable_dns_support   = true
  enable_dns_hostnames = true
}

resource "aws_subnet" "public_a" {
  vpc_id                  = aws_vpc.main.id
  cidr_block              = "10.0.1.0/24"
  availability_zone       = "eu-north-1a"
  map_public_ip_on_launch = true
}

resource "aws_subnet" "public_b" {
  vpc_id                  = aws_vpc.main.id
  cidr_block              = "10.0.2.0/24"
  availability_zone       = "eu-north-1b"
  map_public_ip_on_launch = true
}

resource "aws_subnet" "private_a" {
  vpc_id                  = aws_vpc.main.id
  cidr_block              = "10.0.11.0/24"
  availability_zone       = "eu-north-1a"
  map_public_ip_on_launch = false
}

resource "aws_subnet" "private_b" {
  vpc_id                  = aws_vpc.main.id
  cidr_block              = "10.0.12.0/24"
  availability_zone       = "eu-north-1b"
  map_public_ip_on_launch = false
}

resource "aws_internet_gateway" "main" {
  vpc_id = aws_vpc.main.id
}

resource "aws_route" "internet" {
  route_table_id         = aws_vpc.main.main_route_table_id
  destination_cidr_block = "0.0.0.0/0"
  gateway_id             = aws_internet_gateway.main.id
}

resource "aws_route_table" "private" {
  vpc_id = aws_vpc.main.id

  tags = {
    Name = "gritt-private-rt"
  }
}

resource "aws_route_table_association" "private_a" {
  subnet_id      = aws_subnet.private_a.id
  route_table_id = aws_route_table.private.id
}

resource "aws_route_table_association" "private_b" {
  subnet_id      = aws_subnet.private_b.id
  route_table_id = aws_route_table.private.id
}

resource "aws_security_group" "alb" {
  name   = "gritt-alb-sg"
  vpc_id = aws_vpc.main.id

  ingress {
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_security_group" "deploy" {
  name   = "gritt-deploy-sg"
  vpc_id = aws_vpc.main.id

  ingress {
    from_port   = local.ssh_port
    to_port     = local.ssh_port
    protocol    = "tcp"
    cidr_blocks = [var.my_ip]
  }

  ingress {
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  ingress {
    from_port = 9100
    to_port   = 9100
    protocol  = "tcp"
    self      = true
  }

  ingress {
    from_port = 9113
    to_port   = 9113
    protocol  = "tcp"
    self      = true
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_security_group" "web" {
  name   = "gritt-web-sg"
  vpc_id = aws_vpc.main.id

  ingress {
    from_port       = 80
    to_port         = 80
    protocol        = "tcp"
    security_groups = [aws_security_group.alb.id]
  }

  ingress {
    from_port       = 9100
    to_port         = 9100
    protocol        = "tcp"
    security_groups = [aws_security_group.deploy.id]
  }

  ingress {
    from_port       = 9101
    to_port         = 9101
    protocol        = "tcp"
    security_groups = [aws_security_group.deploy.id]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_security_group" "db" {
  name   = "gritt-db-sg"
  vpc_id = aws_vpc.main.id

  ingress {
    from_port   = local.ssh_port
    to_port     = local.ssh_port
    protocol    = "tcp"
    cidr_blocks = [var.my_ip]
  }

  ingress {
    from_port       = 3306
    to_port         = 3306
    protocol        = "tcp"
    security_groups = [aws_security_group.web.id]
  }

  ingress {
    from_port       = 53
    to_port         = 53
    protocol        = "udp"
    security_groups = [aws_security_group.deploy.id]
    self            = true
  }

  ingress {
    from_port       = 53
    to_port         = 53
    protocol        = "tcp"
    security_groups = [aws_security_group.deploy.id]
    self            = true
  }

  ingress {
    from_port       = 9100
    to_port         = 9100
    protocol        = "tcp"
    security_groups = [aws_security_group.deploy.id]
  }

  ingress {
    from_port       = 9104
    to_port         = 9104
    protocol        = "tcp"
    security_groups = [aws_security_group.deploy.id]
  }

  ingress {
    from_port       = 9119
    to_port         = 9119
    protocol        = "tcp"
    security_groups = [aws_security_group.deploy.id]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_security_group" "ssm_endpoint" {
  name   = "gritt-ssm-endpoint-sg"
  vpc_id = aws_vpc.main.id

  ingress {
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    security_groups = [aws_security_group.web.id]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_vpc_endpoint" "ssm" {
  vpc_id              = aws_vpc.main.id
  service_name        = "com.amazonaws.eu-north-1.ssm"
  vpc_endpoint_type   = "Interface"
  subnet_ids          = [aws_subnet.private_a.id, aws_subnet.private_b.id]
  security_group_ids  = [aws_security_group.ssm_endpoint.id]
  private_dns_enabled = true

  tags = {
    Name = "gritt-ssm-endpoint"
  }
}

# IAM roles & policies (least-privilege per server type):
# - Web VMs can ONLY read /gritt/mysql_password from SSM Parameter Store.
# - deploy1 can ONLY list EC2 instances (ec2:DescribeInstances) for Prometheus.
# - db1 gets NO IAM role at all.

# IAM Role for Auto-Scaled Web VMs
resource "aws_iam_role" "web" {
  name = "gritt-web-role"

  # Trust policy: ONLY AWS EC2 instances are allowed to wear this role.
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Principal = {
          Service = "ec2.amazonaws.com"
        }
        Action = "sts:AssumeRole"
      }
    ]
  })
}

# Inline permission policy attached to gritt-web-role:
# - Statement 1: Allow reading ONLY the single /gritt/mysql_password SSM secret.
# - Statement 2: Allow KMS decryption ONLY when called via SSM in eu-north-1
#                (needed because /gritt/mysql_password is an encrypted SecureString).
resource "aws_iam_role_policy" "web_ssm" {
  name = "gritt-web-ssm-read-policy"
  role = aws_iam_role.web.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["ssm:GetParameter"]
        Resource = "arn:aws:ssm:eu-north-1:${data.aws_caller_identity.current.account_id}:parameter${local.ssm_param_name}"
      },
      {
        Effect   = "Allow"
        Action   = ["kms:Decrypt"]
        Resource = "*"
        Condition = {
          StringEquals = {
            "kms:ViaService" = "ssm.eu-north-1.amazonaws.com"
          }
        }
      }
    ]
  })
}

# Instance Profile: the container AWS uses to attach an IAM Role onto an EC2 VM.
resource "aws_iam_instance_profile" "web" {
  name = "gritt-web-profile"
  role = aws_iam_role.web.name
}

#  IAM Role for Monitoring Server
resource "aws_iam_role" "deploy" {
  name = "gritt-deploy-role"

  # Trust policy: ONLY EC2 instances can assume this role.
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Principal = {
          Service = "ec2.amazonaws.com"
        }
        Action = "sts:AssumeRole"
      }
    ]
  })
}

# Inline permission policy attached to gritt-deploy-role:
# Grants read-only ec2:DescribeInstances so Prometheus ec2_sd_configs can
# discover private IPs of running Web ASG VMs (cannot read SSM secrets or modify EC2).
resource "aws_iam_role_policy" "deploy_ec2_sd" {
  name = "gritt-deploy-prometheus-ec2-sd"
  role = aws_iam_role.deploy.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["ec2:DescribeInstances"]
        Resource = "*"
      }
    ]
  })
}

resource "aws_iam_instance_profile" "deploy" {
  name = "gritt-deploy-profile"
  role = aws_iam_role.deploy.name
}

resource "aws_instance" "server" {
  for_each = var.fixed_servers

  ami                    = data.aws_ami.golden.id
  instance_type          = "t3.micro"
  subnet_id              = aws_subnet.public_a.id
  vpc_security_group_ids = [each.key == "db" ? aws_security_group.db.id : aws_security_group.deploy.id]
  iam_instance_profile   = each.key == "deploy" ? aws_iam_instance_profile.deploy.name : null

  metadata_options {
    http_endpoint = "enabled"
    http_tokens   = "required"
  }

  root_block_device {
    volume_type           = "gp3"
    encrypted             = true
    delete_on_termination = true
  }

  tags = {
    Name = "${each.key}1"
    Role = each.key
  }
}

resource "aws_lb" "web" {
  name                       = "gritt-web-alb"
  internal                   = false
  load_balancer_type         = "application"
  security_groups            = [aws_security_group.alb.id]
  subnets                    = [aws_subnet.public_a.id, aws_subnet.public_b.id]
  drop_invalid_header_fields = true
  enable_deletion_protection = false
}

resource "aws_lb_target_group" "web" {
  name                          = "gritt-web-tg"
  port                          = 80
  protocol                      = "HTTP"
  vpc_id                        = aws_vpc.main.id
  load_balancing_algorithm_type = "least_outstanding_requests"
  deregistration_delay          = 30

  health_check {
    enabled             = true
    path                = "/"
    port                = "traffic-port"
    protocol            = "HTTP"
    matcher             = "200"
    interval            = 15
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 2
  }
}

resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.web.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.web.arn
  }
}

resource "aws_launch_template" "web" {
  name_prefix            = "gritt-web-"
  image_id               = data.aws_ami.web.id
  instance_type          = "t3.micro"
  vpc_security_group_ids = [aws_security_group.web.id]

  iam_instance_profile {
    name = aws_iam_instance_profile.web.name
  }

  metadata_options {
    http_endpoint = "enabled"
    http_tokens   = "required"
  }

  block_device_mappings {
    device_name = "/dev/sda1"
    ebs {
      volume_size           = 8
      volume_type           = "gp3"
      encrypted             = true
      delete_on_termination = true
    }
  }

  tag_specifications {
    resource_type = "instance"
    tags = {
      Name = "web-asg"
      Role = "web"
    }
  }

  tag_specifications {
    resource_type = "volume"
    tags = {
      Name = "web-asg-root"
      Role = "web"
    }
  }

  user_data = base64encode(templatefile("${path.module}/web_userdata.sh.tftpl", {
    db1_ip           = aws_instance.server["db"].private_ip
    mysql_user       = local.mysql_user
    ssm_param_name   = local.ssm_param_name
    proxysql_version = local.proxysql_version
  }))
}

resource "aws_autoscaling_group" "web" {
  name                      = "gritt-web-asg"
  min_size                  = 2
  desired_capacity          = 2
  max_size                  = 4
  vpc_zone_identifier       = [aws_subnet.private_a.id, aws_subnet.private_b.id]
  target_group_arns         = [aws_lb_target_group.web.arn]
  health_check_type         = "ELB"
  health_check_grace_period = 120
  default_instance_warmup   = 90

  launch_template {
    id      = aws_launch_template.web.id
    version = aws_launch_template.web.latest_version
  }

  instance_refresh {
    strategy = "Rolling"
    preferences {
      min_healthy_percentage = 50
    }
  }

  lifecycle {
    ignore_changes = [desired_capacity]
  }

  depends_on = [aws_vpc_endpoint.ssm]
}

resource "aws_autoscaling_policy" "web_cpu" {
  name                      = "gritt-web-cpu-target"
  autoscaling_group_name    = aws_autoscaling_group.web.name
  policy_type               = "TargetTrackingScaling"
  estimated_instance_warmup = 90

  target_tracking_configuration {
    predefined_metric_specification {
      predefined_metric_type = "ASGAverageCPUUtilization"
    }
    target_value = 50.0
  }
}

resource "aws_autoscaling_policy" "web_requests" {
  name                      = "gritt-web-requests-target"
  autoscaling_group_name    = aws_autoscaling_group.web.name
  policy_type               = "TargetTrackingScaling"
  estimated_instance_warmup = 90

  target_tracking_configuration {
    predefined_metric_specification {
      predefined_metric_type = "ALBRequestCountPerTarget"
      resource_label         = "${aws_lb.web.arn_suffix}/${aws_lb_target_group.web.arn_suffix}"
    }
    target_value = 50.0
  }
}

resource "local_file" "inventory" {
  filename = "${path.module}/../inventory"
  content  = join("\n", [for role, server in aws_instance.server : "[${role}]\n${role}1 ansible_host=${server.public_ip}\n"])
}

resource "local_file" "alb_vars" {
  filename = "${path.module}/../alb_vars.yaml"
  content  = "alb_dns_name: ${aws_lb.web.dns_name}\n"
}

output "alb_url" {
  value = "http://${aws_lb.web.dns_name}"
}

output "public_ips" {
  value = { for role, server in aws_instance.server : role => server.public_ip }
}

output "private_ips" {
  value = { for role, server in aws_instance.server : role => server.private_ip }
}
