#!/usr/bin/env bash

# Shared helpers for the setup scripts in this directory. Sourced, not run.
#
# Two kinds of setup live here, and keeping them apart is the point:
#
#   cluster-level   once per cluster  -> IDMS, CatalogSource, ACM, the Kueue
#                                        TektonConfig patch, cluster-scoped
#                                        Kueue objects (ResourceFlavor,
#                                        ClusterQueue)
#   namespace-level once per namespace, on EVERY cluster -> Namespace and its
#                                        default LocalQueue
#
# hub-setup.sh and spoke-setup.sh do the first. onboard-namespace.sh does the
# second, which is why a new namespace never needs a new YAML file.

HACK_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
REPO_ROOT="$( cd "${HACK_DIR}/.." && pwd )"

: "${CONFIG_DIR:=${REPO_ROOT}/config}"
: "${HUB_DIR:=${CONFIG_DIR}/hub}"
: "${SPOKE_DIR:=${CONFIG_DIR}/spoke}"

: "${VERSION:=nightly}"
: "${INDEX_IMAGE_REPO:=quay.io/openshift-pipeline/pipelines-index-4.22}"
# Remember whether the caller pinned an index image, so set_version below knows
# not to overwrite it.
if [[ -n "${INDEX_IMAGE:-}" ]]; then
  INDEX_IMAGE_EXPLICIT=true
else
  INDEX_IMAGE_EXPLICIT=false
fi
: "${INDEX_IMAGE:=${INDEX_IMAGE_REPO}:${VERSION}}"
: "${CATALOG_NAME:=custom-operators}"
: "${IDMS_NAME:=pipelines-mirror}"
: "${CATALOG_TIMEOUT:=300}"

: "${FLEET_MANAGER:=none}"

: "${ACM_NAMESPACE:=open-cluster-management}"
: "${ACM_CHANNEL:=}"
: "${ACM_CATALOG:=redhat-operators}"
: "${ACM_PACKAGE:=advanced-cluster-management}"
: "${ACM_MCH_NAME:=multiclusterhub}"
: "${ACM_TIMEOUT:=600}"
: "${ACM_IMPORT_SPOKES:=true}"
: "${ACM_MCH_TIMEOUT:=1200}"
: "${ACM_IMPORT_TIMEOUT:=900}"
: "${SPOKE_NAME_PREFIX:=spoke}"

: "${INSTALL_OSP:=true}"
: "${PIPELINES_PACKAGE:=openshift-pipelines-operator-rh}"
: "${PIPELINES_OPERATOR_NAMESPACE:=openshift-operators}"
: "${PIPELINES_CHANNEL:=}"
: "${PIPELINES_TIMEOUT:=900}"

# The Kueue operator and its singleton Kueue CR are installed by something
# else (the operator catalog, a cluster admin, the MultiKueue plugin). These
# scripts only wait for them.
: "${KUEUE_WAIT:=true}"
: "${KUEUE_NAMESPACE:=openshift-kueue-operator}"
: "${KUEUE_CR_NAME:=cluster}"
: "${KUEUE_WAIT_TIMEOUT:=900}"

: "${KUEUE_ENABLE:=true}"
: "${KUEUE_ROLE:=Hub}"
: "${KUEUE_PLUGIN_DEPLOYMENT:=pipelines-multikueue-plugin-controller}"
: "${KUEUE_PLUGIN_CONTAINER:=controller}"
: "${TEKTONCONFIG_NAME:=config}"
: "${TEKTONCONFIG_TIMEOUT:=600}"

# Namespace-level defaults. The LocalQueue name is the pipelines operator's
# default queue, so PipelineRuns are picked up without an explicit
# kueue.x-k8s.io/queue-name label.
: "${LOCAL_QUEUE_NAME:=pipelines-queue}"
# The hub's ClusterQueue is created by the operator, not by this repo.
: "${HUB_CLUSTER_QUEUE:=pipelines-multicluster-kueue}"
# The spoke's comes from config/spoke/20-clusterqueue.yaml.
: "${SPOKE_CLUSTER_QUEUE:=cluster-queue}"

MARKETPLACE_NS=openshift-marketplace

# ---------------------------------------------------------------------------
# Option parsing
# ---------------------------------------------------------------------------
#
# Every named option in these scripts takes a value, in either form:
#
#   --name value      --name=value
#
# There are no bare flags, not even for booleans: those take true or false, so
# a caller can always override a default in one direction or the other without
# having to remember which way round the flag reads. The two helpers below are
# what the case arms use:
#
#   --name)   NAME="$(opt_value "$1" ${2+"$2"})" || exit 1; shift 2 ;;
#   --name=*) NAME="$(opt_value_eq "$1")" || exit 1; shift ;;
#
# The `|| exit 1` is required: a bare `exit` inside a command substitution only
# ends the substitution's subshell, so the caller has to act on the status.

# Value for the "--name value" form. $2 is passed as ${2+"$2"} so a missing
# value arrives as the empty string instead of tripping set -u.
opt_value() {
  local flag=$1 value=${2:-}

  if [[ -z "${value}" ]]; then
    echo "error: ${flag} requires a value: ${flag} <value> or ${flag}=<value>" >&2
    return 1
  fi

  printf '%s' "${value}"
}

# Value for the "--name=value" form.
opt_value_eq() {
  local arg=$1
  opt_value "${arg%%=*}" "${arg#*=}"
}

# Reject anything but true/false for the boolean options, naming the flag so
# the message is useful whichever form it was given in.
require_bool() {
  local flag=$1 value=$2

  case "${value}" in
    true|false) return 0 ;;
    *)
      echo "error: ${flag} must be true or false, got: ${value}" >&2
      return 1
      ;;
  esac
}

# Set the OSP release after lib.sh has been sourced, i.e. from a command-line
# flag, and re-derive the index image tag from it. An INDEX_IMAGE that the
# caller set explicitly wins and is left alone. VERSION is exported so the
# scripts this one calls pick the same release up.
set_version() {
  VERSION=$1
  export VERSION

  if [[ "${INDEX_IMAGE_EXPLICIT}" == "true" ]]; then
    echo "note: INDEX_IMAGE is set explicitly, keeping ${INDEX_IMAGE} for release ${VERSION}" >&2
    return 0
  fi

  INDEX_IMAGE="${INDEX_IMAGE_REPO}:${VERSION}"
  export INDEX_IMAGE
}

# ---------------------------------------------------------------------------
# Preconditions
# ---------------------------------------------------------------------------

require_oc() {
  if ! command -v oc >/dev/null 2>&1; then
    echo "error: 'oc' not found in PATH" >&2
    exit 1
  fi
}

# KUBECONFIG may be a colon-separated list of files that oc merges, so check
# each entry rather than the whole string as one path.
require_kubeconfig() {
  local kubeconfig=$1 part
  local parts=()

  while IFS= read -r part; do
    [[ -n "${part}" ]] && parts+=("${part}")
  done <<< "${kubeconfig//:/$'\n'}"

  for part in ${parts[@]+"${parts[@]}"}; do
    if [[ ! -r "${part}" ]]; then
      echo "error: kubeconfig not readable: ${part}" >&2
      exit 1
    fi
  done
}

normalise_fleet_manager() {
  # Case-insensitive, so both "acm" and "ACM" work. ${v,,} is bash 4+ and the
  # system bash on macOS is 3.2, hence tr.
  FLEET_MANAGER="$(printf '%s' "${FLEET_MANAGER}" | tr '[:upper:]' '[:lower:]')"
  case "${FLEET_MANAGER}" in
    acm|none|"") ;;
    *)
      echo "error: unsupported fleet manager: ${FLEET_MANAGER} (supported: acm, none)" >&2
      exit 1
      ;;
  esac
}

# Print a banner naming the cluster we are about to touch, so a wrong
# kubeconfig is obvious before anything is applied.
banner() {
  local kubeconfig=$1 role=$2 server
  server="$(oc --kubeconfig="${kubeconfig}" whoami --show-server 2>/dev/null || echo "unknown")"
  echo
  echo "=============================================================="
  echo " ${role} :: ${server}"
  echo "=============================================================="
}

# ---------------------------------------------------------------------------
# Operator catalog
# ---------------------------------------------------------------------------

# Mirror the Red Hat registries at the quay.io location that hosts the custom
# build. Note: applying an ImageDigestMirrorSet triggers a MachineConfig
# rollout, so nodes may reboot and the cluster can be briefly unavailable.
apply_idms() {
  local kubeconfig=$1
  echo "Applying ImageDigestMirrorSet/${IDMS_NAME}"
  oc --kubeconfig="${kubeconfig}" apply -f - <<EOF
apiVersion: config.openshift.io/v1
kind: ImageDigestMirrorSet
metadata:
  name: ${IDMS_NAME}
spec:
  imageDigestMirrors:
    - source: registry.stage.redhat.io/openshift-pipelines
      mirrors:
        - quay.io/openshift-pipeline
    - source: registry.redhat.io/openshift-pipelines
      mirrors:
        - quay.io/openshift-pipeline
EOF
}

apply_catalog_source() {
  local kubeconfig=$1
  echo "Applying CatalogSource/${CATALOG_NAME} (${INDEX_IMAGE})"
  oc --kubeconfig="${kubeconfig}" apply -f - <<EOF
apiVersion: operators.coreos.com/v1alpha1
kind: CatalogSource
metadata:
  name: ${CATALOG_NAME}
  namespace: ${MARKETPLACE_NS}
spec:
  sourceType: grpc
  image: ${INDEX_IMAGE}
  displayName: "Openshift-Pipelines ${VERSION}"
  publisher: Red Hat Local
  updateStrategy:
    registryPoll:
      interval: 30m
EOF
}

# Wait for the catalog pod to report READY. This is best effort: an IDMS
# rollout can keep the catalog pending for a long time, and that is not a
# reason to abort the rest of the setup.
wait_for_catalog_source() {
  local kubeconfig=$1
  local deadline=$((SECONDS + CATALOG_TIMEOUT))
  local state=""

  echo "Waiting up to ${CATALOG_TIMEOUT}s for CatalogSource/${CATALOG_NAME} to be READY"
  while (( SECONDS < deadline )); do
    state="$(oc --kubeconfig="${kubeconfig}" get catalogsource "${CATALOG_NAME}" \
      -n "${MARKETPLACE_NS}" \
      -o jsonpath='{.status.connectionState.lastObservedState}' 2>/dev/null || true)"
    if [[ "${state}" == "READY" ]]; then
      echo "CatalogSource/${CATALOG_NAME} is READY"
      return 0
    fi
    sleep 5
  done

  echo "warning: CatalogSource/${CATALOG_NAME} not READY after ${CATALOG_TIMEOUT}s (last state: ${state:-unknown})" >&2
  echo "warning: if an ImageDigestMirrorSet rollout is in progress, give the nodes time to settle and re-check" >&2
  return 0
}

setup_operator_catalog() {
  local kubeconfig=$1
  apply_idms "${kubeconfig}"
  apply_catalog_source "${kubeconfig}"
  wait_for_catalog_source "${kubeconfig}"
}

# ---------------------------------------------------------------------------
# Manifests
# ---------------------------------------------------------------------------

# oc apply -f <dir> only reads .yaml/.yml/.json, and errors out when a
# directory holds none of them, so check before calling it.
apply_manifests() {
  local kubeconfig=$1 dir=$2

  if [[ ! -d "${dir}" ]]; then
    echo "warning: manifest directory not found, skipping: ${dir}" >&2
    return 0
  fi

  if ! compgen -G "${dir}/*.yaml" >/dev/null && \
     ! compgen -G "${dir}/*.yml" >/dev/null && \
     ! compgen -G "${dir}/*.json" >/dev/null; then
    echo "note: no manifests in ${dir}, nothing to apply"
    return 0
  fi

  echo "Applying manifests from ${dir}"
  wait_for_kueue "${kubeconfig}"
  oc --kubeconfig="${kubeconfig}" apply -f "${dir}"
}

# ---------------------------------------------------------------------------
# Kueue readiness
# ---------------------------------------------------------------------------

# Wait until Kueue is usable on a cluster. Creates nothing: the operator and
# the singleton Kueue CR come from elsewhere, this only blocks until they are
# there. Without it, applying config/spoke races the CRDs and fails with
# "no matches for kind ResourceFlavor".
#
# Three things have to line up, and they appear in this order:
#   1. kueue.operator.openshift.io CRD  -> the operator is installed
#   2. Kueue/<name>                     -> someone asked for a Kueue
#   3. clusterqueues.kueue.x-k8s.io CRD -> the operator has deployed Kueue
#
# Fatal on timeout: the manifests applied straight after cannot work without
# these, and failing here names the actual cause.
wait_for_kueue() {
  local kubeconfig=$1
  local deadline=$((SECONDS + KUEUE_WAIT_TIMEOUT))
  local have_operator=false have_cr=false have_crds=false

  if [[ "${KUEUE_WAIT}" != "true" ]]; then
    echo "note: not waiting for Kueue (KUEUE_WAIT=${KUEUE_WAIT})"
    return 0
  fi

  echo "Waiting up to ${KUEUE_WAIT_TIMEOUT}s for the Kueue operator and Kueue/${KUEUE_CR_NAME}"
  while (( SECONDS < deadline )); do
    have_operator=false; have_cr=false; have_crds=false

    oc --kubeconfig="${kubeconfig}" get crd kueues.kueue.openshift.io >/dev/null 2>&1 && have_operator=true
    if [[ "${have_operator}" == "true" ]]; then
      oc --kubeconfig="${kubeconfig}" get kueue "${KUEUE_CR_NAME}" >/dev/null 2>&1 && have_cr=true
    fi
    oc --kubeconfig="${kubeconfig}" get crd clusterqueues.kueue.x-k8s.io >/dev/null 2>&1 && have_crds=true

    if [[ "${have_operator}" == "true" && "${have_cr}" == "true" && "${have_crds}" == "true" ]]; then
      echo "Kueue is ready (operator installed, Kueue/${KUEUE_CR_NAME} present, CRDs served)"
      return 0
    fi
    sleep 10
  done

  echo "error: Kueue not ready after ${KUEUE_WAIT_TIMEOUT}s" >&2
  echo "error:   kueue operator CRD : ${have_operator}" >&2
  echo "error:   Kueue/${KUEUE_CR_NAME}        : ${have_cr}" >&2
  echo "error:   kueue.x-k8s.io CRDs : ${have_crds}" >&2
  echo "error: these scripts do not create them; install the Kueue operator and" >&2
  echo "error: its Kueue CR on this cluster, or set KUEUE_WAIT=false to skip" >&2
  return 1
}

# ---------------------------------------------------------------------------
# Namespace-level Kueue resources
# ---------------------------------------------------------------------------

# Create a namespace and its default LocalQueue on one cluster. The
# ClusterQueue is NOT created here: it is cluster-level and must already
# exist, which is why the caller passes its name per cluster role.
apply_namespace_queue() {
  local kubeconfig=$1 namespace=$2 cluster_queue=$3

  echo "Creating Namespace/${namespace} and LocalQueue/${LOCAL_QUEUE_NAME} -> ClusterQueue/${cluster_queue}"
  oc --kubeconfig="${kubeconfig}" apply -f - <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: ${namespace}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: LocalQueue
metadata:
  name: ${LOCAL_QUEUE_NAME}
  namespace: ${namespace}
spec:
  clusterQueue: ${cluster_queue}
EOF

  if ! oc --kubeconfig="${kubeconfig}" get clusterqueue "${cluster_queue}" >/dev/null 2>&1; then
    echo "warning: ClusterQueue/${cluster_queue} does not exist on this cluster" >&2
    echo "warning: LocalQueue/${LOCAL_QUEUE_NAME} will stay inactive until it does" >&2
  fi
}

# ---------------------------------------------------------------------------
# OpenShift Pipelines operator
# ---------------------------------------------------------------------------

# Resolve the channel from the packagemanifest that CATALOG_NAME serves.
# Several catalogs can carry the same package, so filter by catalog label
# rather than fetching the package by name and hoping for the right one.
pipelines_resolve_channel() {
  local kubeconfig=$1 channel

  if [[ -n "${PIPELINES_CHANNEL}" ]]; then
    echo "${PIPELINES_CHANNEL}"
    return 0
  fi

  channel="$(oc --kubeconfig="${kubeconfig}" get packagemanifest \
    -n "${MARKETPLACE_NS}" \
    -l "catalog=${CATALOG_NAME}" \
    --field-selector "metadata.name=${PIPELINES_PACKAGE}" \
    -o jsonpath='{.items[0].status.defaultChannel}' 2>/dev/null || true)"

  if [[ -z "${channel}" ]]; then
    echo "error: could not resolve a channel for '${PIPELINES_PACKAGE}' in CatalogSource/${CATALOG_NAME}" >&2
    echo "error: the catalog may still be starting; re-run, or set PIPELINES_CHANNEL explicitly" >&2
    return 1
  fi

  echo "${channel}"
}

# Wait for OLM to finish rolling out the operator. Fatal: everything after
# this (TektonConfig, Kueue, PAC) depends on the operator being up, and
# failing here points at the real cause instead of a confusing later timeout.
pipelines_wait_for_operator() {
  local kubeconfig=$1
  local deadline=$((SECONDS + PIPELINES_TIMEOUT))
  local phase=""

  echo "Waiting up to ${PIPELINES_TIMEOUT}s for the Pipelines operator to be ready"
  while (( SECONDS < deadline )); do
    phase="$(oc --kubeconfig="${kubeconfig}" get csv -n "${PIPELINES_OPERATOR_NAMESPACE}" \
      -o jsonpath="{.items[?(@.spec.displayName=='Red Hat OpenShift Pipelines')].status.phase}" 2>/dev/null || true)"

    if [[ "${phase}" == *Succeeded* ]] && \
       oc --kubeconfig="${kubeconfig}" get crd tektonconfigs.operator.tekton.dev >/dev/null 2>&1; then
      echo "Pipelines operator is ready"
      return 0
    fi
    sleep 10
  done

  echo "error: Pipelines operator not ready after ${PIPELINES_TIMEOUT}s (last CSV phase: ${phase:-unknown})" >&2
  echo "error: check: oc get csv,sub,installplan -n ${PIPELINES_OPERATOR_NAMESPACE}" >&2
  return 1
}

# Subscribe the Pipelines operator from the custom catalog. No OperatorGroup
# is created: openshift-operators ships with a global one, and adding a
# second would break every operator in that namespace.
install_pipelines_operator() {
  local kubeconfig=$1 channel

  if [[ "${INSTALL_OSP}" != "true" ]]; then
    echo "note: Pipelines operator install skipped (INSTALL_OSP=${INSTALL_OSP})"
    return 0
  fi

  channel="$(pipelines_resolve_channel "${kubeconfig}")"

  echo "Subscribing ${PIPELINES_PACKAGE} (channel: ${channel}, source: ${CATALOG_NAME}, namespace: ${PIPELINES_OPERATOR_NAMESPACE})"
  oc --kubeconfig="${kubeconfig}" apply -f - <<EOF
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: ${PIPELINES_PACKAGE}
  namespace: ${PIPELINES_OPERATOR_NAMESPACE}
spec:
  name: ${PIPELINES_PACKAGE}
  channel: ${channel}
  source: ${CATALOG_NAME}
  sourceNamespace: ${MARKETPLACE_NS}
  installPlanApproval: Automatic
EOF

  pipelines_wait_for_operator "${kubeconfig}"
}

# ---------------------------------------------------------------------------
# Kueue enablement (hub)
# ---------------------------------------------------------------------------

# The TektonConfig is created by the OpenShift Pipelines operator, which these
# scripts do not install (they only publish the catalog). So wait for it
# rather than assuming it is already there.
wait_for_tektonconfig() {
  local kubeconfig=$1
  local deadline=$((SECONDS + TEKTONCONFIG_TIMEOUT))

  echo "Waiting up to ${TEKTONCONFIG_TIMEOUT}s for TektonConfig/${TEKTONCONFIG_NAME}"
  while (( SECONDS < deadline )); do
    if oc --kubeconfig="${kubeconfig}" get tektonconfig "${TEKTONCONFIG_NAME}" >/dev/null 2>&1; then
      echo "TektonConfig/${TEKTONCONFIG_NAME} found"
      return 0
    fi
    sleep 10
  done

  echo "error: TektonConfig/${TEKTONCONFIG_NAME} not found after ${TEKTONCONFIG_TIMEOUT}s" >&2
  echo "error: the OpenShift Pipelines operator must be installed before Kueue can be enabled" >&2
  echo "error: these scripts only publish the catalog; subscribe to the operator, or set KUEUE_ENABLE=false" >&2
  return 1
}

# Enable Kueue on the hub and put it in multi-cluster hub mode, with the
# fleet manager taken from the caller's --fleet-manager input.
enable_kueue() {
  local kubeconfig=$1

  if [[ "${KUEUE_ENABLE}" != "true" ]]; then
    echo "note: Kueue enablement skipped (KUEUE_ENABLE=${KUEUE_ENABLE})"
    return 0
  fi

  wait_for_tektonconfig "${kubeconfig}"

  echo "Enabling Kueue on the hub (multi-cluster-role: ${KUEUE_ROLE}, fleet-manager: ${FLEET_MANAGER})"
  echo "MultiKueue plugin controller will subscribe Pipelines from CatalogSource/${CATALOG_NAME}"

  # options.deployments is an overlay the operator merges onto the shipped
  # manifest, keyed by deployment name, so only the fields being changed need
  # to be listed. PIPELINES_OPERATOR_CATALOG is the CatalogSource the plugin
  # controller subscribes the Pipelines operator from on the clusters it
  # manages; it defaults to redhat-operators, which does not carry a custom
  # build, hence pointing it at the catalog these scripts created.
  oc --kubeconfig="${kubeconfig}" patch tektonconfig "${TEKTONCONFIG_NAME}" --type=merge -p "$(cat <<EOF
{
  "spec": {
    "kueue": {
      "disabled": false,
      "multi-cluster-disabled": false,
      "multi-cluster-role": "${KUEUE_ROLE}",
      "fleet-manager": "${FLEET_MANAGER}",
      "options": {
        "deployments": {
          "${KUEUE_PLUGIN_DEPLOYMENT}": {
            "spec": {
              "template": {
                "spec": {
                  "containers": [
                    {
                      "name": "${KUEUE_PLUGIN_CONTAINER}",
                      "env": [
                        {
                          "name": "PIPELINES_OPERATOR_CATALOG",
                          "value": "${CATALOG_NAME}"
                        }
                      ]
                    }
                  ]
                }
              }
            }
          }
        }
      }
    }
  }
}
EOF
)"

  oc --kubeconfig="${kubeconfig}" get tektonconfig "${TEKTONCONFIG_NAME}" \
    -o jsonpath='{"kueue: "}{.spec.kueue}{"\n"}' 2>/dev/null || true
}

# ---------------------------------------------------------------------------
# Fleet manager: Advanced Cluster Management
# ---------------------------------------------------------------------------

# Resolve the channel from the packagemanifest rather than hardcoding a
# release-2.x string that goes stale. ACM_CHANNEL overrides this.
acm_resolve_channel() {
  local kubeconfig=$1 channel

  if [[ -n "${ACM_CHANNEL}" ]]; then
    echo "${ACM_CHANNEL}"
    return 0
  fi

  channel="$(oc --kubeconfig="${kubeconfig}" get packagemanifest "${ACM_PACKAGE}" \
    -n "${MARKETPLACE_NS}" \
    -o jsonpath='{.status.defaultChannel}' 2>/dev/null || true)"

  if [[ -z "${channel}" ]]; then
    echo "error: could not resolve a channel for package '${ACM_PACKAGE}'" >&2
    echo "error: check that the '${ACM_CATALOG}' CatalogSource is available, or set ACM_CHANNEL explicitly" >&2
    return 1
  fi

  echo "${channel}"
}

acm_install_operator() {
  local kubeconfig=$1 channel
  channel="$(acm_resolve_channel "${kubeconfig}")"

  echo "Installing ACM operator (package: ${ACM_PACKAGE}, channel: ${channel}, namespace: ${ACM_NAMESPACE})"
  oc --kubeconfig="${kubeconfig}" apply -f - <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: ${ACM_NAMESPACE}
---
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: ${ACM_NAMESPACE}
  namespace: ${ACM_NAMESPACE}
spec:
  targetNamespaces:
    - ${ACM_NAMESPACE}
---
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: ${ACM_PACKAGE}
  namespace: ${ACM_NAMESPACE}
spec:
  name: ${ACM_PACKAGE}
  channel: ${channel}
  source: ${ACM_CATALOG}
  sourceNamespace: ${MARKETPLACE_NS}
  installPlanApproval: Automatic
EOF
}

# The MultiClusterHub CRD ships with the operator, so it cannot be created
# until OLM has rolled the CSV out. Unlike the catalog wait this one is fatal:
# creating the MultiClusterHub right after would fail anyway.
acm_wait_for_operator() {
  local kubeconfig=$1
  local deadline=$((SECONDS + ACM_TIMEOUT))
  local phase=""

  echo "Waiting up to ${ACM_TIMEOUT}s for the ACM operator to be ready"
  while (( SECONDS < deadline )); do
    phase="$(oc --kubeconfig="${kubeconfig}" get csv -n "${ACM_NAMESPACE}" \
      -l operators.coreos.com/${ACM_PACKAGE}.${ACM_NAMESPACE}= \
      -o jsonpath='{.items[0].status.phase}' 2>/dev/null || true)"

    if [[ "${phase}" == "Succeeded" ]] && \
       oc --kubeconfig="${kubeconfig}" get crd multiclusterhubs.operator.open-cluster-management.io >/dev/null 2>&1; then
      echo "ACM operator is ready"
      return 0
    fi
    sleep 10
  done

  echo "error: ACM operator not ready after ${ACM_TIMEOUT}s (last CSV phase: ${phase:-unknown})" >&2
  return 1
}

acm_create_multiclusterhub() {
  local kubeconfig=$1

  echo "Creating MultiClusterHub/${ACM_MCH_NAME} in ${ACM_NAMESPACE}"
  oc --kubeconfig="${kubeconfig}" apply -f - <<EOF
apiVersion: operator.open-cluster-management.io/v1
kind: MultiClusterHub
metadata:
  name: ${ACM_MCH_NAME}
  namespace: ${ACM_NAMESPACE}
spec: {}
EOF
}

# A MultiClusterHub routinely takes 10-20 minutes to reach Running. Importing
# spokes needs the ManagedCluster CRD that the hub brings up, so when an
# import is coming this wait is fatal; otherwise it only warns.
acm_wait_for_mch() {
  local kubeconfig=$1
  local deadline=$((SECONDS + ACM_MCH_TIMEOUT))
  local phase=""

  echo "Waiting up to ${ACM_MCH_TIMEOUT}s for MultiClusterHub/${ACM_MCH_NAME} to be Running"
  while (( SECONDS < deadline )); do
    phase="$(oc --kubeconfig="${kubeconfig}" get multiclusterhub "${ACM_MCH_NAME}" \
      -n "${ACM_NAMESPACE}" \
      -o jsonpath='{.status.phase}' 2>/dev/null || true)"
    if [[ "${phase}" == "Running" ]]; then
      echo "MultiClusterHub/${ACM_MCH_NAME} is Running"
      return 0
    fi
    sleep 15
  done

  echo "warning: MultiClusterHub/${ACM_MCH_NAME} not Running after ${ACM_MCH_TIMEOUT}s (last phase: ${phase:-unknown})" >&2
  echo "warning: check with: oc get multiclusterhub ${ACM_MCH_NAME} -n ${ACM_NAMESPACE}" >&2
  return 1
}

setup_fleet_manager() {
  local kubeconfig=$1

  case "${FLEET_MANAGER}" in
    acm)
      acm_install_operator "${kubeconfig}"
      acm_wait_for_operator "${kubeconfig}"
      acm_create_multiclusterhub "${kubeconfig}"
      if [[ "${ACM_IMPORT_SPOKES}" == "true" ]]; then
        # Fatal: an import may follow, and it depends on a running hub.
        if ! acm_wait_for_mch "${kubeconfig}"; then
          echo "error: MultiClusterHub is not Running, cannot import spokes" >&2
          echo "error: re-run once it settles, or set ACM_IMPORT_SPOKES=false to skip the import" >&2
          return 1
        fi
      else
        acm_wait_for_mch "${kubeconfig}" || true
      fi
      ;;
    *)
      echo "No fleet manager requested, skipping"
      ;;
  esac
}

# Import one spoke using the auto-import-secret flow: the hub is given the
# spoke's kubeconfig and pushes the klusterlet itself, so nothing has to be
# applied on the spoke by hand.
acm_import_spoke() {
  local hub_kubeconfig=$1 spoke_kubeconfig=$2 cluster_name=$3

  echo "Importing ${cluster_name}"

  oc --kubeconfig="${hub_kubeconfig}" apply -f - <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: ${cluster_name}
---
apiVersion: cluster.open-cluster-management.io/v1
kind: ManagedCluster
metadata:
  name: ${cluster_name}
  labels:
    cloud: auto-detect
    vendor: auto-detect
spec:
  hubAcceptsClient: true
---
apiVersion: agent.open-cluster-management.io/v1
kind: KlusterletAddonConfig
metadata:
  name: ${cluster_name}
  namespace: ${cluster_name}
spec:
  clusterName: ${cluster_name}
  clusterNamespace: ${cluster_name}
  clusterLabels:
    cloud: auto-detect
    vendor: auto-detect
  applicationManager:
    enabled: true
  policyController:
    enabled: true
  searchCollector:
    enabled: true
  certPolicyController:
    enabled: true
EOF

  # Piped through apply so a re-run updates the secret instead of failing.
  oc --kubeconfig="${hub_kubeconfig}" create secret generic auto-import-secret \
    -n "${cluster_name}" \
    --from-file=kubeconfig="${spoke_kubeconfig}" \
    --from-literal=autoImportRetry=5 \
    --dry-run=client -o yaml | oc --kubeconfig="${hub_kubeconfig}" apply -f -
}

acm_wait_for_managed_cluster() {
  local hub_kubeconfig=$1 cluster_name=$2
  local deadline=$((SECONDS + ACM_IMPORT_TIMEOUT))
  local available=""

  echo "Waiting up to ${ACM_IMPORT_TIMEOUT}s for ${cluster_name} to become available"
  while (( SECONDS < deadline )); do
    available="$(oc --kubeconfig="${hub_kubeconfig}" get managedcluster "${cluster_name}" \
      -o jsonpath='{.status.conditions[?(@.type=="ManagedClusterConditionAvailable")].status}' 2>/dev/null || true)"
    if [[ "${available}" == "True" ]]; then
      echo "${cluster_name} is available"
      return 0
    fi
    sleep 15
  done

  echo "warning: ${cluster_name} not available after ${ACM_IMPORT_TIMEOUT}s (last status: ${available:-unknown})" >&2
  echo "warning: check with: oc get managedcluster ${cluster_name}" >&2
  return 0
}

acm_import_spokes() {
  local hub_kubeconfig=$1
  shift
  local spokes=("$@")

  if [[ "${ACM_IMPORT_SPOKES}" != "true" ]]; then
    echo "note: spoke import disabled (ACM_IMPORT_SPOKES=${ACM_IMPORT_SPOKES})"
    return 0
  fi

  if ! oc --kubeconfig="${hub_kubeconfig}" get crd managedclusters.cluster.open-cluster-management.io >/dev/null 2>&1; then
    echo "error: ManagedCluster CRD not present on the hub, cannot import spokes" >&2
    return 1
  fi

  echo
  echo "=============================================================="
  echo " IMPORTING ${#spokes[@]} SPOKE(S) INTO THE ACM HUB"
  echo "=============================================================="

  local index=1 cluster_name
  for spoke_kubeconfig in "${spokes[@]}"; do
    cluster_name="${SPOKE_NAME_PREFIX}-${index}"
    acm_import_spoke "${hub_kubeconfig}" "${spoke_kubeconfig}" "${cluster_name}"
    acm_wait_for_managed_cluster "${hub_kubeconfig}" "${cluster_name}"
    index=$((index + 1))
  done

  echo
  echo "Managed clusters:"
  oc --kubeconfig="${hub_kubeconfig}" get managedcluster || true
}
