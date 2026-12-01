# One small EC2 server running the app + Redis in Docker.

# Latest Amazon Linux 2023 image
data "aws_ssm_parameter" "al2023" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

data "aws_vpc" "default" {
  default = true
}

# ---------------------------------------------------------------------------
# Shell access through SSM Session Manager (no SSH keys, no port 22)
# ---------------------------------------------------------------------------

resource "aws_iam_role" "ec2" {
  name = "pixel-canvas-ec2"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "ssm" {
  role       = aws_iam_role.ec2.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "ec2" {
  name = "pixel-canvas-ec2"
  role = aws_iam_role.ec2.name
}

# ---------------------------------------------------------------------------
# Firewall
# ---------------------------------------------------------------------------

resource "aws_security_group" "web" {
  name        = "pixel-canvas-web"
  description = "HTTP in from anywhere, all traffic out"
  vpc_id      = data.aws_vpc.default.id

  # 80 stays open for the HTTPS certificate challenge and the redirect to 443
  ingress {
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  ingress {
    from_port   = 443
    to_port     = 443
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

# ---------------------------------------------------------------------------
# Server
# ---------------------------------------------------------------------------

# Fixed IP, so the hostname (and its certificate) survive the server being replaced
resource "aws_eip" "app" {
  domain = "vpc"
  tags = {
    Name = "pixel-canvas"
  }
}

locals {
  # sslip.io resolves 1-2-3-4.sslip.io to 1.2.3.4, so no domain purchase is needed
  hostname = "${replace(aws_eip.app.public_ip, ".", "-")}.sslip.io"
}

resource "aws_eip_association" "app" {
  instance_id   = aws_instance.app.id
  allocation_id = aws_eip.app.id
}

resource "aws_instance" "app" {
  ami                    = data.aws_ssm_parameter.al2023.value
  instance_type          = var.instance_type
  vpc_security_group_ids = [aws_security_group.web.id]
  iam_instance_profile   = aws_iam_instance_profile.ec2.name

  user_data = templatefile("${path.module}/user_data.sh.tftpl", {
    app_image = var.app_image
    hostname  = local.hostname
  })
  user_data_replace_on_change = true

  tags = {
    Name = "pixel-canvas"
  }

  lifecycle {
    ignore_changes = [ami]
  }
}

