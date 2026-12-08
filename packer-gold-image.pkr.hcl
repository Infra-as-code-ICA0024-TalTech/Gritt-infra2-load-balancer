packer {
  required_plugins {
    amazon  = { source = "github.com/hashicorp/amazon", version = ">= 1.2.0" }
    ansible = { source = "github.com/hashicorp/ansible", version = ">= 1.1.0" }
  }
}

source "amazon-ebs" "golden-image-German" {
  region        = "eu-north-1"
  instance_type = "t3.micro"
  ssh_username  = "ubuntu"
  ami_name      = "golden-image-German-${formatdate("YYYYMMDDhhmmss", timestamp())}"

  source_ami_filter {
    owners      = ["099720109477"]
    most_recent = true
    filters = {
      name = "ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-amd64-server-*"
    }
  }
}

build {
  sources = ["source.amazon-ebs.golden-image-German"]

  provisioner "ansible" {
    playbook_file = "site.yaml"
    user          = "ubuntu"
  }
}
