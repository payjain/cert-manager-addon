#!/usr/bin/env bash
# Step 1: server-side validation of the rendered chart against a real OCM hub.
# Catches unknown fields, wrong enum values and schema errors that YAML lint
# cannot see. Nothing is created.
#
# Needs: a hub created by setup.sh (or any OCM hub in HUB_CONTEXT), helm.

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

rendered="$(mktemp)"
trap 'rm -f "${rendered}"' EXIT
render_chart > "${rendered}"

log "Validating the rendered chart against the hub (dry-run=server, strict)"
hub apply --dry-run=server --validate=strict -f "${rendered}" >/dev/null \
  || fail "rendered chart does not validate"
pass "all chart resources validate"

log "Validating the OperatorPolicy carried in the AddOnTemplate against the managed cluster"
# The hub stores manifests in an AddOnTemplate without checking them against
# their own CRDs, so check the OperatorPolicy where it will actually be applied.
#
# AddOnTemplate variables are resolved by the add-on framework before the
# manifest reaches the cluster, so resolve them here too. Without this, strict
# validation sees a raw {{VAR}} and rejects it against the OperatorPolicy
# enums -- upgradeApproval only accepts Automatic or None.
vars_sed="$(hub apply --dry-run=server -f "${rendered}" -o json \
  | jq -r '.items[]
           | select(.kind=="AddOnDeploymentConfig")
           | .spec.customizedVariables[]?
           | "s|{{" + .name + "}}|" + .value + "|g"')"

operator_policy="$(hub apply --dry-run=server -f "${rendered}" -o json \
  | jq '.items[] | select(.kind=="AddOnTemplate") | .spec.agentSpec.workload.manifests[] | select(.kind=="OperatorPolicy")' \
  | sed ${vars_sed:+-e "${vars_sed}"})"

# CLUSTER_NAME is filled in per cluster by the framework and is expected to
# survive here; anything else left unresolved means a missing customizedVariable
# and would be applied literally on the managed cluster.
unresolved="$(grep -o '{{[A-Z_][A-Z0-9_]*}}' <<<"${operator_policy}" | grep -v '^{{CLUSTER_NAME}}$' | sort -u || true)"
[[ -z "${unresolved}" ]] \
  || fail "OperatorPolicy has unresolved AddOnTemplate variables (no matching customizedVariable): ${unresolved}"

spoke apply --dry-run=server --validate=strict -f - <<<"${operator_policy}" >/dev/null \
  || fail "OperatorPolicy does not validate on the managed cluster"
pass "OperatorPolicy validates (AddOnDeploymentConfig variables resolved)"

log "Checking that resource names line up"
doc() { hub apply --dry-run=server -f "${rendered}" -o json | jq -r "$1"; }

template_ref="$(doc '.items[] | select(.kind=="ClusterManagementAddOn") | .spec.defaultConfigs[] | select(.resource=="addontemplates") | .name')"
[[ "${template_ref}" == "${TEMPLATE_NAME}" ]] \
  || fail "ClusterManagementAddOn points at template '${template_ref}', expected '${TEMPLATE_NAME}'"
pass "ClusterManagementAddOn references AddOnTemplate ${TEMPLATE_NAME}"

template_addon="$(doc '.items[] | select(.kind=="AddOnTemplate") | .spec.addonName')"
[[ "${template_addon}" == "${ADDON_NAME}" ]] \
  || fail "AddOnTemplate addonName is '${template_addon}', expected '${ADDON_NAME}'"
pass "AddOnTemplate addonName is ${ADDON_NAME}"

placement_ref="$(doc '.items[] | select(.kind=="ClusterManagementAddOn") | .spec.installStrategy.placements[0] | "\(.name)/\(.namespace)"')"
placement_obj="$(doc '.items[] | select(.kind=="Placement") | "\(.metadata.name)/\(.metadata.namespace)"')"
[[ "${placement_ref}" == "${placement_obj}" && "${placement_obj}" == "${PLACEMENT_NAME}/${PLACEMENT_NS}" ]] \
  || fail "ClusterManagementAddOn uses placement '${placement_ref}', chart has '${placement_obj}', expected '${PLACEMENT_NAME}/${PLACEMENT_NS}'"
pass "ClusterManagementAddOn uses Placement ${PLACEMENT_NS}/${PLACEMENT_NAME}"

binding_ns="$(doc '.items[] | select(.kind=="ManagedClusterSetBinding") | .metadata.namespace')"
[[ "${binding_ns}" == "${PLACEMENT_NS}" ]] \
  || fail "ManagedClusterSetBinding is in '${binding_ns}', expected '${PLACEMENT_NS}'"
pass "global ManagedClusterSet is bound in ${PLACEMENT_NS}"

log "Rendered chart is valid"
