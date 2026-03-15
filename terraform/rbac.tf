# Dedicated Proxmox user and API token for the Proxmox CCM.
# Minimal privileges: read-only access to VM and guest agent data.

resource "proxmox_virtual_environment_role" "ccm" {
  role_id    = "CCM-${local.cluster.name}"
  privileges = ["Sys.Audit", "VM.Audit"]
}

resource "proxmox_virtual_environment_user" "ccm" {
  comment = "Kubernetes CCM for cluster ${local.cluster.name}"
  user_id = "kubernetes-ccm-${local.cluster.name}@pve"
}

resource "proxmox_virtual_environment_acl" "ccm_user" {
  user_id   = proxmox_virtual_environment_user.ccm.user_id
  role_id   = proxmox_virtual_environment_role.ccm.role_id
  path      = "/"
  propagate = true
}

resource "proxmox_virtual_environment_user_token" "ccm" {
  comment               = "CCM token for cluster ${local.cluster.name}"
  token_name            = "ccm"
  user_id               = proxmox_virtual_environment_user.ccm.user_id
  privileges_separation = false
}

output "ccm_token_id" {
  description = "Proxmox API token ID for the CCM"
  value       = proxmox_virtual_environment_user_token.ccm.id
  sensitive   = false
}

output "ccm_token_secret" {
  description = "Proxmox API token secret for the CCM — paste into secrets.auto.tfvars as proxmox_ccm_token_secret"
  value       = proxmox_virtual_environment_user_token.ccm.value
  sensitive   = true
}
