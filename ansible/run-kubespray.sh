#!/usr/bin/env bash
# Run Kubespray via the official container image.
# Extracts Terraform outputs into ansible/inventory/ then launches the container.
#
# Usage:
#   ./run-kubespray.sh                  # deploy cluster
#   ./run-kubespray.sh -t facts         # run with extra ansible-playbook args
#   ./run-kubespray.sh --check          # dry-run

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
INVENTORY_DIR="${SCRIPT_DIR}/inventory"
ARTIFACTS_DIR="${SCRIPT_DIR}/artifacts"
TF_DIR="${REPO_ROOT}/terraform"

# Kubespray container image version — keep in sync with kubernetes.version in cluster.yaml
# Check available tags at: https://quay.io/repository/kubespray/kubespray?tab=tags
KUBESPRAY_VERSION="${KUBESPRAY_VERSION:-v2.30.0}"
CONTAINER_RUNTIME="${CONTAINER_RUNTIME:-$(command -v podman 2>/dev/null || command -v docker)}"

if [[ -z "${CONTAINER_RUNTIME}" ]]; then
  echo "ERROR: podman or docker not found in PATH" >&2
  exit 1
fi

# Refresh Terraform state from current cluster.yaml so outputs reflect any
# config changes made since the last apply (e.g. kube_version, CIDRs).
# This never modifies infrastructure — it only updates computed output values.
echo "==> Refreshing Terraform outputs from cluster.yaml"
terraform -chdir="${TF_DIR}" apply -refresh-only -auto-approve -compact-warnings

echo "==> Extracting Terraform outputs to ${INVENTORY_DIR}/"
mkdir -p \
  "${INVENTORY_DIR}/group_vars/all" \
  "${INVENTORY_DIR}/group_vars/k8s_cluster"

terraform -chdir="${TF_DIR}" output -raw hosts_yaml \
  > "${INVENTORY_DIR}/hosts.yaml"

terraform -chdir="${TF_DIR}" output -raw group_vars_all \
  > "${INVENTORY_DIR}/group_vars/all/all.yml"

terraform -chdir="${TF_DIR}" output -raw group_vars_containerd \
  > "${INVENTORY_DIR}/group_vars/all/containerd.yml"

terraform -chdir="${TF_DIR}" output -raw group_vars_k8s_cluster \
  > "${INVENTORY_DIR}/group_vars/k8s_cluster/k8s-cluster.yml"

terraform -chdir="${TF_DIR}" output -raw group_vars_flannel \
  > "${INVENTORY_DIR}/group_vars/k8s_cluster/k8s-net-flannel.yml"

echo "==> Inventory written to ${INVENTORY_DIR}/"

# artifacts/ is writable so Kubespray can write admin.conf (kubeconfig_localhost: true)
mkdir -p "${ARTIFACTS_DIR}"

echo "==> Running Kubespray ${KUBESPRAY_VERSION} via ${CONTAINER_RUNTIME}"
"${CONTAINER_RUNTIME}" run --rm -it \
  --network host \
  -v "${INVENTORY_DIR}:/kubespray/inventory/cluster:ro,z" \
  -v "${ARTIFACTS_DIR}:/kubespray/inventory/cluster/artifacts:z" \
  -v "${SSH_AUTH_SOCK}:/ssh-agent" \
  -e SSH_AUTH_SOCK=/ssh-agent \
  "quay.io/kubespray/kubespray:${KUBESPRAY_VERSION}" \
  ansible-playbook \
    -i inventory/cluster/hosts.yaml \
    cluster.yml \
    --become \
    "$@"

KUBECONFIG_PATH="${ARTIFACTS_DIR}/admin.conf"
if [[ -f "${KUBECONFIG_PATH}" ]]; then
  echo ""
  echo "==> Kubeconfig written to: ${KUBECONFIG_PATH}"
  echo "    Export with: export KUBECONFIG=${KUBECONFIG_PATH}"
fi
