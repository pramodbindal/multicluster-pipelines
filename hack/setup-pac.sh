#!/usr/bin/env bash

set -euo pipefail

# Sets up Pipelines as Code for THIS repository on the hub cluster:
#
#   * a namespace to run the repository's PipelineRuns in
#   * a secret holding the GitHub token and the webhook secret
#   * a Repository CR pointing at this repo's origin remote
#   * optionally, the webhook on the GitHub side (--create-webhook)
#
# Then onboards that namespace for Kueue by handing it to
# onboard-namespace.sh, so the same namespace and a default LocalQueue exist
# on the hub and on every spoke given.
#
# The PipelineRun that gets triggered is ../.tekton/pipelinerun.yaml.

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
# shellcheck source=lib.sh
source "${SCRIPT_DIR}/lib.sh"

usage() {
  cat <<'USAGE'
Usage:
  setup-pac.sh [options] [hub-kubeconfig] [spoke-kubeconfig ...]

  The hub kubeconfig is optional: with no arguments the script falls back to
  $KUBECONFIG, so an already-selected hub context just works. Any further
  arguments are spoke kubeconfigs, used only to mirror the PAC namespace and
  its LocalQueue onto the spokes.

Every option takes a value, as --name value or --name=value.

Options:
  --create-webhook <bool>  true: create the webhook on GitHub via the gh CLI.
                           false: do not touch GitHub, print the payload URL
                           and secret to paste into the repo's webhook
                           settings instead. Default: true.
  --skip-onboard <bool>    true: do not create the namespace/LocalQueue on the
                           clusters, set up PAC only. Default: false.

Environment:
  PAC_NAMESPACE   Namespace for the Repository CR   (default: repo name)
  REPO_URL        Repository URL                    (default: origin remote)
  REPO_NAME       Repository CR name                (default: repo name)
  SECRET_NAME     Secret holding the credentials    (default: github-webhook-config)
  GITHUB_TOKEN    GitHub token                      (default: `gh auth token`)
  WEBHOOK_SECRET  Webhook shared secret             (default: generated)
  WEBHOOK_INSECURE_SSL  1 = skip TLS verification of the payload URL,
                        0 = enforce it                   (default: 1)
  PAC_CONTROLLER_NS  Namespace of the PAC controller route (default: openshift-pipelines)
  LOCAL_QUEUE_NAME, HUB_CLUSTER_QUEUE, SPOKE_CLUSTER_QUEUE  see lib.sh

Examples:
  setup-pac.sh ~/kube/hub ~/kube/spoke1 ~/kube/spoke2
  setup-pac.sh                      # uses $KUBECONFIG, hub only
  setup-pac.sh --create-webhook=false ~/kube/hub ~/kube/spoke1
  setup-pac.sh --skip-onboard true ~/kube/hub
  PAC_NAMESPACE=my-ci setup-pac.sh ~/kube/hub ~/kube/spoke1
USAGE
}

CREATE_WEBHOOK=true
SKIP_ONBOARD=false
POSITIONAL=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)          usage; exit 0 ;;
    --create-webhook)   CREATE_WEBHOOK="$(opt_value "$1" ${2+"$2"})" || exit 1; shift 2 ;;
    --create-webhook=*) CREATE_WEBHOOK="$(opt_value_eq "$1")" || exit 1; shift ;;
    --skip-onboard)     SKIP_ONBOARD="$(opt_value "$1" ${2+"$2"})" || exit 1; shift 2 ;;
    --skip-onboard=*)   SKIP_ONBOARD="$(opt_value_eq "$1")" || exit 1; shift ;;
    --)                 shift; POSITIONAL+=("$@"); break ;;
    -*)                 echo "error: unknown option: $1" >&2; usage >&2; exit 1 ;;
    *)                  POSITIONAL+=("$1"); shift ;;
  esac
done
set -- ${POSITIONAL[@]+"${POSITIONAL[@]}"}

require_bool --create-webhook "${CREATE_WEBHOOK}" || exit 1
require_bool --skip-onboard "${SKIP_ONBOARD}" || exit 1

# First positional is the hub; anything after it is a spoke. With none at all,
# fall back to whatever hub the caller already has selected.
KUBECONFIG_FROM_ENV=false
SPOKE_KUBECONFIGS=()
if [[ $# -ge 1 ]]; then
  HUB_KUBECONFIG=$1
  shift
  SPOKE_KUBECONFIGS=("$@")
elif [[ -n "${KUBECONFIG:-}" ]]; then
  HUB_KUBECONFIG="${KUBECONFIG}"
  KUBECONFIG_FROM_ENV=true
else
  echo "error: no hub kubeconfig given and KUBECONFIG is not set" >&2
  usage >&2
  exit 1
fi

require_oc
require_kubeconfig "${HUB_KUBECONFIG}"
for kubeconfig in ${SPOKE_KUBECONFIGS[@]+"${SPOKE_KUBECONFIGS[@]}"}; do
  require_kubeconfig "${kubeconfig}"
done

oc_hub() { oc --kubeconfig="${HUB_KUBECONFIG}" "$@"; }

# Normalise whatever form the remote is in to https://host/owner/repo, which
# is what Pipelines as Code matches incoming payloads against.
normalise_url() {
  local url=$1
  url="${url%.git}"
  case "${url}" in
    # scp-style: git@host:owner/repo -> strip the user, then turn the first
    # ':' into '/' before adding the scheme, or the scheme's own ':' is hit.
    git@*)    url="${url#git@}"; url="https://${url/://}" ;;
    ssh://*)  url="https://${url#ssh://}"; url="${url/git@/}" ;;
  esac
  printf '%s' "${url}"
}

REPO_URL="${REPO_URL:-$(normalise_url "$(git -C "${REPO_ROOT}" remote get-url origin)")}"
REPO_SLUG="${REPO_URL#https://}"
REPO_SLUG="${REPO_SLUG#*/}"                    # owner/repo
DEFAULT_NAME="${REPO_SLUG##*/}"

PAC_NAMESPACE="${PAC_NAMESPACE:-${DEFAULT_NAME}}"
REPO_NAME="${REPO_NAME:-${DEFAULT_NAME}}"
SECRET_NAME="${SECRET_NAME:-github-webhook-config}"
PAC_CONTROLLER_NS="${PAC_CONTROLLER_NS:-openshift-pipelines}"

echo "Repository : ${REPO_URL}"
echo "Namespace  : ${PAC_NAMESPACE}"
echo "Hub        : $(oc_hub whoami --show-server 2>/dev/null || echo unknown)"
if [[ "${KUBECONFIG_FROM_ENV}" == "true" ]]; then
  echo "Kubeconfig : ${HUB_KUBECONFIG} (from \$KUBECONFIG)"
fi

if ! oc_hub get crd repositories.pipelinesascode.tekton.dev >/dev/null 2>&1; then
  echo "error: Pipelines as Code is not installed on this cluster" >&2
  echo "error: the Repository CRD is missing; enable PAC in TektonConfig first" >&2
  exit 1
fi

# A GitHub App install needs no token. Only fall back to the gh CLI, never
# prompt, so the script stays non-interactive.
if [[ -z "${GITHUB_TOKEN:-}" ]] && command -v gh >/dev/null 2>&1; then
  GITHUB_TOKEN="$(gh auth token 2>/dev/null || true)"
fi
GITHUB_TOKEN="${GITHUB_TOKEN:-}"

WEBHOOK_SECRET="${WEBHOOK_SECRET:-$(openssl rand -hex 20)}"

# GitHub's insecure_ssl: "1" skips TLS verification of the payload URL, "0"
# enforces it. Default 1 because the PAC controller route on a test cluster
# is served by a self-signed cert that GitHub will not trust, so deliveries
# fail outright with verification on. Set 0 once the route has a real cert.
WEBHOOK_INSECURE_SSL="${WEBHOOK_INSECURE_SSL:-1}"

echo
echo "Creating namespace ${PAC_NAMESPACE}"
oc_hub create namespace "${PAC_NAMESPACE}" --dry-run=client -o yaml | oc_hub apply -f -

if [[ -n "${GITHUB_TOKEN}" ]]; then
  echo "Creating Secret/${SECRET_NAME}"
  oc_hub create secret generic "${SECRET_NAME}" \
    -n "${PAC_NAMESPACE}" \
    --from-literal=provider.token="${GITHUB_TOKEN}" \
    --from-literal=webhook.secret="${WEBHOOK_SECRET}" \
    --dry-run=client -o yaml | oc_hub apply -f -

  echo "Creating Repository/${REPO_NAME}"
  oc_hub apply -f - <<EOF
apiVersion: pipelinesascode.tekton.dev/v1alpha1
kind: Repository
metadata:
  name: ${REPO_NAME}
  namespace: ${PAC_NAMESPACE}
spec:
  url: ${REPO_URL}
  git_provider:
    secret:
      name: ${SECRET_NAME}
      key: provider.token
    webhook_secret:
      name: ${SECRET_NAME}
      key: webhook.secret
EOF
else
  # No token: assume a GitHub App install, where PAC authenticates globally
  # and the Repository CR only has to claim the URL.
  echo "note: no GITHUB_TOKEN and no gh login, creating Repository without git_provider"
  echo "note: this only works if PAC is set up as a GitHub App on this cluster"
  echo "Creating Repository/${REPO_NAME}"
  oc_hub apply -f - <<EOF
apiVersion: pipelinesascode.tekton.dev/v1alpha1
kind: Repository
metadata:
  name: ${REPO_NAME}
  namespace: ${PAC_NAMESPACE}
spec:
  url: ${REPO_URL}
EOF
fi

# The webhook has to reach the PAC controller, which is exposed by a route
# the operator creates.
CONTROLLER_HOST="$(oc_hub get route pipelines-as-code-controller \
  -n "${PAC_CONTROLLER_NS}" \
  -o jsonpath='{.spec.host}' 2>/dev/null || true)"

if [[ -z "${CONTROLLER_HOST}" ]]; then
  echo
  echo "warning: could not find route/pipelines-as-code-controller in ${PAC_CONTROLLER_NS}" >&2
  echo "warning: find the controller URL yourself and point the webhook at it" >&2
else
  WEBHOOK_URL="https://${CONTROLLER_HOST}"
fi

if [[ "${CREATE_WEBHOOK}" == "true" ]]; then
  if [[ -z "${CONTROLLER_HOST:-}" ]]; then
    echo "error: cannot create the webhook without the controller URL" >&2
    exit 1
  fi
  if ! command -v gh >/dev/null 2>&1; then
    echo "error: --create-webhook=true needs the gh CLI" >&2
    exit 1
  fi

  echo
  echo "Creating webhook on ${REPO_SLUG} -> ${WEBHOOK_URL}"
  # -f/--raw-field, not -F/--field: -F interprets a leading '@' as "read this
  # file", which would turn a secret or URL starting with '@' into a file
  # read. -f always sends the value as a literal string. (--form-string is a
  # curl flag; gh does not have it.) "active" uses -F so it is sent as a JSON
  # boolean rather than the string "true".
  gh api "repos/${REPO_SLUG}/hooks" \
    --method POST \
    -f "name=web" \
    -F "active=true" \
    -f "events[]=push" \
    -f "events[]=pull_request" \
    -f "config[url]=${WEBHOOK_URL}" \
    -f "config[content_type]=json" \
    -f "config[secret]=${WEBHOOK_SECRET}" \
    -f "config[insecure_ssl]=${WEBHOOK_INSECURE_SSL}" \
    >/dev/null
  echo "Webhook created"
else
  echo
  echo "=============================================================="
  echo " Add this webhook to ${REPO_SLUG} (Settings -> Webhooks)"
  echo "=============================================================="
  echo " Payload URL  : ${WEBHOOK_URL:-<PAC controller route>}"
  echo " Content type : application/json"
  echo " Secret       : ${WEBHOOK_SECRET}"
  echo " SSL verify   : $([[ "${WEBHOOK_INSECURE_SSL}" == "1" ]] && echo "disabled" || echo "enabled")"
  echo " Events       : push, pull_request"
  echo
  echo " Or re-run with --create-webhook=true to have gh do it."
fi

echo
echo "Repository:"
oc_hub get repository -n "${PAC_NAMESPACE}"

# The PAC namespace is just another namespace that needs a default queue on
# every cluster, so hand it to the same script the main setup uses.
if [[ "${SKIP_ONBOARD}" == "true" ]]; then
  echo
  echo "note: --skip-onboard=true given, not creating the Kueue namespace/LocalQueue"
  echo "note: run it yourself with:"
  echo "      hack/onboard-namespace.sh ${PAC_NAMESPACE} <hub-kubeconfig> <spoke-kubeconfig> ..."
else
  echo
  echo "=============================================================="
  echo " ONBOARDING NAMESPACE ${PAC_NAMESPACE} FOR KUEUE"
  echo "=============================================================="
  "${SCRIPT_DIR}/onboard-namespace.sh" "${PAC_NAMESPACE}" \
    "${HUB_KUBECONFIG}" ${SPOKE_KUBECONFIGS[@]+"${SPOKE_KUBECONFIGS[@]}"}
fi

echo
echo "Done. Pushes and pull requests will run .tekton/pipelinerun.yaml in ${PAC_NAMESPACE}."
