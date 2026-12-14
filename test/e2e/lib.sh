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
#   GLOBAL_NAMESPACE     chart's global.namespace, where the AddOnDeploymentConfig
#                        goes (default: the chart's default, open-cluster-management)
#   OPERATOR_NAMESPACE   namespace to install the operator in, passed as the MCE
#                        override cert_manager_addon_operator_namespace, which sets
#                        agentInstallNamespace (default: cert-manager-operator;
#                        another value is supported with INSTALL_METHOD=chart only)
#   EXPECT_HOSTED        true: fail unless MANAGED_CLUSTER is imported in Hosted mode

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
CHART_OPERATOR_NS="cert-manager-operator"
OPERATOR_NS="${OPERATOR_NAMESPACE:-${CHART_OPERATOR_NS}}"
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
[[ "${OPERATOR_NS}" == "${CHART_OPERATOR_NS}" || "${INSTALL_METHOD}" == chart ]] \
  || fail "OPERATOR_NAMESPACE can only be changed with INSTALL_METHOD=chart"
EXPECT_HOSTED="${EXPECT_HOSTED:-false}"

GLOBAL_NAMESPACE="${GLOBAL_NAMESPACE:-$(helm show values "${CHART}" 2>/dev/null | sed -n 's/^  namespace: *//p' | head -1)}"

# render_chart: the chart as plain manifests, rendered in the two stages MCE
# uses. Stage 1 is the installer generator's build-time `helm template`; it
# leaves the AddOnDeploymentConfig values as `.Values.global.templateOverrides`
# expressions. Stage 2 is backplane-operator's runtime render, which fills them
# from the MCE template-override ConfigMap. Between the stages the AddOnTemplate
# variables are escaped again, as the generator's escape-template-variables does.
# With OPERATOR_NAMESPACE set, stage 2 gets the override
# cert_manager_addon_operator_namespace, to show that the override reaches
# agentInstallNamespace and the operator namespace follows it.
render_chart() {
  local stage2 overrides='{}'
  stage2="$(mktemp -d)"
  mkdir -p "${stage2}/templates"
  printf 'apiVersion: v2\nname: %s\nversion: 0.0.0\n' "${ADDON_NAME}" > "${stage2}/Chart.yaml"
  if [[ "${OPERATOR_NS}" != "${CHART_OPERATOR_NS}" ]]; then
    overrides="{cert_manager_addon_operator_namespace: ${OPERATOR_NS}}"
  fi
  printf 'global:\n  namespace: %s\n  templateOverrides: %s\n' "${GLOBAL_NAMESPACE}" "${overrides}" > "${stage2}/values.yaml"
  helm template "${ADDON_NAME}" "${CHART}" --set global.namespace="${GLOBAL_NAMESPACE}" \
    | sed 's|{{\([A-Z_][A-Z0-9_]*\)}}|{{ `{{\1}}` }}|g' > "${stage2}/templates/manifests.yaml"
  helm template "${ADDON_NAME}" "${stage2}"
  rm -rf "${stage2}"
}

# adc_namespace: where the AddOnDeploymentConfig in use lives, read from the
# ClusterManagementAddOn instead of assumed.
adc_namespace() {
  hub get clustermanagementaddon "${ADDON_NAME}" \
    -o jsonpath='{.spec.defaultConfigs[?(@.resource=="addondeploymentconfigs")].namespace}' 2>/dev/null
}

# hosted_mode: succeeds when MANAGED_CLUSTER is imported in Hosted mode.
hosted_mode() {
  [[ "$(hub get managedcluster "${MANAGED_CLUSTER}" \
    -o jsonpath='{.metadata.annotations.import\.open-cluster-management\.io/klusterlet-deploy-mode}' 2>/dev/null)" == Hosted ]]
}

# work_sa: the identity the work agent uses on the managed cluster, resolved
# from the Klusterlet instead of guessed: ServiceAccount <klusterlet name>-work-sa
# in the Klusterlet's spec.namespace, for example
#   default mode: open-cluster-management-agent:klusterlet-work-sa
#   Hosted mode:  open-cluster-management-<cluster>-hosted:klusterlet-<cluster>-hosted-work-sa
# In Hosted mode the Klusterlet resource is on the hosting cluster (usually the
# hub); otherwise it is on the managed cluster. No "*work-sa" suffix search:
# other ServiceAccounts on a real cluster can match it.
work_sa() {
  local kl name ns
  kl="$(hub get klusterlet -o jsonpath="{range .items[?(@.spec.clusterName=='${MANAGED_CLUSTER}')]}{.metadata.name} {.spec.namespace}{end}" 2>/dev/null || true)"
  [[ -n "${kl}" ]] || kl="$(spoke get klusterlet klusterlet -o jsonpath='{.metadata.name} {.spec.namespace}' 2>/dev/null || true)"
  read -r name ns <<<"${kl}"
  name="${name:-klusterlet}"
  ns="${ns:-open-cluster-management-agent}"
  if spoke -n "${ns}" get serviceaccount "${name}-work-sa" >/dev/null 2>&1; then
    echo "system:serviceaccount:${ns}:${name}-work-sa"
  fi
}

# work_sa_can <identity> <verb> <resource>: prints yes or no for that identity
# on the managed cluster, in the operator namespace.
work_sa_can() {
  spoke auth can-i "$2" "$3" -n "${OPERATOR_NS}" --as="$1" 2>/dev/null || true
}

# mce_component_enabled: prints the component's enabled flag on the MCE ("" if unset).
mce_component_enabled() {
  hub get multiclusterengine -o json \
    | jq -r --arg c "${MCE_COMPONENT}" '[.items[0].spec.overrides.components[]? | select(.name==$c) | .enabled][0] | if . == null then "" else tostring end'
}

# set_mce_component <true|false>: sets only this component's entry in the MCE
# spec.overrides.components list. A merge patch would replace the whole list and
# drop every other component override (an ACM hub has about twenty), so this uses
# a JSON patch on the one entry, guarded by a test op on its name.
set_mce_component() {
  local name patch
  name="$(hub get multiclusterengine -o jsonpath='{.items[0].metadata.name}')"
  patch="$(hub get multiclusterengine "${name}" -o json | jq -c --arg c "${MCE_COMPONENT}" --argjson e "$1" '
    (.spec.overrides.components // null) as $list
    | if $list == null then
        [{op: "add", path: "/spec/overrides", value: ((.spec.overrides // {}) + {components: [{name: $c, enabled: $e}]})}]
      else ([$list[].name] | index($c)) as $i
        | if $i == null then
            [{op: "add", path: "/spec/overrides/components/-", value: {name: $c, enabled: $e}}]
          else
            [{op: "test", path: "/spec/overrides/components/\($i)/name", value: $c},
             {op: "replace", path: "/spec/overrides/components/\($i)/enabled", value: $e}]
          end
      end')"
  hub patch multiclusterengine "${name}" --type=json -p "${patch}" >/dev/null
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
