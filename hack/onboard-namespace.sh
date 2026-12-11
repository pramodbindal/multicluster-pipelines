#!/usr/bin/env bash

set -euo pipefail

# Namespace-level setup: create a namespace and its default LocalQueue on the
# hub and on every spoke, so a PipelineRun submitted on the hub has a queue to
# land in and a matching namespace to be mirrored into on the spoke.
#
# The ClusterQueue is cluster-level and must already exist. Its name differs
# per side -- the hub's is created by the operator, the spoke's comes from
# config/spoke -- so each gets its own, HUB_CLUSTER_QUEUE and
# SPOKE_CLUSTER_QUEUE.
#
# Idempotent: re-running for the same namespace is a no-op.

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
# shellcheck source=lib.sh
source "${SCRIPT_DIR}/lib.sh"

usage() {
  cat <<'USAGE'
Usage:
  onboard-namespace.sh <namespace> <hub-kubeconfig> [spoke-kubeconfig ...]

Creates, on the hub and on each spoke:
  Namespace/<namespace>
  LocalQueue/<LOCAL_QUEUE_NAME> in that namespace

Environment:
  LOCAL_QUEUE_NAME     LocalQueue name              (default: pipelines-queue)
  HUB_CLUSTER_QUEUE    ClusterQueue on the hub      (default: pipelines-multicluster-kueue)
  SPOKE_CLUSTER_QUEUE  ClusterQueue on each spoke   (default: cluster-queue)

The two ClusterQueue defaults differ on purpose: the hub's is created by the
pipelines operator, the spoke's by config/spoke/20-clusterqueue.yaml.

Examples:
  onboard-namespace.sh sample-multikueue ~/kube/hub ~/kube/spoke1 ~/kube/spoke2
  LOCAL_QUEUE_NAME=my-queue onboard-namespace.sh my-ns ~/kube/hub ~/kube/spoke1
USAGE
}

if [[ ${1:-} == "-h" || ${1:-} == "--help" ]]; then
  usage
  exit 0
fi

if [[ $# -lt 2 ]]; then
  usage
  exit 1
fi

NAMESPACE=$1
shift
HUB_KUBECONFIG=$1
shift
SPOKE_KUBECONFIGS=("$@")

require_oc
require_kubeconfig "${HUB_KUBECONFIG}"
for kubeconfig in ${SPOKE_KUBECONFIGS[@]+"${SPOKE_KUBECONFIGS[@]}"}; do
  require_kubeconfig "${kubeconfig}"
done

echo "Namespace   : ${NAMESPACE}"
echo "LocalQueue  : ${LOCAL_QUEUE_NAME}"
echo "Hub queue   : ${HUB_CLUSTER_QUEUE}"
echo "Spoke queue : ${SPOKE_CLUSTER_QUEUE}"

banner "${HUB_KUBECONFIG}" "HUB"
apply_namespace_queue "${HUB_KUBECONFIG}" "${NAMESPACE}" "${HUB_CLUSTER_QUEUE}"

SPOKE_INDEX=1
for SPOKE_KUBECONFIG in ${SPOKE_KUBECONFIGS[@]+"${SPOKE_KUBECONFIGS[@]}"}; do
  banner "${SPOKE_KUBECONFIG}" "SPOKE-${SPOKE_INDEX}"
  apply_namespace_queue "${SPOKE_KUBECONFIG}" "${NAMESPACE}" "${SPOKE_CLUSTER_QUEUE}"
  SPOKE_INDEX=$((SPOKE_INDEX + 1))
done

if [[ ${#SPOKE_KUBECONFIGS[@]} -eq 0 ]]; then
  echo
  echo "note: no spoke kubeconfigs given, only the hub was onboarded"
  echo "note: run again with the spokes to mirror ${NAMESPACE} onto them:"
  echo "      $(basename "$0") ${NAMESPACE} <hub-kubeconfig> <spoke-kubeconfig> ..."
fi

echo
echo "Done. ${NAMESPACE} is onboarded on the hub and ${#SPOKE_KUBECONFIGS[@]} spoke(s)."
