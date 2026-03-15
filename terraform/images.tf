# Download the Flatcar image to each Proxmox node that hosts VMs.
# One resource per unique node (keyed by node name) — "local" storage is
# always node-local in Proxmox, so each node needs its own copy.
#
# Updating flatcar.image_url in cluster.yaml triggers a re-download on the
# next apply.  Existing VMs are unaffected because their disk file_id is
# listed in ignore_changes (see vms.tf).
resource "proxmox_virtual_environment_download_file" "flatcar_image" {
  for_each = local._vm_nodes

  node_name    = each.key
  datastore_id = local.flatcar.image_datastore
  content_type = "import"
  file_name    = "${local.cluster.name}-flatcar-stable.qcow2"
  url          = local.flatcar.image_url
}
