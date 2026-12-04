#!/usr/bin/env bash
# Shared settings and helpers for the e2e scripts.
#
# The scripts run against a real OpenShift hub with MCE installed. They
# provision nothing: the hub, its managed clusters, OLM and the redhat-operators
# catalog must already exist. One kubeconfig is enough: by default the hub is
# also the managed cluster (local-cluster).
#
#   HUB_KUBECONFIG       kubeconfig of the OpenShift hub (default: $KUBECONFIG)
#   MANAGED_CLUSTER      ManagedCluster name on the hub (default: local-cluster)
#   MANAGED_KUBECONFIG   kubeconfig of that cluster (default: HUB_KUBECONFIG)
#   INSTALL_METHOD       chart: apply this repository's chart (default)
#                        mce:   enable the cert-manager-addon-preview MCE component

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CHART="${REPO_ROOT}/charts/cert-manager-addon"

HUB_KUBECONFIG="${HUB_KUBECONFIG:-${KUBECONFIG:-${HOME}/.kube/config}}"
MANAGED_CLUSTER="${MANAGED_CLUSTER:-local-cluster}"
MANAGED_KUBECONFIG="${MANAGED_KUBECONFIG:-${HUB_KUBECONFIG}}"
INSTALL_METHOD="${INSTALL_METHOD:-chart}"
MCE_COMPONENT="cert-manager-addon-preview"

# Chart defaults: the AddOnDeploymentConfig variables and resource names.
ADDON_NAME="cert-manager-addon"
TEMPLATE_NAME="cert-manager-addon-template"
ADC_NAME="cert-manager-addon-config"
CLUSTERROLE_NAME="open-cluster-management:cert-manager-addon:agent"
OPERATOR_NS="cert-manager-operator"
OPERATOR_GROUP_NAME="cert-manager-operator"
SUBSCRIPTION_NAME="openshift-cert-manager-operator"
OPERATOR_PACKAGE="openshift-cert-manager-operator"
OPERATOR_CHANNEL="stable-v1"
CATALOG_SOURCE="redhat-operators"
CATALOG_SOURCE_NS="openshift-marketplace"
UPGRADE_APPROVAL="Automatic"

TIMEOUT="${TIMEOUT:-600}"

hub() { kubectl --kubeconfig "${HUB_KUBECONFIG}" "$@"; }
spoke() { kubectl --kubeconfig "${MANAGED_KUBECONFIG}" "$@"; }

log() { printf '\n==> %s\n' "$*"; }
pass() { printf '    PASS: %s\n' "$*"; }
fail() { printf '    FAIL: %s\n' "$*" >&2; exit 1; }

[[ -f "${HUB_KUBECONFIG}" ]] \
  || fail "hub kubeconfig '${HUB_KUBECONFIG}' not found: set HUB_KUBECONFIG"
[[ -f "${MANAGED_KUBECONFIG}" ]] \
  || fail "managed cluster kubeconfig '${MANAGED_KUBECONFIG}' not found: set MANAGED_KUBECONFIG"
[[ "${INSTALL_METHOD}" == chart || "${INSTALL_METHOD}" == mce ]] \
  || fail "INSTALL_METHOD must be 'chart' or 'mce', got '${INSTALL_METHOD}'"

# The MCE namespace: the chart's global.namespace, where the
# AddOnDeploymentConfig lives.
mce_namespace() {
  local ns
  ns="$(hub get multiclusterengine -o jsonpath='{.items[0].spec.targetNamespace}' 2>/dev/null || true)"
  echo "${ns:-multicluster-engine}"
}
MCE_NS="${MCE_NS:-$(mce_namespace)}"

# render_chart: the chart as plain manifests, in the MCE namespace.
render_chart() { helm template "${ADDON_NAME}" "${CHART}" --set global.namespace="${MCE_NS}"; }

# mce_component_enabled: prints the component's enabled flag on the MCE ("" if unset).
mce_component_enabled() {
  hub get multiclusterengine -o json \
    | jq -r --arg c "${MCE_COMPONENT}" '[.items[0].spec.overrides.components[]? | select(.name==$c) | .enabled][0] // ""'
}

set_mce_component() {
  local name
  name="$(hub get multiclusterengine -o jsonpath='{.items[0].metadata.name}')"
  hub patch multiclusterengine "${name}" --type=merge \
    -p "{\"spec\":{\"overrides\":{\"components\":[{\"name\":\"${MCE_COMPONENT}\",\"enabled\":$1}]}}}" >/dev/null
}

# install_addon / remove_addon: what turning the MCE component on and off does.
install_addon() {
  if [[ "${INSTALL_METHOD}" == mce ]]; then
    set_mce_component true
  else
    render_chart | hub apply -f - >/dev/null
  fi
}

remove_addon() {
  if [[ "${INSTALL_METHOD}" == mce ]]; then
    set_mce_component false
  else
    hub delete clustermanagementaddon "${ADDON_NAME}" --ignore-not-found --wait=false >/dev/null
    wait_until "ManagedClusterAddOn removed from ${MANAGED_CLUSTER}" mca_gone
    render_chart | hub delete --ignore-not-found -f - >/dev/null
  fi
}

mca_gone() { ! hub -n "${MANAGED_CLUSTER}" get managedclusteraddon "${ADDON_NAME}" >/dev/null 2>&1; }

# wait_until <description> <command...>
# Retries the command every 5s until it succeeds or TIMEOUT runs out.
wait_until() {
  local desc="$1"; shift
  local deadline=$(( $(date +%s) + TIMEOUT ))
  printf '    waiting: %s ' "${desc}"
  until "$@" >/dev/null 2>&1; do
    if (( $(date +%s) > deadline )); then
      echo
      fail "timed out after ${TIMEOUT}s: ${desc}"
    fi
    printf '.'
    sleep 5
  done
  echo
  pass "${desc}"
}

# equals <expected> <command...>: succeeds when the command prints exactly <expected>.
equals() {
  local expected="$1"; shift
  [[ "$("$@" 2>/dev/null)" == "${expected}" ]]
}

# contains <word> <command...>: succeeds when the command output has <word> as a whole word.
contains() {
  local word="$1"; shift
  "$@" 2>/dev/null | tr ' ' '\n' | grep -qx "${word}"
}
