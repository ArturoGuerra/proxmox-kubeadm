output "hosts_yaml" {
  description = "Kubespray hosts.yaml inventory — extract with: terraform output -raw hosts_yaml"
  value = templatefile("${path.module}/templates/hosts.yaml.tpl", {
    node_map           = local.node_map
    controlplane_nodes = local.controlplane_nodes
    worker_nodes       = local.worker_nodes
  })
  sensitive = false
}

output "group_vars_all" {
  description = "group_vars/all/all.yml"
  value = templatefile("${path.module}/templates/all.yml.tpl", {
    k8s                          = local.k8s
    ansible_ssh_private_key_file = var.ansible_ssh_private_key_file
  })
  sensitive = false
}

output "group_vars_k8s_cluster" {
  description = "group_vars/k8s_cluster/k8s-cluster.yml"
  value = templatefile("${path.module}/templates/k8s-cluster.yml.tpl", {
    k8s     = local.k8s
    cluster = local.cluster
  })
  sensitive = false
}

output "group_vars_flannel" {
  description = "group_vars/k8s_cluster/k8s-net-flannel.yml"
  value = templatefile("${path.module}/templates/k8s-net-flannel.yml.tpl", {
    k8s = local.k8s
  })
  sensitive = false
}

output "group_vars_containerd" {
  description = "group_vars/all/containerd.yml"
  value       = file("${path.module}/templates/containerd.yml.tpl")
  sensitive   = false
}

output "ccm_cloud_config" {
  description = "Proxmox CCM cloud-config.yaml (sensitive — contains API token)"
  sensitive   = true
  value = templatefile("${path.module}/templates/ccm-config.yaml.tpl", {
    proxmox_endpoint  = local.proxmox.endpoint
    proxmox_insecure  = local.proxmox.insecure
    ccm_token_id      = proxmox_virtual_environment_user_token.ccm.id
    ccm_token_secret  = var.proxmox_ccm_token_secret
    cluster_region    = local.cluster.region
    ccm_network_mode  = local.ccm_cfg.network_mode
    ccm_ipv6_disabled = local.ccm_cfg.ipv6_support_disabled
  })
}

output "node_ips" {
  description = "Map of node name → { ipv4, ipv6 } addresses across all interfaces"
  value = {
    for name, node in local.node_map : name => {
      ipv4 = [for addr in flatten([for iface in node.interfaces : iface.addresses]) : split("/", addr)[0] if !strcontains(addr, ":")]
      ipv6 = [for addr in flatten([for iface in node.interfaces : iface.addresses]) : split("/", addr)[0] if strcontains(addr, ":")]
    }
  }
  sensitive = false
}
