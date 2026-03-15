resource "proxmox_virtual_environment_vm" "nodes" {
  for_each = local.node_map

  vm_id         = each.value.vm_id
  name          = each.key
  description   = "Kubernetes ${each.value.role} node managed by Terraform"
  node_name     = each.value.proxmox_node
  tags          = concat([each.value.role, "kubernetes", local.cluster.name], each.value.features)
  scsi_hardware = "virtio-scsi-single"

  cpu {
    cores = each.value.cpu_cores
    type  = "host"
  }

  memory {
    dedicated = each.value.memory_mb
    floating  = each.value.balloon_mb
  }

  # Import the Flatcar image from this node's local download into the VM disk.
  # file_id is in ignore_changes so existing VMs are never re-imported when the
  # image URL is updated in cluster.yaml — only newly created VMs pick up the
  # newer image.
  disk {
    datastore_id = each.value.datastore
    interface    = "scsi0"
    import_from  = proxmox_virtual_environment_download_file.flatcar_image[each.value.proxmox_node].id
    size         = each.value.disk_gb
    iothread     = true
    discard      = "on"
    ssd          = true
  }

  # One virtio NIC per bridge-based interface, in declaration order.
  # Interfaces without a bridge (e.g. SR-IOV VF passthrough) are skipped here —
  # their OS-level networkd config is still injected via Ignition.
  dynamic "network_device" {
    for_each = { for idx, iface in each.value.interfaces : tostring(idx) => iface if try(iface.bridge, null) != null }
    content {
      bridge   = network_device.value.bridge
      model    = "virtio"
      firewall = false
      vlan_id  = try(network_device.value.vlan_id, null)
    }
  }

  # SR-IOV VFs via Proxmox resource mappings (optional per node)
  dynamic "hostpci" {
    for_each = { for idx, v in each.value.hostpci : idx => v }
    content {
      device  = "hostpci${hostpci.key}"
      mapping = hostpci.value.mapping
      pcie    = try(hostpci.value.pcie, true)
      rombar  = try(hostpci.value.rombar, true)
    }
  }

  # Flatcar reads Ignition from the vendor-data slot on the cloud-init CDROM.
  # ip_config blocks are informational only (Proxmox UI display) — actual
  # networking is fully configured by Ignition/networkd.
  initialization {
    datastore_id        = each.value.snippets_datastore
    vendor_data_file_id = proxmox_virtual_environment_file.ignition[each.key].id

    dynamic "ip_config" {
      for_each = { for idx, iface in each.value.interfaces : tostring(idx) => iface if try(iface.bridge, null) != null }
      content {
        dynamic "ipv4" {
          for_each = ip_config.value.dhcp || length([for a in ip_config.value.addresses : a if !strcontains(a, ":")]) > 0 ? [1] : []
          content {
            address = ip_config.value.dhcp ? "dhcp" : [for a in ip_config.value.addresses : a if !strcontains(a, ":")][0]
            gateway = ip_config.value.dhcp ? "" : try([for r in ip_config.value.routes : r.via if !strcontains(r.via, ":")][0], "")
          }
        }
        dynamic "ipv6" {
          for_each = ip_config.value.dhcp || length([for a in ip_config.value.addresses : a if strcontains(a, ":")]) > 0 ? [1] : []
          content {
            address = ip_config.value.dhcp ? "dhcp" : [for a in ip_config.value.addresses : a if strcontains(a, ":")][0]
            gateway = ip_config.value.dhcp ? "" : try([for r in ip_config.value.routes : r.via if strcontains(r.via, ":")][0], "")
          }
        }
      }
    }
  }

  # QEMU agent required for CCM to read node IPs
  agent {
    enabled = true
    trim    = true
    type    = "virtio"
  }

  bios    = "ovmf"
  machine = "q35"

  efi_disk {
    datastore_id = each.value.datastore
    type         = "4m"
  }

  serial_device {
    device = "socket"
  }

  vga {
    type   = "serial0"
    memory = 16
  }

  operating_system {
    type = "l26"
  }

  started  = true
  on_boot  = true
  template = false

  lifecycle {
    # Don't re-import the disk when the downloaded image changes — existing VMs
    # keep their current OS disk; only new VMs use the updated image.
    ignore_changes = [disk[0].import_from]
  }
}
