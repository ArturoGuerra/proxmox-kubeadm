# proxmox-kubeadm

Deploys a dual-stack Kubernetes cluster on Proxmox using Terraform (VM provisioning + Ignition) and Kubespray (cluster bootstrap). Everything is driven from `cluster.yaml`.

## Prerequisites

- Terraform >= 1.9
- Podman or Docker (Kubespray container)
- Helm (CCM post-install only)
- SSH agent running with a key that can reach Proxmox nodes over SSH
- A Proxmox API token with sufficient privileges to create VMs and manage storage
- The `local` Proxmox storage must have the **Import** content type enabled:
  Datacenter → Storage → local → Edit → Content → check `Import`

## Project layout

```
cluster.yaml                    # single source of truth
extensions/                     # per-feature Ignition fragments (e.g. nvidia.yaml)
terraform/
  secrets.auto.tfvars.example   # copy → secrets.auto.tfvars, fill in credentials
  *.tf                          # providers, locals, IPAM, VMs, Ignition, RBAC, outputs
  templates/                    # Kubespray inventory templates
ansible/
  run-kubespray.sh              # extracts tf outputs → inventory, runs Kubespray
  post-install/deploy-ccm.sh    # deploys Proxmox CCM via kubectl + Helm
```

## Step 1 — Configure cluster.yaml

Edit `cluster.yaml` for your environment:

- `cluster.name` / `cluster.region` — cluster identity and CCM region label
- `proxmox.endpoint` — your Proxmox API URL
- `kubernetes.version` — Kubernetes version (match with Kubespray version in `run-kubespray.sh`)
- `flatcar.image_url` — Flatcar stable release image URL (find latest at https://stable.release.flatcar-linux.net/amd64-usr/)
- `flatcar.ssh_authorized_keys` — SSH public key(s) for the `core` user
- `nodes` — VM placement, sizing, and network pools
- `ipam.pools` — IP ranges for each node group

## Step 2 — Fill in credentials

```bash
cp terraform/secrets.auto.tfvars.example terraform/secrets.auto.tfvars
```

Edit `terraform/secrets.auto.tfvars`:

```hcl
proxmox_endpoint     = "https://pve.example.com:8006"
proxmox_api_token    = "root@pam!terraform=<token-secret>"
proxmox_insecure     = true   # set false if using a valid TLS cert
proxmox_ssh_username = "root"

ansible_ssh_private_key_file = "~/.ssh/id_ed25519"
```

The Proxmox API token needs at least: `Datastore.AllocateSpace`, `Datastore.AllocateTemplate`, `Datastore.Audit`, `VM.Allocate`, `VM.Config.*`, `VM.PowerMgmt`, `Sys.Audit`, `User.Modify` (for RBAC resources).

## Step 3 — Provision VMs

```bash
cd terraform
terraform init
terraform apply
```

This will:
1. Download the Flatcar image to each Proxmox node that hosts VMs
2. Upload per-node Ignition configs as Proxmox snippets
3. Create all VMs (Flatcar boots and configures itself on first start)
4. Create the Proxmox CCM user, role, and API token

## Step 4 — Add the CCM token secret

The CCM token is generated during apply. Copy it into `secrets.auto.tfvars` and re-apply:

```bash
terraform output -raw ccm_token_secret
# paste the value into secrets.auto.tfvars as proxmox_ccm_token_secret = "<value>"

terraform apply   # only the ccm_cloud_config output changes
```

## Step 5 — Bootstrap Kubernetes

Wait for all VMs to finish their first boot (Ignition runs once, then the VM is ready for SSH), then run Kubespray:

```bash
cd ../ansible
./run-kubespray.sh
```

The script extracts Terraform outputs into `ansible/inventory/` and runs the Kubespray container. Extra `ansible-playbook` flags can be passed through:

```bash
./run-kubespray.sh --limit mycluster-cp-small-01   # target a single node
./run-kubespray.sh -t facts                        # run a specific tag
```

The Kubespray version is set in `run-kubespray.sh` — keep it in sync with `kubernetes.version` in `cluster.yaml`. Check available tags at https://quay.io/repository/kubespray/kubespray?tab=tags.

On success, the kubeconfig is written to `ansible/artifacts/admin.conf`.

```bash
export KUBECONFIG=$(pwd)/ansible/artifacts/admin.conf
kubectl get nodes -o wide
```

## Step 6 — Deploy the Proxmox CCM

```bash
export KUBECONFIG=$(pwd)/ansible/artifacts/admin.conf
./ansible/post-install/deploy-ccm.sh
```

This:
1. Reads the CCM cloud-config from `terraform output -raw ccm_cloud_config`
2. Creates a `proxmox-cloud-config` secret in `kube-system` via `kubectl`
3. Installs `sergelogvinov/proxmox-cloud-controller-manager` via Helm

Verify:

```bash
kubectl get pods -n kube-system -l app=proxmox-ccm
kubectl get nodes -o custom-columns=NAME:.metadata.name,REGION:.metadata.labels."topology\.kubernetes\.io/region"
```

The `node.cloudprovider.kubernetes.io/uninitialized` taint should be removed from all nodes once the CCM is running.

## Adding nodes

1. Add an entry under `nodes:` in `cluster.yaml` (assign a unique `vm_id` and set `ipam:` on each interface)
2. `terraform apply` — creates the new VM and uploads its Ignition config
3. `./run-kubespray.sh --limit <new-node-name> -t node` — joins the node to the cluster

## Updating the Flatcar image

Change `flatcar.image_url` in `cluster.yaml` and run `terraform apply`. The image is re-downloaded on each Proxmox node; **existing VMs are not affected** (their disk is protected by `ignore_changes`). Only newly created VMs will use the updated image.

## Node features (extensions)

Nodes can carry `features:` that inject extra Ignition config at provision time and are applied as Proxmox tags. Each feature maps to a file in `extensions/<feature>.yaml` defining `systemd_units`, `storage_files`, and `storage_links` to merge into the node's Ignition config.

Example — GPU node with Nvidia sysext (name is auto-generated as `mycluster-worker-large-nvidia-01`):

```yaml
nodes:
  - vm_id: 112
    role: worker
    size: large
    features: [nvidia]
    hostpci:
      - mapping: "nvidia-gpu"
        pcie: true
```

Proxmox resource mappings for `hostpci` must be pre-configured in the Proxmox UI under Datacenter → Resource Mappings → PCI.
