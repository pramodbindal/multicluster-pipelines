#!/usr/bin/env bash

set -euo pipefail

# Cluster-level setup for a SPOKE cluster:
#
#   * ImageDigestMirrorSet + CatalogSource for the custom OSP release
#   * cluster-scoped manifests from config/spoke (ResourceFlavor,
#     ClusterQueue)
#
# Namespaces and LocalQueues are NOT created here. They are namespace-level
# and belong on every cluster, so onboard-namespace.sh owns them.

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
# shellcheck source=lib.sh
source "${SCRIPT_DIR}/lib.sh"

usage() {
  cat <<'USAGE'
Usage:
  spoke-setup.sh <spoke-kubeconfig>

Environment: see lib.sh. Commonly used:
  VERSION, INDEX_IMAGE, CATALOG_NAME, IDMS_NAME
  SPOKE_DIR  cluster-scoped manifests  (default: <repo>/config/spoke)

Examples:
  spoke-setup.sh ~/kube/spoke1
  VERSION=1.20.0 spoke-setup.sh ~/kube/spoke1
USAGE
}

LABEL="SPOKE"
POSITIONAL=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    # Used by multicluster-setup.sh so the banner can say SPOKE-2, not SPOKE.
    --label)   LABEL=$2; shift 2 ;;
    --)        shift; POSITIONAL+=("$@"); break ;;
    -*)        echo "error: unknown option: $1" >&2; usage >&2; exit 1 ;;
    *)         POSITIONAL+=("$1"); shift ;;
  esac
done
set -- ${POSITIONAL[@]+"${POSITIONAL[@]}"}

if [[ $# -ne 1 ]]; then
  usage
  exit 1
fi

SPOKE_KUBECONFIG=$1

require_oc
require_kubeconfig "${SPOKE_KUBECONFIG}"

banner "${SPOKE_KUBECONFIG}" "${LABEL}"
setup_operator_catalog "${SPOKE_KUBECONFIG}"
apply_manifests "${SPOKE_KUBECONFIG}" "${SPOKE_DIR}"
