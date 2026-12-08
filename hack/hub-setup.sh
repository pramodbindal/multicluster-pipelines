#!/usr/bin/env bash

set -euo pipefail

# Cluster-level setup for the HUB cluster:
#
#   * ImageDigestMirrorSet + CatalogSource for the custom OSP release
#   * the OSP operator subscribed from that catalog  (--install-osp)
#   * optional fleet manager (ACM operator + MultiClusterHub)
#   * Kueue enabled in TektonConfig, in multi-cluster Hub mode
#   * cluster-scoped manifests from config/hub
#
# Namespaces and LocalQueues are NOT created here. They are namespace-level
# and belong on every cluster, so onboard-namespace.sh owns them.

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
# shellcheck source=lib.sh
source "${SCRIPT_DIR}/lib.sh"

usage() {
  cat <<'USAGE'
Usage:
  hub-setup.sh [--fleet-manager <name>] [--install-osp=<true|false>] <hub-kubeconfig>

Options:
  --fleet-manager <name>     Fleet manager to install. Supported: acm, none
                             (case-insensitive). Default: none.
  --install-osp=<true|false> Subscribe the OpenShift Pipelines operator from
                             the custom catalog. Default: true. The bare
                             flag means true.

Environment: see lib.sh. Commonly used:
  VERSION, INDEX_IMAGE, CATALOG_NAME, IDMS_NAME
  INSTALL_OSP, PIPELINES_CHANNEL, PIPELINES_OPERATOR_NAMESPACE, PIPELINES_TIMEOUT
  KUEUE_ENABLE, KUEUE_ROLE, TEKTONCONFIG_NAME
  ACM_NAMESPACE, ACM_CHANNEL, ACM_MCH_NAME
  HUB_DIR    cluster-scoped manifests  (default: <repo>/config/hub)

Examples:
  hub-setup.sh ~/kube/hub
  hub-setup.sh --fleet-manager acm ~/kube/hub
  hub-setup.sh --install-osp=false ~/kube/hub
USAGE
}

POSITIONAL=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)          usage; exit 0 ;;
    --fleet-manager)
      if [[ $# -lt 2 ]]; then
        echo "error: --fleet-manager requires a value" >&2
        exit 1
      fi
      FLEET_MANAGER=$2; shift 2 ;;
    --fleet-manager=*)  FLEET_MANAGER="${1#*=}"; shift ;;
    --install-osp)      INSTALL_OSP=true; shift ;;
    --install-osp=*)    INSTALL_OSP="${1#*=}"; shift ;;
    --)                 shift; POSITIONAL+=("$@"); break ;;
    -*)                 echo "error: unknown option: $1" >&2; usage >&2; exit 1 ;;
    *)                  POSITIONAL+=("$1"); shift ;;
  esac
done
set -- ${POSITIONAL[@]+"${POSITIONAL[@]}"}

if [[ $# -ne 1 ]]; then
  usage
  exit 1
fi

HUB_KUBECONFIG=$1

case "${INSTALL_OSP}" in
  true|false) ;;
  *)
    echo "error: --install-osp must be true or false, got: ${INSTALL_OSP}" >&2
    exit 1
    ;;
esac

require_oc
require_kubeconfig "${HUB_KUBECONFIG}"
normalise_fleet_manager

banner "${HUB_KUBECONFIG}" "HUB"
setup_operator_catalog "${HUB_KUBECONFIG}"
# Before the fleet manager and Kueue: both need the operator's CRDs.
install_pipelines_operator "${HUB_KUBECONFIG}"
setup_fleet_manager "${HUB_KUBECONFIG}"
enable_kueue "${HUB_KUBECONFIG}"
apply_manifests "${HUB_KUBECONFIG}" "${HUB_DIR}"
