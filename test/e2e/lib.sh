#!/usr/bin/env bash
# Shared settings and helpers for the e2e scripts.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CHART="${REPO_ROOT}/charts/cert-manager-addon"

KIND_CLUSTER="${KIND_CLUSTER:-cert-manager-addon-e2e}"
# One kind cluster is both the hub and the managed cluster.
HUB_CONTEXT="${HUB_CONTEXT:-kind-${KIND_CLUSTER}}"
SPOKE_CONTEXT="${SPOKE_CONTEXT:-${HUB_CONTEXT}}"
MANAGED_CLUSTER="${MANAGED_CLUSTER:-cluster1}"

# Must match the chart templates.
ADDON_NAME="cert-manager-addon"
TEMPLATE_NAME="cert-manager-addon-template"
PLACEMENT_NAME="cert-manager-placement"
PLACEMENT_NS="open-cluster-management"
POLICY_NAME="openshift-cert-manager-operator"
POLICY_NS="open-cluster-management-policies"
OPERATOR_NS="cert-manager-operator"
# Default value of the UPGRADE_APPROVAL customizedVariable in the chart's
# AddOnDeploymentConfig; the OperatorPolicy enum accepts only Automatic or None.
EXPECTED_UPGRADE_APPROVAL="${EXPECTED_UPGRADE_APPROVAL:-Automatic}"

# kind has no redhat-operators catalog, so by default the OperatorPolicy is
# pointed at the community cert-manager package. Set to false on OpenShift.
USE_COMMUNITY_OPERATOR="${USE_COMMUNITY_OPERATOR:-true}"
COMMUNITY_PACKAGE="${COMMUNITY_PACKAGE:-cert-manager}"
COMMUNITY_CHANNEL="${COMMUNITY_CHANNEL:-stable}"
COMMUNITY_SOURCE="${COMMUNITY_SOURCE:-operatorhubio-catalog}"
COMMUNITY_SOURCE_NS="${COMMUNITY_SOURCE_NS:-olm}"

# How the test sets the catalog source of the OperatorPolicy:
#   explicit - source/sourceNamespace name the community catalog
#   auto     - source, sourceNamespace and startingCSV are empty, as the ACM
#              installer renders them by default; the policy controller must
#              find the catalog that has the package (disconnected-install path)
CATALOG_SOURCE="${CATALOG_SOURCE:-explicit}"

TIMEOUT="${TIMEOUT:-600}"

hub() { kubectl --context "${HUB_CONTEXT}" "$@"; }
spoke() { kubectl --context "${SPOKE_CONTEXT}" "$@"; }

log() { printf '\n==> %s\n' "$*"; }
pass() { printf '    PASS: %s\n' "$*"; }
fail() { printf '    FAIL: %s\n' "$*" >&2; exit 1; }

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
