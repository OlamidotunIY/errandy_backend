output "instance_id" {
  description = "EC2 Instance ID of the Errandy K3s node"
  value       = aws_instance.k3s_node.id
}

output "aws_region" {
  description = "AWS region"
  value       = var.aws_region
}

output "k3s_vm_public_ip" {
  description = "Initial public IP at terraform apply (note: dynamic IP changes across stop/start; use aws-ops.ps1 ip)"
  value       = aws_instance.k3s_node.public_ip
}

output "k3s_vm_private_ip" {
  description = "Private IP of the Errandy K3s node"
  value       = aws_instance.k3s_node.private_ip
}
