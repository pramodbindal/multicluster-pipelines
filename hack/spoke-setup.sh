#!/usr/bin/env bash

set -euo pipefail

# Cluster-level setup for a SPOKE cluster:
#
#   * ImageDigestMirrorSet + CatalogSource for the custom OSP release
#   * wait for the Kueue operator and the Kueue CR (does not create them)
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
  spoke-setup.sh [--label <text>] <spoke-kubeconfig>

Every option takes a value, as --name value or --name=value.

Options:
  --label <text>     Banner label for this cluster. Default: SPOKE.
                     multicluster-setup.sh uses it to say SPOKE-2.

Environment: see lib.sh. Commonly used:
  VERSION, INDEX_IMAGE, CATALOG_NAME, IDMS_NAME
  SPOKE_DIR          cluster-scoped manifests  (default: <repo>/config/spoke)
  KUEUE_WAIT         wait for Kueue to be ready       (default: true)
  KUEUE_CR_NAME      Kueue singleton to wait for      (default: cluster)
  KUEUE_WAIT_TIMEOUT seconds to wait                  (default: 900)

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
    --label)   LABEL="$(opt_value "$1" ${2+"$2"})" || exit 1; shift 2 ;;
    --label=*) LABEL="$(opt_value_eq "$1")" || exit 1; shift ;;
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
# config/spoke is ResourceFlavor and ClusterQueue, so the Kueue CRDs have to
# be served first. apply_manifests waits for Kueue itself; it creates
# nothing.
apply_manifests "${SPOKE_KUBECONFIG}" "${SPOKE_DIR}"
