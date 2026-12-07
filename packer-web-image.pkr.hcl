packer {
  required_plugins {
    amazon  = { source = "github.com/hashicorp/amazon", version = ">= 1.2.0" }
    ansible = { source = "github.com/hashicorp/ansible", version = ">= 1.1.0" }
  }
}

locals {
  ssh_port = yamldecode(file("group_vars/all.yaml")).ssh_port
}

source "amazon-ebs" "web-image-German" {
  region        = "eu-north-1"
  instance_type = "t3.micro"
  ssh_username  = "ubuntu"
  ssh_port      = local.ssh_port
  ami_name      = "web-image-German-${formatdate("YYYYMMDDhhmmss", timestamp())}"

  source_ami_filter {
    owners      = ["self"]
    most_recent = true
    filters = {
      name = "golden-image-German-*"
    }
  }
}

build {
  sources = ["source.amazon-ebs.web-image-German"]

  provisioner "ansible" {
    playbook_file = "web-image.yaml"
    user          = "ubuntu"
  }
}
