output "public_ip_address" {
  description = "Public IP address of the Linux VM"
  value       = azurerm_public_ip.main.ip_address
}

output "ssh_connection" {
  description = "SSH command to connect to the VM"
  value       = "ssh ${var.admin_username}@${azurerm_public_ip.main.ip_address}"
}

output "resource_group_name" {
  description = "Name of the resource group"
  value       = azurerm_resource_group.main.name
}

output "vm_id" {
  description = "Azure resource ID of the VM"
  value       = azurerm_linux_virtual_machine.main.id
}
