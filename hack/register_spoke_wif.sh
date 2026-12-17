#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Usage: ./register_spoke_wif.sh <SPOKE_NAME> [GCP_PROJECT_ID]
# ==============================================================================
SPOKE_NAME="${1:?Usage: $0 <SPOKE_NAME> [GCP_PROJECT_ID]}"
export PROJECT_ID="${2:-pipelines-qe}"

SPOKE_KUBECONFIG="${KUBE_HOME}/spoke"
BUCKET_NAME="tekton-caches"
OCP_PROJECT="tekton-caches"
SPOKE_SA_NAME="pipeline"

POOL_ID="openshift-tekton-pool"
PROVIDER_ID="${SPOKE_NAME}-provider"
K8S_ISSUER_URI="https://kubernetes.default.svc"

WORK_DIR="./wif-${SPOKE_NAME}"
mkdir -p "${WORK_DIR}"
JWKS_FILE="${WORK_DIR}/jwks.json"
CRED_CONFIG="${WORK_DIR}/gcp-wif-config.json"

ATTRIBUTE_MAPPING="google.subject=assertion.sub,attribute.namespace=assertion['kubernetes.io']['namespace']"
ATTRIBUTE_CONDITION="assertion.sub.startsWith('system:serviceaccount:')"
# ==============================================================================

echo "=== Registering Spoke '${SPOKE_NAME}' with Shared Static Audience ==="

# 1. Export the Spoke's real JWKS
echo "[1/5] Exporting JWKS from Spoke (${SPOKE_KUBECONFIG})..."
oc --kubeconfig="${SPOKE_KUBECONFIG}" get --raw /openid/v1/jwks > "${JWKS_FILE}"

PROJECT_NUMBER=$(gcloud projects describe "${PROJECT_ID}" --format="value(projectNumber)")
PROVIDER_FULL_NAME="projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/${POOL_ID}/providers/${PROVIDER_ID}"
PRINCIPAL="principal://iam.googleapis.com/projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/${POOL_ID}/subject/system:serviceaccount:${OCP_PROJECT}:${SPOKE_SA_NAME}"

# Single static audience used by ALL Spokes and your Hub PipelineRun YAML
STATIC_AUDIENCE="https://iam.googleapis.com/projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/${POOL_ID}/providers/openshift-oidc-provider"

# 2. Ensure Pool & Bucket IAM Binding Exist (Idempotent)
echo "[2/5] Ensuring Workload Identity Pool (${POOL_ID}) exists..."
if ! gcloud iam workload-identity-pools describe "${POOL_ID}" \
  --project="${PROJECT_ID}" \
  --location="global" >/dev/null 2>&1; then
  gcloud iam workload-identity-pools create "${POOL_ID}" \
    --project="${PROJECT_ID}" \
    --location="global" \
    --display-name="OpenShift Tekton Pool"
fi

echo "[3/5] Ensuring bucket IAM binding on gs://${BUCKET_NAME}..."
gcloud storage buckets add-iam-policy-binding "gs://${BUCKET_NAME}" \
  --member="${PRINCIPAL}" \
  --role="roles/storage.objectUser" \
  --quiet >/dev/null

# 3. Create or Update this Spoke's OIDC Provider using the STATIC_AUDIENCE
echo "[4/5] Configuring OIDC Provider (${PROVIDER_ID}) with static allowed-audience..."
if ! gcloud iam workload-identity-pools providers describe "${PROVIDER_ID}" \
  --project="${PROJECT_ID}" \
  --location="global" \
  --workload-identity-pool="${POOL_ID}" >/dev/null 2>&1; then
  gcloud iam workload-identity-pools providers create-oidc "${PROVIDER_ID}" \
    --project="${PROJECT_ID}" \
    --location="global" \
    --workload-identity-pool="${POOL_ID}" \
    --display-name="Spoke ${SPOKE_NAME} OIDC Provider" \
    --issuer-uri="${K8S_ISSUER_URI}" \
    --allowed-audiences="${STATIC_AUDIENCE}" \
    --attribute-mapping="${ATTRIBUTE_MAPPING}" \
    --attribute-condition="${ATTRIBUTE_CONDITION}" \
    --jwk-json-path="${JWKS_FILE}"
else
  gcloud iam workload-identity-pools providers update-oidc "${PROVIDER_ID}" \
    --project="${PROJECT_ID}" \
    --location="global" \
    --workload-identity-pool="${POOL_ID}" \
    --display-name="Spoke ${SPOKE_NAME} OIDC Provider" \
    --issuer-uri="${K8S_ISSUER_URI}" \
    --allowed-audiences="${STATIC_AUDIENCE}" \
    --attribute-mapping="${ATTRIBUTE_MAPPING}" \
    --attribute-condition="${ATTRIBUTE_CONDITION}" \
    --jwk-json-path="${JWKS_FILE}" \
    --quiet >/dev/null
fi

# 4. Generate Spoke Credential Config (points to this Spoke's provider, exchanges token with STATIC_AUDIENCE)
echo "[5/5] Applying gcp-wif-config ConfigMap to Spoke namespace '${OCP_PROJECT}'..."
gcloud iam workload-identity-pools create-cred-config \
  "${PROVIDER_FULL_NAME}" \
  --credential-source-file="/var/run/secrets/gcp-wif/token" \
  --credential-source-type="text" \
  --output-file="${CRED_CONFIG}"

oc --kubeconfig="${SPOKE_KUBECONFIG}" create namespace "${OCP_PROJECT}" --dry-run=client -o yaml \
  | oc --kubeconfig="${SPOKE_KUBECONFIG}" apply -f -

oc --kubeconfig="${SPOKE_KUBECONFIG}" create configmap gcp-wif-config \
  --from-file=gcp-wif-config.json="${CRED_CONFIG}" \
  -n "${OCP_PROJECT}" \
  --dry-run=client -o yaml | oc --kubeconfig="${SPOKE_KUBECONFIG}" apply -f -

echo "=================================================================="
echo "Spoke '${SPOKE_NAME}' Registered!"
echo "Your PipelineRun can always use this static audience:"
echo "  ${STATIC_AUDIENCE}"
echo "=================================================================="