#!/usr/bin/env bash

set -euo pipefail

# Set up Google Workload Identity Federation for ONE cluster.
#
# Run this for every cluster that runs pipelines: each spoke, and the hub too
# if pipelines execute there. A cluster GCP has never seen cannot federate --
# its tokens are signed by keys GCP holds no copy of.
#
# The GCP-wide parts (API enablement, the Workload Identity Pool, the bucket
# IAM binding) are idempotent and shared by the whole fleet. The per-cluster
# parts (an OIDC provider carrying this cluster's JWKS, and the credential
# config ConfigMap) are created fresh for the named cluster.
#
# The audience is a static constant, identical on every cluster and in every
# GCP project, so one PipelineRun is portable across the fleet.

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
# shellcheck source=lib.sh
source "${SCRIPT_DIR}/lib.sh"

usage() {
  cat <<'USAGE'
Usage:
  setup_wif.sh [options] [kubeconfig]

Sets up Workload Identity Federation for one cluster. Run it once per cluster
that runs pipelines: every spoke, and the hub too if pipelines execute there.

The kubeconfig may be given three ways, in order of precedence:
  --kubeconfig <path>, the positional argument, or $KUBECONFIG.

Every option takes a value, as --name value or --name=value.

Options:
  --kubeconfig <path>    Kubeconfig for the cluster to set up.
  --cluster-name <name>  Name for this cluster, used for the OIDC provider and
                         the local output directory. Default: derived from the
                         kubeconfig -- its file name, or the cluster named by
                         the current context when the file name is generic.
  --project <id>         GCP project. Default: pipelines-qe
  --pool <id>            Workload Identity Pool. Default: openshift-tekton-pool
  --audience <string>    Static audience every PipelineRun requests. Must match
                         the PipelineRun. Default: multicluster-pipelines-wif
  --issuer-uri <uri>     Expected iss claim of the cluster's tokens.
                         Default: https://kubernetes.default.svc
  --subject-mode <mode>  How the sub claim is matched: exact or pattern.
                         exact   - trust only <namespace>:<serviceaccount>
                         pattern - trust any ServiceAccount on this cluster
                         Default: exact
  --bucket <name>        GCS bucket to grant access to. Default: tekton-caches
  --namespace <ns>       OpenShift namespace for the ConfigMap and the subject.
                         Default: tekton-caches
  --service-account <sa> ServiceAccount in that namespace. Default: pipeline

Examples:
  setup_wif.sh ~/kube/hub
  setup_wif.sh --kubeconfig ~/kube/spoke-1
  setup_wif.sh --cluster-name spoke-2 ~/kube/spoke
  setup_wif.sh --project my-gcp-project --subject-mode pattern ~/kube/spoke-3
  KUBECONFIG=~/kube/spoke-1 setup_wif.sh
USAGE
}

# ---------------------------------------------------------------------------
# Defaults. Everything here is settable by flag; nothing reads the environment
# except $KUBECONFIG, which is the standard way a shell names a cluster.
# ---------------------------------------------------------------------------

KUBECONFIG_FLAG=""
CLUSTER_NAME=""
PROJECT_ID="pipelines-qe"
POOL_ID="openshift-tekton-pool"
BUCKET_NAME="tekton-caches"
OCP_NAMESPACE="tekton-caches"
SA_NAME="pipeline"
SUBJECT_MODE="exact"
K8S_ISSUER_URI="https://kubernetes.default.svc"

# The one audience every PipelineRun requests, on every cluster, in every GCP
# project. Deliberately NOT a provider resource name: those embed a project
# number, which would make the PipelineRun unportable the moment two spokes
# federate into different projects. Any string works, as long as it is
# identical here, in every provider's --allowed-audiences, and in the
# PipelineRun's serviceAccountToken.audience.
WIF_AUDIENCE="multicluster-pipelines-wif"

# The hub's provider keeps this conventional name instead of hub-provider.
CANONICAL_PROVIDER_ID="openshift-oidc-provider"

# ---------------------------------------------------------------------------
# Options
# ---------------------------------------------------------------------------

POSITIONAL=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)            usage; exit 0 ;;
    --kubeconfig)         KUBECONFIG_FLAG="$(opt_value "$1" ${2+"$2"})" || exit 1; shift 2 ;;
    --kubeconfig=*)       KUBECONFIG_FLAG="$(opt_value_eq "$1")" || exit 1; shift ;;
    --cluster-name)       CLUSTER_NAME="$(opt_value "$1" ${2+"$2"})" || exit 1; shift 2 ;;
    --cluster-name=*)     CLUSTER_NAME="$(opt_value_eq "$1")" || exit 1; shift ;;
    --project)            PROJECT_ID="$(opt_value "$1" ${2+"$2"})" || exit 1; shift 2 ;;
    --project=*)          PROJECT_ID="$(opt_value_eq "$1")" || exit 1; shift ;;
    --pool)               POOL_ID="$(opt_value "$1" ${2+"$2"})" || exit 1; shift 2 ;;
    --pool=*)             POOL_ID="$(opt_value_eq "$1")" || exit 1; shift ;;
    --audience)           WIF_AUDIENCE="$(opt_value "$1" ${2+"$2"})" || exit 1; shift 2 ;;
    --audience=*)         WIF_AUDIENCE="$(opt_value_eq "$1")" || exit 1; shift ;;
    --issuer-uri)         K8S_ISSUER_URI="$(opt_value "$1" ${2+"$2"})" || exit 1; shift 2 ;;
    --issuer-uri=*)       K8S_ISSUER_URI="$(opt_value_eq "$1")" || exit 1; shift ;;
    --subject-mode)       SUBJECT_MODE="$(opt_value "$1" ${2+"$2"})" || exit 1; shift 2 ;;
    --subject-mode=*)     SUBJECT_MODE="$(opt_value_eq "$1")" || exit 1; shift ;;
    --bucket)             BUCKET_NAME="$(opt_value "$1" ${2+"$2"})" || exit 1; shift 2 ;;
    --bucket=*)           BUCKET_NAME="$(opt_value_eq "$1")" || exit 1; shift ;;
    --namespace)          OCP_NAMESPACE="$(opt_value "$1" ${2+"$2"})" || exit 1; shift 2 ;;
    --namespace=*)        OCP_NAMESPACE="$(opt_value_eq "$1")" || exit 1; shift ;;
    --service-account)    SA_NAME="$(opt_value "$1" ${2+"$2"})" || exit 1; shift 2 ;;
    --service-account=*)  SA_NAME="$(opt_value_eq "$1")" || exit 1; shift ;;
    --)                   shift; POSITIONAL+=("$@"); break ;;
    -*)                   echo "error: unknown option: $1" >&2; usage >&2; exit 1 ;;
    *)                    POSITIONAL+=("$1"); shift ;;
  esac
done
set -- ${POSITIONAL[@]+"${POSITIONAL[@]}"}

if [[ $# -gt 1 ]]; then
  echo "error: expected at most one kubeconfig, got $#" >&2
  usage >&2
  exit 1
fi

# --kubeconfig wins, then the positional argument, then $KUBECONFIG, so that a
# shell already pointed at a cluster needs no argument at all.
if [[ -n "${KUBECONFIG_FLAG}" ]]; then
  if [[ $# -eq 1 ]]; then
    echo "error: kubeconfig given twice: --kubeconfig ${KUBECONFIG_FLAG} and ${1}" >&2
    exit 1
  fi
  KUBECONFIG_PATH="${KUBECONFIG_FLAG}"
elif [[ $# -eq 1 ]]; then
  KUBECONFIG_PATH=$1
else
  KUBECONFIG_PATH="${KUBECONFIG:-}"
  if [[ -z "${KUBECONFIG_PATH}" ]]; then
    echo "error: no kubeconfig given and \$KUBECONFIG is not set" >&2
    echo "       pass --kubeconfig <path>, or a path as the argument." >&2
    exit 1
  fi
  echo "note: using \$KUBECONFIG: ${KUBECONFIG_PATH}" >&2
fi

require_oc
require_kubeconfig "${KUBECONFIG_PATH}"

if ! command -v gcloud >/dev/null 2>&1; then
  echo "error: 'gcloud' not found in PATH" >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# Cluster name
# ---------------------------------------------------------------------------

# Lowercase, and anything a GCP provider ID may not contain becomes a hyphen.
# ${v,,} is bash 4+ and the system bash on macOS is 3.2, hence tr.
sanitise_name() {
  printf '%s' "$1" \
    | tr '[:upper:]' '[:lower:]' \
    | sed -e 's/[^a-z0-9-]/-/g' -e 's/-\{2,\}/-/g' -e 's/^-*//' -e 's/-*$//'
}

# The repo's convention is one kubeconfig per cluster (~/kube/hub,
# ~/kube/spoke-1), so the file name is the name a human would use. When it is
# a generic one, fall back to the cluster the current context points at.
derive_cluster_name() {
  local kubeconfig=$1 name

  # $KUBECONFIG may be a colon-separated list that oc merges; name the cluster
  # after the first file in it.
  kubeconfig="${kubeconfig%%:*}"

  name="$(basename -- "${kubeconfig}")"
  name="${name%.yaml}"
  name="${name%.yml}"
  name="${name%.kubeconfig}"

  case "${name}" in
    config|kubeconfig|"")
      name="$(oc --kubeconfig="${kubeconfig}" config view --minify \
                -o jsonpath='{.contexts[0].context.cluster}' 2>/dev/null || true)"
      ;;
  esac

  sanitise_name "${name}"
}

if [[ -z "${CLUSTER_NAME}" ]]; then
  CLUSTER_NAME="$(derive_cluster_name "${KUBECONFIG_PATH}")"
  DERIVED="true"
else
  CLUSTER_NAME="$(sanitise_name "${CLUSTER_NAME}")"
  DERIVED="false"
fi

if [[ -z "${CLUSTER_NAME}" ]]; then
  echo "error: could not derive a cluster name from ${KUBECONFIG_PATH}" >&2
  echo "       pass --cluster-name <name>" >&2
  exit 1
fi

if [[ ! "${CLUSTER_NAME}" =~ ^[a-z][a-z0-9-]*$ ]]; then
  echo "error: cluster name must start with a letter and contain only" >&2
  echo "       lowercase letters, digits and hyphens, got: ${CLUSTER_NAME}" >&2
  exit 1
fi

# A provider ID is 4-32 characters, starts with a letter, and may not start
# with the reserved "gcp-" prefix.
if [[ "${CLUSTER_NAME}" == "hub" ]]; then
  PROVIDER_ID="${CANONICAL_PROVIDER_ID}"
else
  PROVIDER_ID="${CLUSTER_NAME}-provider"
fi

if [[ ${#PROVIDER_ID} -gt 32 ]]; then
  echo "error: provider ID '${PROVIDER_ID}' is ${#PROVIDER_ID} characters, max 32." >&2
  echo "       pass a shorter --cluster-name (max 23 characters)." >&2
  exit 1
fi

case "${PROVIDER_ID}" in
  gcp-*)
    echo "error: provider ID may not start with the reserved prefix 'gcp-'" >&2
    exit 1
    ;;
esac

# ---------------------------------------------------------------------------
# Subject claim
# ---------------------------------------------------------------------------

# Two supported ways to match the subject claim. CEL has no glob, so the
# pattern form is written with startsWith().
case "${SUBJECT_MODE}" in
  exact)
    ATTRIBUTE_CONDITION="assertion.sub == 'system:serviceaccount:${OCP_NAMESPACE}:${SA_NAME}'"
    ;;
  pattern)
    ATTRIBUTE_CONDITION="assertion.sub.startsWith('system:serviceaccount:')"
    ;;
  *)
    echo "error: --subject-mode must be 'exact' or 'pattern', got: ${SUBJECT_MODE}" >&2
    exit 1
    ;;
esac

ATTRIBUTE_MAPPING="google.subject=assertion.sub"

WORK_DIR="./wif-${CLUSTER_NAME}"
JWKS_FILE="${WORK_DIR}/jwks.json"
CRED_CONFIG="${WORK_DIR}/gcp-wif-config.json"
mkdir -p "${WORK_DIR}"

# ---------------------------------------------------------------------------
# Run
# ---------------------------------------------------------------------------

banner "${KUBECONFIG_PATH}" "WIF :: ${CLUSTER_NAME}"
if [[ "${DERIVED}" == "true" ]]; then
  echo "  cluster name:  ${CLUSTER_NAME}  (derived from kubeconfig)"
else
  echo "  cluster name:  ${CLUSTER_NAME}"
fi
echo "  gcp project:   ${PROJECT_ID}"
echo "  provider:      ${PROVIDER_ID}"
echo "  subject mode:  ${SUBJECT_MODE}"
echo "  audience:      ${WIF_AUDIENCE}"
echo

echo "[1/6] Enabling required GCP APIs on '${PROJECT_ID}'..."
gcloud services enable \
  iam.googleapis.com \
  sts.googleapis.com \
  storage.googleapis.com \
  --project="${PROJECT_ID}"

PROJECT_NUMBER=$(gcloud projects describe "${PROJECT_ID}" --format="value(projectNumber)")
PROVIDER_FULL_NAME="projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/${POOL_ID}/providers/${PROVIDER_ID}"
PRINCIPAL="principal://iam.googleapis.com/projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/${POOL_ID}/subject/system:serviceaccount:${OCP_NAMESPACE}:${SA_NAME}"

# The pool is fleet-wide within a project. Creating it here, rather than in a
# separate bootstrap script, means setting up the first cluster of a new
# project just works.
echo "[2/6] Configuring Workload Identity Pool (${POOL_ID})..."
if ! gcloud iam workload-identity-pools describe "${POOL_ID}" \
  --project="${PROJECT_ID}" \
  --location="global" >/dev/null 2>&1; then
  gcloud iam workload-identity-pools create "${POOL_ID}" \
    --project="${PROJECT_ID}" \
    --location="global" \
    --display-name="OpenShift Tekton Pool"
  echo "      Created Workload Identity Pool."
else
  echo "      Workload Identity Pool already exists."
fi

# The principal is scoped to the POOL, not to a provider, so this one binding
# covers every cluster in this project whose tokens carry this subject.
echo "[3/6] Granting roles/storage.objectUser on gs://${BUCKET_NAME}..."
gcloud storage buckets add-iam-policy-binding "gs://${BUCKET_NAME}" \
  --member="${PRINCIPAL}" \
  --role="roles/storage.objectUser" \
  --quiet >/dev/null

# This cluster's genuine, unmodified public keys. GCP keeps a static copy, so
# re-run this script whenever the cluster's signing keys change.
echo "[4/6] Exporting JWKS from the cluster..."
oc --kubeconfig="${KUBECONFIG_PATH}" get --raw /openid/v1/jwks > "${JWKS_FILE}"

echo "[5/6] Configuring OIDC Provider (${PROVIDER_ID})..."
if ! gcloud iam workload-identity-pools providers describe "${PROVIDER_ID}" \
  --project="${PROJECT_ID}" \
  --location="global" \
  --workload-identity-pool="${POOL_ID}" >/dev/null 2>&1; then
  gcloud iam workload-identity-pools providers create-oidc "${PROVIDER_ID}" \
    --project="${PROJECT_ID}" \
    --location="global" \
    --workload-identity-pool="${POOL_ID}" \
    --display-name="Cluster ${CLUSTER_NAME} OIDC Provider" \
    --issuer-uri="${K8S_ISSUER_URI}" \
    --allowed-audiences="${WIF_AUDIENCE}" \
    --attribute-mapping="${ATTRIBUTE_MAPPING}" \
    --attribute-condition="${ATTRIBUTE_CONDITION}" \
    --jwk-json-path="${JWKS_FILE}"
  echo "      Created OIDC Provider."
else
  gcloud iam workload-identity-pools providers update-oidc "${PROVIDER_ID}" \
    --project="${PROJECT_ID}" \
    --location="global" \
    --workload-identity-pool="${POOL_ID}" \
    --display-name="Cluster ${CLUSTER_NAME} OIDC Provider" \
    --issuer-uri="${K8S_ISSUER_URI}" \
    --allowed-audiences="${WIF_AUDIENCE}" \
    --attribute-mapping="${ATTRIBUTE_MAPPING}" \
    --attribute-condition="${ATTRIBUTE_CONDITION}" \
    --jwk-json-path="${JWKS_FILE}" \
    --quiet >/dev/null
  echo "      Updated OIDC Provider."
fi

# The credential config routes the STS exchange to THIS cluster's provider,
# while the token it reads carries the shared static audience.
echo "[6/6] Applying gcp-wif-config ConfigMap to namespace '${OCP_NAMESPACE}'..."
gcloud iam workload-identity-pools create-cred-config \
  "${PROVIDER_FULL_NAME}" \
  --credential-source-file="/var/run/secrets/gcp-wif/token" \
  --credential-source-type="text" \
  --output-file="${CRED_CONFIG}"

oc --kubeconfig="${KUBECONFIG_PATH}" create namespace "${OCP_NAMESPACE}" \
  --dry-run=client -o yaml \
  | oc --kubeconfig="${KUBECONFIG_PATH}" apply -f -

oc --kubeconfig="${KUBECONFIG_PATH}" create configmap gcp-wif-config \
  --from-file=gcp-wif-config.json="${CRED_CONFIG}" \
  -n "${OCP_NAMESPACE}" \
  --dry-run=client -o yaml \
  | oc --kubeconfig="${KUBECONFIG_PATH}" apply -f -

echo
echo "=================================================================="
echo "Cluster '${CLUSTER_NAME}' set up in ${PROJECT_ID} (${PROJECT_NUMBER})"
echo ""
echo "Static audience for every PipelineRun, on every cluster:"
echo "  ${WIF_AUDIENCE}"
echo "=================================================================="
