#!/usr/bin/env bash
# Shared settings and helpers for the e2e scripts.
#
# These run against a real ACM or MCE hub. There is no cluster provisioning
# here: the hub, its managed clusters, OLM and the operator catalog are
# expected to exist already. Run preflight.sh first to check that.
#
# A kind-based variant used to live here. It was removed because it could not
# represent the target environment: it had no GRC add-ons, no redhat-operators
# catalog, and used the community cert-manager package, which hid real defects
# that only appeared on an ACM hub.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CHART="${REPO_ROOT}/charts/cert-manager-addon"

# Hub to test against. Defaults to the current kubectl context.
HUB_CONTEXT="${HUB_CONTEXT:-$(kubectl config current-context 2>/dev/null || true)}"
# Context for the managed cluster the add-on is installed on. On a hub that
# manages itself this is the same context.
SPOKE_CONTEXT="${SPOKE_CONTEXT:-${HUB_CONTEXT}}"
# Name of that cluster's ManagedCluster on the hub.
MANAGED_CLUSTER="${MANAGED_CLUSTER:-local-cluster}"

# Must match the chart templates.
ADDON_NAME="cert-manager-addon"
TEMPLATE_NAME="cert-manager-addon-template"
SUBSCRIPTION_NAME="openshift-cert-manager-operator"
ADC_NAME="cert-manager-addon-config"
ADC_NS="open-cluster-management"
OPERATOR_NS="cert-manager-operator"

# Chart defaults for the AddOnDeploymentConfig variables.
OPERATOR_PACKAGE="${OPERATOR_PACKAGE:-openshift-cert-manager-operator}"
OPERATOR_CHANNEL="${OPERATOR_CHANNEL:-stable-v1}"
CATALOG_SOURCE="${CATALOG_SOURCE:-redhat-operators}"
CATALOG_SOURCE_NS="${CATALOG_SOURCE_NS:-openshift-marketplace}"
EXPECTED_UPGRADE_APPROVAL="${EXPECTED_UPGRADE_APPROVAL:-Automatic}"

TIMEOUT="${TIMEOUT:-600}"

hub() { kubectl --context "${HUB_CONTEXT}" "$@"; }
spoke() { kubectl --context "${SPOKE_CONTEXT}" "$@"; }

log() { printf '\n==> %s\n' "$*"; }
pass() { printf '    PASS: %s\n' "$*"; }
fail() { printf '    FAIL: %s\n' "$*" >&2; exit 1; }

[[ -n "${HUB_CONTEXT}" ]] \
  || fail "no hub: set HUB_CONTEXT, or select a hub with 'kubectl config use-context'"

# render_chart: prints the chart as plain manifests.
render_chart() { helm template "${ADDON_NAME}" "${CHART}"; }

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

# adc_variables <approval>: the five customizedVariables as JSON.
adc_variables() {
  printf '[{"name":"OPERATOR_PACKAGE","value":"%s"},{"name":"CHANNEL","value":"%s"},{"name":"CATALOG_SOURCE","value":"%s"},{"name":"CATALOG_SOURCE_NAMESPACE","value":"%s"},{"name":"UPGRADE_APPROVAL","value":"%s"}]' \
    "${OPERATOR_PACKAGE}" "${OPERATOR_CHANNEL}" "${CATALOG_SOURCE}" "${CATALOG_SOURCE_NS}" "$1"
}

# apply_chart: applies the chart on the hub, unmodified.
apply_chart() { render_chart | hub apply -f -; }

# opt_in <cluster> [addondeploymentconfig]: creates the ManagedClusterAddOn,
# optionally pointing it at another AddOnDeploymentConfig in ADC_NS.
opt_in() {
  local cluster="$1" adc="${2:-}" configs=""
  if [[ -n "${adc}" ]]; then
    configs="{\"group\":\"addon.open-cluster-management.io\",\"resource\":\"addondeploymentconfigs\",\"name\":\"${adc}\",\"namespace\":\"${ADC_NS}\"}"
  fi
  hub apply -f - <<JSON
{"apiVersion":"addon.open-cluster-management.io/v1alpha1","kind":"ManagedClusterAddOn",
 "metadata":{"name":"${ADDON_NAME}","namespace":"${cluster}"},
 "spec":{"configs":[${configs}]}}
JSON
}
