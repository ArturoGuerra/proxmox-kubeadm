#!/usr/bin/env bash
# Deploy the Proxmox Cloud Controller Manager.
# Reads the CCM cloud-config from Terraform outputs and installs the chart via Helm.
#
# Usage:
#   ./deploy-ccm.sh
#
# Prerequisites:
#   - KUBECONFIG set (or default ~/.kube/config)
#   - helm installed locally
#   - proxmox_ccm_token_secret filled in secrets.auto.tfvars and terraform applied

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TF_DIR="${SCRIPT_DIR}/../../terraform"
VALUES_FILE="${SCRIPT_DIR}/files/ccm-values.yaml"
KUBECONFIG="${KUBECONFIG:-${HOME}/.kube/config}"

echo "==> Creating proxmox-cloud-config secret in kube-system"
terraform -chdir="${TF_DIR}" output -raw ccm_cloud_config \
  | kubectl --kubeconfig="${KUBECONFIG}" create secret generic proxmox-cloud-config \
      --namespace=kube-system \
      --from-file=cloud-config.yaml=/dev/stdin \
      --save-config \
      --dry-run=client -o yaml \
  | kubectl --kubeconfig="${KUBECONFIG}" apply -f -

echo "==> Adding sergelogvinov Helm repo"
helm repo add sergelogvinov https://sergelogvinov.github.io/helm-charts
helm repo update sergelogvinov

echo "==> Deploying proxmox-cloud-controller-manager via Helm"
helm upgrade --install proxmox-ccm sergelogvinov/proxmox-cloud-controller-manager \
  --kubeconfig="${KUBECONFIG}" \
  --namespace=kube-system \
  --values="${VALUES_FILE}" \
  --wait \
  --timeout=5m

echo ""
echo "==> CCM deployed. Verify with:"
echo "    kubectl get pods -n kube-system -l app=proxmox-ccm"
echo "    kubectl get nodes -o custom-columns=NAME:.metadata.name,REGION:.metadata.labels.\"topology\\.kubernetes\\.io/region\""
