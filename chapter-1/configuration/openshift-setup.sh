#!/usr/bin/env bash

set -euo pipefail

if [[ $# -lt 2 ]]; then
  echo "Usage:"
  echo "  $0 <hub-kubeconfig> <spoke1-kubeconfig> [spoke2-kubeconfig ...]"
  exit 1
fi


TEKTON_VERSION=v1.9.2
HUB_KUBECONFIG=$1
shift

export HUB=hub

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
#ROOT="$(dirname "$SCRIPT_DIR")"


echo "Create Hub Secret from $HUB"
kubectl create secret generic "${HUB}" \
  --from-file=kubeconfig="${HUB_KUBECONFIG}" \
  --dry-run=client -o yaml | kubectl apply -f -


echo "Create Spoke Secrets"
SPOKE_INDEX=1
for SPOKE_KUBECONFIG in "$@"; do
  SPOKE_NAME="spoke-${SPOKE_INDEX}"
  echo "Creating secret: ${SPOKE_NAME}"
  kubectl create secret generic "${SPOKE_NAME}" \
    --from-file=kubeconfig="${SPOKE_KUBECONFIG}" \
    --dry-run=client -o yaml | kubectl apply -f -
  SPOKE_INDEX=$((SPOKE_INDEX + 1))
done

echo "Install Tekton Pipelines"
kubectl apply --server-side \
  -f "https://infra.tekton.dev/tekton-releases/pipeline/previous/${TEKTON_VERSION}/release.yaml"
kubectl wait \
  --for=condition=Available deployment \
  --all \
  -n tekton-pipelines \
  --timeout=300s


echo "Apply tasks"
kubectl apply -f "${SCRIPT_DIR}/tasks/"

echo "Apply pipeline"
kubectl apply -f "${SCRIPT_DIR}/pipeline/"

echo "Create PipelineRun"
kubectl create -f "${SCRIPT_DIR}/pipelinerun/pipelinerun.yaml"

echo "Wait for PipelineRun logs"
tkn pr logs -f --last