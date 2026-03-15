locals {
  # ---------------------------------------------------------------------------
  # Resolve paths (path.module can't be used in variable defaults)
  # ---------------------------------------------------------------------------
  cluster_config_file = coalesce(var.cluster_config_file, "${path.module}/../cluster.yaml")
  extensions_dir      = coalesce(var.extensions_dir, "${path.module}/../extensions")

  # ---------------------------------------------------------------------------
  # Parse cluster.yaml
  # ---------------------------------------------------------------------------
  cfg = yamldecode(file(local.cluster_config_file))

  cluster = local.cfg.cluster
  proxmox = local.cfg.proxmox
  flatcar = local.cfg.flatcar
  nodes   = local.cfg.nodes
  ccm_cfg = local.cfg.ccm

  # Augment raw kubernetes config with split dual-stack CIDRs so templates
  # can reference k8s.pod_cidr_v6 / k8s.pod_cidr_v4 etc. directly.
  # cluster.yaml stores these as "ipv6,ipv4" comma-separated strings.
  k8s = merge(local.cfg.kubernetes, {
    pod_cidr_v6     = trimspace(split(",", local.cfg.kubernetes.pod_cidr)[0])
    pod_cidr_v4     = trimspace(split(",", local.cfg.kubernetes.pod_cidr)[1])
    service_cidr_v6 = trimspace(split(",", local.cfg.kubernetes.service_cidr)[0])
    service_cidr_v4 = trimspace(split(",", local.cfg.kubernetes.service_cidr)[1])
  })

  # Unique set of Proxmox nodes that host VMs — one image download per node.
  _vm_nodes = toset([for n in local.nodes : n.proxmox_node])

  # ---------------------------------------------------------------------------
  # Load extension fragments from extensions/<feature>.yaml
  # Each file defines systemd_units, storage_files, and storage_links to merge.
  # ---------------------------------------------------------------------------
  extension_files = fileset(local.extensions_dir, "*.yaml")
  extensions = {
    for f in local.extension_files :
    trimsuffix(f, ".yaml") => yamldecode(file("${local.extensions_dir}/${f}"))
  }

  # ---------------------------------------------------------------------------
  # Role → name abbreviation used in generated VM names.
  # ---------------------------------------------------------------------------
  _role_abbrev = {
    controlplane = "cp"
    worker       = "worker"
  }

  # ---------------------------------------------------------------------------
  # Compute a deterministic name for each node from its role, features, and
  # position (by vm_id) among nodes with the same role+feature combination.
  #
  # Pattern: <cluster>-<role_abbrev>[-<feature>...]-<index:02d>
  # Example: terminus-cp-01, terminus-worker-01, terminus-worker-nvidia-01
  # ---------------------------------------------------------------------------
  _node_names = {
    for n in local.nodes : n.vm_id => format(
      "%s-%s-%s-%s%02d",
      local.cluster.name,
      local._role_abbrev[n.role],
      n.size,
      length(try(n.features, [])) > 0 ? "${join("-", sort(try(n.features, [])))}-" : "",
      length([
        for other in local.nodes :
        other if other.role == n.role &&
                 other.size == n.size &&
                 toset(try(other.features, [])) == toset(try(n.features, [])) &&
                 other.vm_id < n.vm_id
      ]) + 1
    )
  }

  # ---------------------------------------------------------------------------
  # Pass 1 — resolve interfaces per node.
  # All addressing comes from IPAM (ipam.tf). Each interface must declare
  # `ipam: <pool_name>`. The allocation key is "<vm_id>:<iface_name>".
  # try() guards against missing ipam field — validations.tf catches that case
  # with a clear error message before Terraform aborts with an index failure.
  # ---------------------------------------------------------------------------
  _resolved_interfaces = {
    for n in local.nodes : local._node_names[n.vm_id] => [
      for iface in try(n.interfaces, []) : merge(iface, {
        dhcp      = try(local.ipam_allocations["${n.vm_id}:${iface.name}"].dhcp, false)
        addresses = try(local.ipam_allocations["${n.vm_id}:${iface.name}"].addresses, [])
        routes    = try(local.ipam_allocations["${n.vm_id}:${iface.name}"].routes, [])
      })
    ]
  }

  # ---------------------------------------------------------------------------
  # Pass 2 — node map keyed by generated name for for_each.
  # All optional fields are normalised here so downstream resources never
  # encounter null/missing attributes.
  # ---------------------------------------------------------------------------
  node_map = {
    for n in local.nodes : local._node_names[n.vm_id] => merge(n, {
      name               = local._node_names[n.vm_id]
      proxmox_node       = n.proxmox_node
      datastore          = n.datastore
      snippets_datastore = n.snippets_datastore
      features           = try(n.features, [])
      hostpci            = try(n.hostpci, [])
      interfaces         = local._resolved_interfaces[local._node_names[n.vm_id]]
      # Compute resources: explicit values override the named size.
      cpu_cores  = try(n.cpu_cores, local.cfg.sizes[n.size].cpu_cores)
      memory_mb  = try(n.memory_mb, local.cfg.sizes[n.size].memory_mb)
      disk_gb    = try(n.disk_gb, local.cfg.sizes[n.size].disk_gb)
      balloon_mb = try(n.balloon_mb, try(local.cfg.sizes[n.size].balloon_mb, try(n.memory_mb, local.cfg.sizes[n.size].memory_mb)))

      # ansible_host: explicit override → first IPv4 from first interface → first IPv6 → generated name.
      ansible_host = coalesce(
        try(n.ansible_host, null),
        try(split("/", [
          for addr in local._resolved_interfaces[local._node_names[n.vm_id]][0].addresses :
          addr if !strcontains(addr, ":")
        ][0])[0], null),
        try(split("/", [
          for addr in local._resolved_interfaces[local._node_names[n.vm_id]][0].addresses :
          addr if strcontains(addr, ":")
        ][0])[0], null),
        local._node_names[n.vm_id],
      )
    })
  }

  # ---------------------------------------------------------------------------
  # Per-node Ignition extension data (units + files + links from active features)
  # ---------------------------------------------------------------------------
  node_extensions = {
    for name, node in local.node_map : name => {
      extra_units = flatten([for feature in node.features : try(local.extensions[feature].systemd_units, [])])
      extra_files = flatten([for feature in node.features : try(local.extensions[feature].storage_files, [])])
      extra_links = flatten([for feature in node.features : try(local.extensions[feature].storage_links, [])])
    }
  }

  # ---------------------------------------------------------------------------
  # Unique roles used across all nodes
  # ---------------------------------------------------------------------------
  roles_used = toset([for n in local.nodes : n.role])

  # ---------------------------------------------------------------------------
  # Kubespray group splits
  # ---------------------------------------------------------------------------
  controlplane_nodes = {
    for name, node in local.node_map : name => node
    if node.role == "controlplane"
  }

  worker_nodes = {
    for name, node in local.node_map : name => node
    if node.role != "controlplane"
  }

  # First control-plane node (sorted for determinism) — Kubespray bootstrap target
  first_cp_name = sort(keys(local.controlplane_nodes))[0]
  first_cp_node = local.controlplane_nodes[local.first_cp_name]

  # API server address: VIP if configured, otherwise first CP's first IPv6 host address
  api_address = try(
    local.k8s.api_vip,
    split("/", [
      for addr in local.first_cp_node.interfaces[0].addresses :
      addr if strcontains(addr, ":")
    ][0])[0]
  )
}
