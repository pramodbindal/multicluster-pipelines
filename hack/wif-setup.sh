#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Configuration
# ==============================================================================
export PROJECT_ID="${1:-pipelines-qe}"
BUCKET_NAME="tekton-caches"
OCP_PROJECT="tekton-caches"

SPOKE_SA_NAME="pipeline"
POOL_ID="openshift-tekton-pool"
PROVIDER_ID="openshift-oidc-provider"
K8S_ISSUER_URI="https://kubernetes.default.svc"

OUT_DIR="./wif-manifests"
PRIV_KEY="${OUT_DIR}/sa-signer.key"
PUB_KEY="${OUT_DIR}/sa-signer.pub"
JWKS_FILE="${OUT_DIR}/jwks.json"
CRED_CONFIG="${OUT_DIR}/gcp-wif-config.json"

ATTRIBUTE_MAPPING="google.subject=assertion.sub,attribute.namespace=assertion['kubernetes.io']['namespace']"
ATTRIBUTE_CONDITION="assertion.sub == 'system:serviceaccount:${OCP_PROJECT}:${SPOKE_SA_NAME}'"
# ==============================================================================

mkdir -p "${OUT_DIR}"
echo "=== Starting Idempotent WIF Setup for Project: ${PROJECT_ID} ==="

# 1. Generate Shared RSA Keypair & JWKS (Idempotent: reuses existing keypair if present)
echo "[1/6] Configuring shared ServiceAccount signing keypair..."
if [[ ! -f "${PRIV_KEY}" || ! -f "${PUB_KEY}" ]]; then
  openssl genrsa -out "${PRIV_KEY}" 2048
  openssl rsa -in "${PRIV_KEY}" -pubout -out "${PUB_KEY}"
  echo "      Generated new RSA keypair in ${OUT_DIR}/."
else
  echo "      Reusing existing RSA keypair in ${OUT_DIR}/."
fi

# Convert public key to JWKS format using standard openssl (no Python deps)
MODULUS_HEX=$(openssl rsa -pubin -in "${PUB_KEY}" -modulus -noout | cut -d'=' -f2)
MODULUS_B64=$(printf '%s' "${MODULUS_HEX}" | xxd -r -p | base64 | tr -d '\n=' | tr '+/' '-_')
EXPONENT_B64="AQAB" # Standard RSA 65537 (0x010001) exponent in base64url

cat <<EOF > "${JWKS_FILE}"
{
  "keys": [
    {
      "kty": "RSA",
      "alg": "RS256",
      "use": "sig",
      "n": "${MODULUS_B64}",
      "e": "${EXPONENT_B64}"
    }
  ]
}
EOF

# 2. Enable Required GCP APIs
echo "[2/6] Enabling required GCP APIs on '${PROJECT_ID}'..."
gcloud services enable \
  iam.googleapis.com \
  sts.googleapis.com \
  storage.googleapis.com \
  --project="${PROJECT_ID}"

PROJECT_NUMBER=$(gcloud projects describe "${PROJECT_ID}" --format="value(projectNumber)")
PROVIDER_FULL_NAME="projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/${POOL_ID}/providers/${PROVIDER_ID}"
AUDIENCE="https://iam.googleapis.com/${PROVIDER_FULL_NAME}"
PRINCIPAL="principal://iam.googleapis.com/projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/${POOL_ID}/subject/system:serviceaccount:${OCP_PROJECT}:${SPOKE_SA_NAME}"

# 3. Create Workload Identity Pool
echo "[3/6] Configuring Workload Identity Pool (${POOL_ID})..."
if ! gcloud iam workload-identity-pools describe "${POOL_ID}" \
  --project="${PROJECT_ID}" \
  --location="global" >/dev/null 2>&1; then
  gcloud iam workload-identity-pools create "${POOL_ID}" \
    --project="${PROJECT_ID}" \
    --location="global" \
    --display-name="OpenShift Tekton Pool"
  echo "      Created Workload Identity Pool."
else
  echo "      Workload Identity Pool already exists. Skipping creation."
fi

# 4. Create or Update OIDC Provider with Shared JWKS
echo "[4/6] Configuring OIDC Provider (${PROVIDER_ID})..."
if ! gcloud iam workload-identity-pools providers describe "${PROVIDER_ID}" \
  --project="${PROJECT_ID}" \
  --location="global" \
  --workload-identity-pool="${POOL_ID}" >/dev/null 2>&1; then
  gcloud iam workload-identity-pools providers create-oidc "${PROVIDER_ID}" \
    --project="${PROJECT_ID}" \
    --location="global" \
    --workload-identity-pool="${POOL_ID}" \
    --display-name="OpenShift OIDC Provider" \
    --issuer-uri="${K8S_ISSUER_URI}" \
    --allowed-audiences="${AUDIENCE}" \
    --attribute-mapping="${ATTRIBUTE_MAPPING}" \
    --attribute-condition="${ATTRIBUTE_CONDITION}" \
    --jwk-json-path="${JWKS_FILE}"
  echo "      Created OIDC Provider."
else
  gcloud iam workload-identity-pools providers update-oidc "${PROVIDER_ID}" \
    --project="${PROJECT_ID}" \
    --location="global" \
    --workload-identity-pool="${POOL_ID}" \
    --display-name="OpenShift OIDC Provider" \
    --issuer-uri="${K8S_ISSUER_URI}" \
    --allowed-audiences="${AUDIENCE}" \
    --attribute-mapping="${ATTRIBUTE_MAPPING}" \
    --attribute-condition="${ATTRIBUTE_CONDITION}" \
    --jwk-json-path="${JWKS_FILE}" \
    --quiet >/dev/null
  echo "      Updated OIDC Provider."
fi

# 5. Grant Bucket Access Directly to the Federated Principal
echo "[5/6] Granting roles/storage.objectUser on gs://${BUCKET_NAME}..."
gcloud storage buckets add-iam-policy-binding "gs://${BUCKET_NAME}" \
  --member="${PRINCIPAL}" \
  --role="roles/storage.objectUser" \
  --quiet >/dev/null

# 6. Generate Static Manifests to Push from Hub to Every Spoke
echo "[6/6] Generating static manifests in ${OUT_DIR}/..."
gcloud iam workload-identity-pools create-cred-config \
  "${PROVIDER_FULL_NAME}" \
  --credential-source-file="/var/run/secrets/gcp-wif/token" \
  --credential-source-type="text" \
  --output-file="${CRED_CONFIG}"

oc create secret generic bound-sa-token-signing-key \
  -n openshift-kube-apiserver \
  --from-file=service-account.key="${PRIV_KEY}" \
  --from-file=service-account.pub="${PUB_KEY}" \
  --dry-run=client -o yaml > "${OUT_DIR}/spoke-signing-secret.yaml"

oc create configmap gcp-wif-config \
  -n "${OCP_PROJECT}" \
  --from-file=gcp-wif-config.json="${CRED_CONFIG}" \
  --dry-run=client -o yaml > "${OUT_DIR}/gcp-wif-config.yaml"

echo "=================================================================="
echo "Setup Complete for Project: ${PROJECT_ID} (${PROJECT_NUMBER})"
echo ""
echo "Push these two files from your Hub to every ephemeral Spoke:"
echo "  1. ${OUT_DIR}/spoke-signing-secret.yaml"
echo "  2. ${OUT_DIR}/gcp-wif-config.yaml"
echo ""
echo "Audience for your embedded PipelineRun:"
echo "  ${AUDIENCE}"
echo "=================================================================="
