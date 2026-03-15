# ---------------------------------------------------------------------------
# IPAM abstraction layer
#
# This file owns the local.ipam_allocations interface:
#
#   map("${vm_id}:${iface_name}", object({
#     dhcp      = bool           # true → DHCP mode (networkd: DHCP=yes, IPv6AcceptRA=yes)
#     addresses = list(string)   # CIDR notation, IPv6 first (empty when dhcp = true)
#     routes    = list(object({ to = string, via = string }))  # (empty when dhcp = true)
#   }))
#
# Every interface must reference a pool via `ipam: <pool_name>`.
# Direct addresses/routes on interfaces are not supported.
#
# Pools are declared in cluster.yaml as a list under ipam.pools. Each pool
# has a name, a provider, and provider-specific config. Allocation within
# a pool is sorted by (vm_id, interface_index) for stable, deterministic
# assignment.
#
# cluster.yaml shape:
#   ipam:
#     pools:
#       - name: worker_pool    # referenced by interfaces via `ipam: worker_pool`
#         provider: local
#         local:
#           v4_subnet:  "10.0.0.0/24"
#           v4_gateway: "10.0.0.1"
#           v4_range:   "110:50"   # start_offset:max_count
#           v6_subnet:  "fd00::/64"
#           v6_gateway: "fd00::1"
#           v6_range:   "110:50"   # start_offset:max_count
#
#       - name: storage_dhcp
#         provider: dhcp        # no extra config — interface becomes DHCP/RA
#
# To add a new provider (netbox, phpipam, ...):
#   1. Add a case to _provider_allocations below.
#   2. Add the matching validation precondition.
#   No other files need to change — ipam_allocations is the only public surface.
# ---------------------------------------------------------------------------

locals {
  _ipam_pools = {
    for pool in try(local.cfg.ipam.pools, []) : pool.name => pool
  }

  # For each pool, collect the (node, interface) candidates that reference it,
  # sorted by (vm_id, interface_index) for stable sequential allocation.
  # Each element is "node_name:iface_name".
  _candidates_by_pool = {
    for pool_name in keys(local._ipam_pools) : pool_name => [
      for entry in sort(flatten([
        for n in local.nodes : [
          for idx, iface in try(n.interfaces, []) :
          format("%08d|%02d|%d:%s", n.vm_id, idx, n.vm_id, iface.name)
          if try(iface.ipam, null) == pool_name
        ]
      ])) :
      split("|", entry)[2]
    ]
  }

  # ---------------------------------------------------------------------------
  # Provider: local
  # Sequential dual-stack allocation from a configured CIDR range.
  # v4_range / v6_range format: "start_offset:max_count"
  # ---------------------------------------------------------------------------
  _local_allocations = merge([
    for pool in try(local.cfg.ipam.pools, []) :
    pool.provider != "local" ? {} : {
      for idx, key in local._candidates_by_pool[pool.name] :
      key => {
        dhcp = false
        addresses = [
          "${cidrhost(pool.local.v4_subnet, tonumber(split(":", pool.local.v4_range)[0]) + idx)}/${split("/", pool.local.v4_subnet)[1]}",
          "${cidrhost(pool.local.v6_subnet, tonumber(split(":", pool.local.v6_range)[0]) + idx)}/${split("/", pool.local.v6_subnet)[1]}",
        ]
        routes = [
          { to = "default", via = pool.local.v4_gateway },
          { to = "default", via = pool.local.v6_gateway },
        ]
      }
    }
  ]...)

  # ---------------------------------------------------------------------------
  # Provider: dhcp
  # Interface is configured as DHCP/RA. No pool-specific config required.
  # ---------------------------------------------------------------------------
  _dhcp_allocations = merge([
    for pool in try(local.cfg.ipam.pools, []) :
    pool.provider != "dhcp" ? {} : {
      for key in local._candidates_by_pool[pool.name] : key => {
        dhcp      = true
        addresses = []
        routes    = []
      }
    }
  ]...)

  # ---------------------------------------------------------------------------
  # Provider: (future) netbox
  # ---------------------------------------------------------------------------
  # _netbox_allocations = merge([
  #   for pool in try(local.cfg.ipam.pools, []) :
  #   pool.provider != "netbox" ? {} : { ... }
  # ]...)

  # ---------------------------------------------------------------------------
  # Public interface — merge all provider allocations.
  # locals.tf reads from this single map.
  # ---------------------------------------------------------------------------
  ipam_allocations = merge(
    local._local_allocations,
    local._dhcp_allocations,
    # local._netbox_allocations,
  )
}

# ---------------------------------------------------------------------------
# Pre-flight validation
# ---------------------------------------------------------------------------
resource "terraform_data" "validate_ipam" {
  count = length(try(local.cfg.ipam.pools, [])) > 0 ? 1 : 0

  lifecycle {
    # All pools must use a known provider.
    precondition {
      condition = alltrue([
        for pool in local.cfg.ipam.pools :
        contains(["local", "dhcp"], pool.provider)
      ])
      error_message = "ipam.pools: every pool must have provider set to one of: local, dhcp. To add a provider, implement a branch in terraform/ipam.tf."
    }

    # Local pools must have all required fields.
    precondition {
      condition = alltrue([
        for pool in local.cfg.ipam.pools :
        pool.provider != "local" || (
          try(pool.local.v4_subnet, "") != "" &&
          try(pool.local.v4_gateway, "") != "" &&
          try(pool.local.v4_range, "") != "" &&
          try(pool.local.v6_subnet, "") != "" &&
          try(pool.local.v6_gateway, "") != "" &&
          try(pool.local.v6_range, "") != ""
        )
      ])
      error_message = "ipam.pools: every local pool requires local.v4_subnet, v4_gateway, v4_range, v6_subnet, v6_gateway, v6_range."
    }

    # v4_range and v6_range must be in "start:count" format.
    precondition {
      condition = alltrue([
        for pool in local.cfg.ipam.pools :
        pool.provider != "local" || (
          length(split(":", pool.local.v4_range)) == 2 &&
          length(split(":", pool.local.v6_range)) == 2
        )
      ])
      error_message = "ipam.pools: v4_range and v6_range must be in \"start:count\" format (e.g. \"101:10\")."
    }

    # No pool name may appear more than once.
    precondition {
      condition     = length(local.cfg.ipam.pools) == length(toset([for p in local.cfg.ipam.pools : p.name]))
      error_message = "ipam.pools: pool names must be unique."
    }

    # Each local pool must not exceed its declared max_count.
    precondition {
      condition = alltrue([
        for pool in local.cfg.ipam.pools :
        pool.provider != "local" || (
          length(local._candidates_by_pool[pool.name]) <=
          tonumber(split(":", pool.local.v4_range)[1])
        )
      ])
      error_message = "ipam.pools: candidate count exceeds the declared range max_count (v4_range) for at least one local pool. Increase the count or reduce the number of interfaces using this pool."
    }

    # Each local pool range must fit within its v4 subnet.
    precondition {
      condition = alltrue([
        for pool in local.cfg.ipam.pools :
        pool.provider != "local" || (
          tonumber(split(":", pool.local.v4_range)[0]) + tonumber(split(":", pool.local.v4_range)[1]) <=
          pow(2, 32 - tonumber(split("/", pool.local.v4_subnet)[1])) - 1
        )
      ])
      error_message = "ipam.pools: v4_range start+count exceeds the available host range in v4_subnet for at least one local pool."
    }

    # All interface ipam references must match a declared pool name.
    precondition {
      condition = alltrue(flatten([
        for n in local.nodes : [
          for iface in try(n.interfaces, []) :
          try(iface.ipam, null) == null || contains(keys(local._ipam_pools), iface.ipam)
        ]
      ]))
      error_message = "An interface references an ipam pool name that is not declared in ipam.pools. Check spelling or add the pool."
    }
  }
}
