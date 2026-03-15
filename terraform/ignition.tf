locals {
  # ---------------------------------------------------------------------------
  # Base systemd units — applied to every node
  # ---------------------------------------------------------------------------
  base_units = [
    {
      name     = "qemu-guest-agent.service"
      enabled  = true
      contents = "[Unit]\nDescription=QEMU Guest Agent\nConditionVirtualization=kvm\n\n[Service]\nExecStart=/usr/bin/qemu-ga\nRestart=always\nRestartSec=5s\n\n[Install]\nWantedBy=multi-user.target\n"
    },
    {
      name    = "systemd-networkd.service"
      enabled = true
    },
    {
      name    = "systemd-networkd-wait-online.service"
      enabled = true
    },
  ]

  # ---------------------------------------------------------------------------
  # Per-interface networkd file content.
  # One .network file per interface, numbered 10-, 20-, 30-... for ordering.
  #
  # DNS is placed only on interfaces that have a default route — those are the
  # ones with upstream connectivity. [Link]/MTUBytes is omitted when mtu is
  # not set. Routes use explicit [Route] sections for portability.
  # ---------------------------------------------------------------------------
  _node_networkd_files = {
    for name, node in local.node_map : name => [
      for idx, iface in node.interfaces : {
        path = "/etc/systemd/network/${format("%02d", (idx + 1) * 10)}-${iface.name}.network"
        content = join("\n", flatten([
          ["[Match]", "Name=${iface.name}", ""],
          ["[Network]"],
          # DHCP provider: let the network hand out addresses and routes
          iface.dhcp ? [
            "DHCP=yes",
            "IPv6AcceptRA=yes",
            "",
          ] : flatten([
            # Static provider: explicit addresses, DNS on uplink interfaces, explicit routes
            [for addr in iface.addresses : "Address=${addr}"],
            anytrue([for r in iface.routes : r.to == "default"]) ? [
              "DNS=2606:4700:4700::1111",
              "DNS=1.1.1.1",
            ] : [],
            ["IPv6AcceptRA=no", ""],
            flatten([
              for r in iface.routes : [
                "[Route]",
                "Gateway=${r.via}",
                "Destination=${r.to == "default" ? (strcontains(r.via, ":") ? "::/0" : "0.0.0.0/0") : r.to}",
                "",
              ]
            ]),
          ]),
          # [Link] only when mtu is explicitly set
          try(iface.mtu, null) != null ? ["[Link]", "MTUBytes=${iface.mtu}", ""] : [],
        ]))
      }
    ]
  }

  # ---------------------------------------------------------------------------
  # Per-node Ignition JSON — built via jsonencode() for clean list merging
  # ---------------------------------------------------------------------------
  ignition_configs = {
    for name, node in local.node_map : name => jsonencode({
      ignition = {
        version = "3.4.0"
      }

      passwd = {
        users = [
          {
            name              = "core"
            sshAuthorizedKeys = local.flatcar.ssh_authorized_keys
            groups            = ["sudo", "docker"]
          }
        ]
      }

      storage = {
        files = concat(
          [
            {
              path      = "/etc/hostname"
              mode      = 420
              overwrite = true
              contents  = { source = "data:,${name}" }
            },
            {
              # Guarantee passwordless sudo for the core user so Ansible become
              # doesn't time out waiting for a password prompt.
              path      = "/etc/sudoers.d/core-nopasswd"
              mode      = 288 # 0440 — required permissions for sudoers.d files
              overwrite = true
              contents  = { source = "data:,core%20ALL%3D(ALL%3AALL)%20NOPASSWD%3AALL%0A" }
            },
          ],
          [
            for f in local._node_networkd_files[name] : {
              path      = f.path
              mode      = 420
              overwrite = true
              contents  = { source = "data:;base64,${base64encode(f.content)}" }
            }
          ],
          local.node_extensions[name].extra_files
        )
        links = local.node_extensions[name].extra_links
      }

      systemd = {
        units = concat(
          local.base_units,
          [
            {
              name    = "systemd-timesyncd.service"
              enabled = true
              dropins = [
                {
                  name     = "ntp.conf"
                  contents = "[Time]\nNTP=${join(" ", local.flatcar.ntp_servers)}\n"
                }
              ]
            }
          ],
          local.node_extensions[name].extra_units
        )
      }
    })
  }
}

# Upload each node's Ignition config as a Proxmox snippet
resource "proxmox_virtual_environment_file" "ignition" {
  for_each = local.node_map

  node_name    = each.value.proxmox_node
  datastore_id = each.value.snippets_datastore
  content_type = "snippets"

  source_raw {
    file_name = "${each.key}-ignition.json"
    data      = local.ignition_configs[each.key]
  }
}
