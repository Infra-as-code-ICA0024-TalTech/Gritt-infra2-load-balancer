# =====================================================================
# Lab 2: AWS ALB + Auto Scaling Group (2–4 Web VMs with ProxySQL,
# HAProxy, and Docker AGAMA) + 1 fixed DB server (db1) + 1 fixed
# monitoring server (deploy1), all built from the Lab 1 golden AMI.
# =====================================================================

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

# ---------------------------------------------------------------------
# 1. VARIABLES & LOCALS
# ---------------------------------------------------------------------

# Who may SSH in (e.g. "203.0.113.10/32"). Must not be open to 0.0.0.0/0.
variable "my_ip" {
  type = string

  validation {
    condition     = can(cidrhost(var.my_ip, 0)) && var.my_ip != "0.0.0.0/0"
    error_message = "my_ip must be a specific CIDR block (e.g. 203.0.113.10/32), not 0.0.0.0/0."
  }
}

# Passed by full_provision.sh from Ansible Vault (via TF_VAR_mysql_password).
variable "mysql_password" {
  type      = string
  sensitive = true
}

variable "fixed_servers" {
  type    = set(string)
  default = ["db", "deploy"]
}

locals {
  ssh_port   = yamldecode(file("${path.module}/../group_vars/all.yaml")).ssh_port
  mysql_user = "agama"
}

# ---------------------------------------------------------------------
# 2. DATA SOURCE: Lab 1 Golden AMI
# ---------------------------------------------------------------------

data "aws_ami" "golden" {
  owners      = ["self"]
  most_recent = true

  filter {
    name   = "name"
    values = ["golden-image-German-*"]
  }
}

# ---------------------------------------------------------------------
# 3. NETWORK (2 Availability Zones required for AWS ALB + ASG)
# ---------------------------------------------------------------------

resource "aws_vpc" "main" {
  cidr_block = "10.0.0.0/16"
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

resource "aws_internet_gateway" "main" {
  vpc_id = aws_vpc.main.id
}

resource "aws_route" "internet" {
  route_table_id         = aws_vpc.main.main_route_table_id
  destination_cidr_block = "0.0.0.0/0"
  gateway_id             = aws_internet_gateway.main.id
}

# ---------------------------------------------------------------------
# 4. SECURITY GROUPS (Chained: Internet -> ALB SG -> Web SG)
# ---------------------------------------------------------------------

# Public Application Load Balancer firewall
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

# Auto-scaled Web VMs: HTTP ONLY from the ALB (chained SG), SSH ONLY from my_ip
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
    from_port   = local.ssh_port
    to_port     = local.ssh_port
    protocol    = "tcp"
    cidr_blocks = [var.my_ip]
  }

  ingress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = [aws_vpc.main.cidr_block]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

# Fixed backend servers (db1, deploy1): SSH from my_ip, HTTP for Grafana/Prometheus, internal VPC traffic
resource "aws_security_group" "servers" {
  name   = "gritt-servers-sg"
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
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = [aws_vpc.main.cidr_block]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

# ---------------------------------------------------------------------
# 5. FIXED SERVERS (1 DB server: db1 + 1 Monitoring server: deploy1)
# ---------------------------------------------------------------------

resource "aws_instance" "server" {
  for_each = var.fixed_servers

  ami                    = data.aws_ami.golden.id
  instance_type          = "t3.micro"
  subnet_id              = aws_subnet.public_a.id
  vpc_security_group_ids = [aws_security_group.servers.id]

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

# ---------------------------------------------------------------------
# 6. APPLICATION LOAD BALANCER (ALB + Target Group + Listener)
# ---------------------------------------------------------------------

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

# ---------------------------------------------------------------------
# 7. WEB LAUNCH TEMPLATE + AUTO SCALING GROUP (2 -> 4 Web VMs)
# ---------------------------------------------------------------------

resource "aws_launch_template" "web" {
  name_prefix            = "gritt-web-"
  image_id               = data.aws_ami.golden.id
  instance_type          = "t3.micro"
  vpc_security_group_ids = [aws_security_group.web.id]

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
    db1_ip         = aws_instance.server["db"].private_ip
    mysql_user     = local.mysql_user
    mysql_password = var.mysql_password
  }))
}

resource "aws_autoscaling_group" "web" {
  name                      = "gritt-web-asg"
  min_size                  = 2
  desired_capacity          = 2
  max_size                  = 4
  vpc_zone_identifier       = [aws_subnet.public_a.id, aws_subnet.public_b.id]
  target_group_arns         = [aws_lb_target_group.web.arn]
  health_check_type         = "ELB"
  health_check_grace_period = 360
  default_instance_warmup   = 180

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
}

# ---------------------------------------------------------------------
# 8. AUTO SCALING POLICIES (Target Tracking: CPU + ALB Requests)
# ---------------------------------------------------------------------

resource "aws_autoscaling_policy" "web_cpu" {
  name                      = "gritt-web-cpu-target"
  autoscaling_group_name    = aws_autoscaling_group.web.name
  policy_type               = "TargetTrackingScaling"
  estimated_instance_warmup = 180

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
  estimated_instance_warmup = 180

  target_tracking_configuration {
    predefined_metric_specification {
      predefined_metric_type = "ALBRequestCountPerTarget"
      resource_label         = "${aws_lb.web.arn_suffix}/${aws_lb_target_group.web.arn_suffix}"
    }
    target_value = 50.0
  }
}

# ---------------------------------------------------------------------
# 9. ANSIBLE INVENTORY & ALB VARS
# ---------------------------------------------------------------------

resource "local_file" "inventory" {
  filename = "${path.module}/../inventory"
  content  = join("\n", [for role, server in aws_instance.server : "[${role}]\n${role}1 ansible_host=${server.public_ip}\n"])
}

resource "local_file" "alb_vars" {
  filename = "${path.module}/../alb_vars.yaml"
  content  = "alb_dns_name: ${aws_lb.web.dns_name}\n"
}

# ---------------------------------------------------------------------
# 10. OUTPUTS
# ---------------------------------------------------------------------

output "alb_url" {
  value = "http://${aws_lb.web.dns_name}"
}

output "public_ips" {
  value = { for role, server in aws_instance.server : role => server.public_ip }
}

output "private_ips" {
  value = { for role, server in aws_instance.server : role => server.private_ip }
}
