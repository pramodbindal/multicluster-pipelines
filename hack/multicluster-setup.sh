#!/usr/bin/env bash

set -euo pipefail

# Orchestrates a full hub + spokes setup:
#
#   1. hub-setup.sh     catalog, fleet manager, Kueue, config/hub
#   2. spoke-setup.sh   catalog, config/spoke                 (per spoke)
#   3. ACM spoke import if --fleet-manager acm
#   4. setup-pac.sh     Pipelines as Code on the hub, which in turn calls
#                       onboard-namespace.sh for the namespace it just
#                       created, on the hub and on every spoke
#
# Step 4 is last because this script is the only one holding every spoke
# kubeconfig, and setup-pac.sh is the only one that knows the namespace.
#
# Each step is its own script and can be run on its own; this one just runs
# them in the right order against the right clusters.

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
# shellcheck source=lib.sh
source "${SCRIPT_DIR}/lib.sh"

: "${SETUP_PAC:=true}"

usage() {
  cat <<'USAGE'
Usage:
  multicluster-setup.sh [options] <hub-kubeconfig> <spoke1-kubeconfig> [spoke2-kubeconfig ...]

Every option takes a value, as --name value or --name=value.

Options:
  --version <release>      OSP release to install, used as the tag of the
                           catalog index image. Default: nightly.
                           Same as the VERSION environment variable; an
                           explicitly set INDEX_IMAGE still wins.
  --fleet-manager <name>   Fleet manager for the hub. Supported: acm, none
                           (case-insensitive). Default: none.
  --install-osp <bool>     Subscribe the OpenShift Pipelines operator on the
                           hub, from the custom catalog. Default: true.
  --create-webhook <bool>  Passed to setup-pac.sh: create the webhook on
                           GitHub. Default: true (setup-pac.sh's own default).
  --skip-pac <bool>        true: do not run setup-pac.sh. Nothing is onboarded
                           for Kueue either, since PAC drives that.
                           Default: false.

Environment: see lib.sh. Commonly used:
  VERSION             OSP release, same as --version            (default: nightly)
  INDEX_IMAGE, CATALOG_NAME, IDMS_NAME
  KUEUE_ENABLE, KUEUE_ROLE
  ACM_IMPORT_SPOKES, SPOKE_NAME_PREFIX
  SETUP_PAC           run setup-pac.sh at the end        (default: true)
  PAC_NAMESPACE       namespace PAC creates and onboards (default: repo name)
  LOCAL_QUEUE_NAME, HUB_CLUSTER_QUEUE, SPOKE_CLUSTER_QUEUE

To onboard some other namespace, run onboard-namespace.sh directly.

Examples:
  multicluster-setup.sh ~/kube/hub ~/kube/spoke1 ~/kube/spoke2
  multicluster-setup.sh --version 1.20.0 ~/kube/hub ~/kube/spoke1
  multicluster-setup.sh --fleet-manager=acm ~/kube/hub ~/kube/spoke1
  multicluster-setup.sh --skip-pac true ~/kube/hub ~/kube/spoke1
  multicluster-setup.sh --create-webhook=false ~/kube/hub ~/kube/spoke1
USAGE
}

PAC_ARGS=()
POSITIONAL=()
VERSION_ARG=""
CREATE_WEBHOOK=""
SKIP_PAC=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)           usage; exit 0 ;;
    --version)           VERSION_ARG="$(opt_value "$1" ${2+"$2"})" || exit 1; shift 2 ;;
    --version=*)         VERSION_ARG="$(opt_value_eq "$1")" || exit 1; shift ;;
    --install-osp)       INSTALL_OSP="$(opt_value "$1" ${2+"$2"})" || exit 1; shift 2 ;;
    --install-osp=*)     INSTALL_OSP="$(opt_value_eq "$1")" || exit 1; shift ;;
    --create-webhook)    CREATE_WEBHOOK="$(opt_value "$1" ${2+"$2"})" || exit 1; shift 2 ;;
    --create-webhook=*)  CREATE_WEBHOOK="$(opt_value_eq "$1")" || exit 1; shift ;;
    --skip-pac)          SKIP_PAC="$(opt_value "$1" ${2+"$2"})" || exit 1; shift 2 ;;
    --skip-pac=*)        SKIP_PAC="$(opt_value_eq "$1")" || exit 1; shift ;;
    --fleet-manager)     FLEET_MANAGER="$(opt_value "$1" ${2+"$2"})" || exit 1; shift 2 ;;
    --fleet-manager=*)   FLEET_MANAGER="$(opt_value_eq "$1")" || exit 1; shift ;;
    --)                  shift; POSITIONAL+=("$@"); break ;;
    -*)                  echo "error: unknown option: $1" >&2; usage >&2; exit 1 ;;
    *)                   POSITIONAL+=("$1"); shift ;;
  esac
done
set -- ${POSITIONAL[@]+"${POSITIONAL[@]}"}

if [[ -n "${VERSION_ARG}" ]]; then
  set_version "${VERSION_ARG}"
fi

require_bool --install-osp "${INSTALL_OSP}" || exit 1

# Forwarded only when asked for, so setup-pac.sh keeps owning the default.
if [[ -n "${CREATE_WEBHOOK}" ]]; then
  require_bool --create-webhook "${CREATE_WEBHOOK}" || exit 1
  PAC_ARGS+=("--create-webhook=${CREATE_WEBHOOK}")
fi

# --skip-pac is the inverse of SETUP_PAC, so only overwrite the environment's
# value when the flag was actually given.
if [[ -n "${SKIP_PAC}" ]]; then
  require_bool --skip-pac "${SKIP_PAC}" || exit 1
  if [[ "${SKIP_PAC}" == "true" ]]; then
    SETUP_PAC=false
  else
    SETUP_PAC=true
  fi
fi

if [[ $# -lt 2 ]]; then
  usage
  exit 1
fi

HUB_KUBECONFIG=$1
shift
SPOKE_KUBECONFIGS=("$@")

require_oc
require_kubeconfig "${HUB_KUBECONFIG}"
for kubeconfig in "${SPOKE_KUBECONFIGS[@]}"; do
  require_kubeconfig "${kubeconfig}"
done
normalise_fleet_manager

# Built after normalisation, and from the variable rather than in the case arm,
# so the hub gets the same fleet manager whether it came from the flag or from
# the environment.
FLEET_MANAGER_ARGS=(--fleet-manager "${FLEET_MANAGER}")

echo "OSP release   : ${VERSION}"
echo "Index image   : ${INDEX_IMAGE}"
echo "Fleet manager : ${FLEET_MANAGER}"
echo "Hub           : ${HUB_KUBECONFIG}"
echo "Spokes        : ${SPOKE_KUBECONFIGS[*]}"
echo "Install OSP   : ${INSTALL_OSP}"
echo "Setup PAC     : ${SETUP_PAC}"


"${SCRIPT_DIR}/hub-setup.sh" ${FLEET_MANAGER_ARGS[@]+"${FLEET_MANAGER_ARGS[@]}"} \
  "--install-osp=${INSTALL_OSP}" "${HUB_KUBECONFIG}"

# Join the spokes to the hub once every cluster is otherwise configured.
if [[ "${FLEET_MANAGER}" == "acm" ]]; then
  acm_import_spokes "${HUB_KUBECONFIG}" "${SPOKE_KUBECONFIGS[@]}"
fi


SPOKE_INDEX=1
for SPOKE_KUBECONFIG in "${SPOKE_KUBECONFIGS[@]}"; do
  "${SCRIPT_DIR}/spoke-setup.sh" --label "SPOKE-${SPOKE_INDEX}" "${SPOKE_KUBECONFIG}"
  SPOKE_INDEX=$((SPOKE_INDEX + 1))
done

# PAC last: every ClusterQueue it will point a LocalQueue at now exists, and
# the spoke kubeconfigs this script holds are what let setup-pac.sh mirror
# its namespace onto the spokes.
if [[ "${SETUP_PAC}" == "true" ]]; then
  echo
  echo "=============================================================="
  echo " PIPELINES AS CODE"
  echo "=============================================================="
  "${SCRIPT_DIR}/setup-pac.sh" ${PAC_ARGS[@]+"${PAC_ARGS[@]}"} \
    "${HUB_KUBECONFIG}" "${SPOKE_KUBECONFIGS[@]}"
else
  echo
  echo "note: PAC setup is off (--skip-pac true / SETUP_PAC=false)"
  echo "note: no namespace was onboarded for Kueue either; to do it by hand:"
  echo "      hack/onboard-namespace.sh <namespace> <hub-kubeconfig> <spoke-kubeconfig> ..."
fi

echo
echo "Done. Custom OSP ${VERSION} catalog is available on the hub and ${#SPOKE_KUBECONFIGS[@]} spoke cluster(s)."
