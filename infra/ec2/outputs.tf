output "public_ip" {
  value = aws_eip.app.public_ip
}

output "url" {
  value = "https://${local.hostname}"
}

output "instance_id" {
  value = aws_instance.app.id
}
