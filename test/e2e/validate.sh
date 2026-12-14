#!/usr/bin/env bash
# Step 1: server-side validation of the rendered chart against the OpenShift hub
# with MCE, and of the AddOnTemplate manifests against the managed cluster.
# Catches unknown fields, wrong enum values and schema errors that YAML lint
# cannot see. Creates nothing that it does not also remove on exit.

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

rendered="$(mktemp)"

# A server-side dry-run of namespaced objects needs their namespace to exist,
# so this script may have to create it. Undo that on exit, and wait for the deletion so the next script starts clean -- including on
# failure -- so the script really does leave nothing behind. This is the one
# step that is safe to point at a live hub, so it must not mutate it.
created_operator_ns=false
cleanup() {
  rm -f "${rendered}"
  if [[ "${created_operator_ns}" == true ]]; then
    spoke delete namespace "${OPERATOR_NS}" --wait=true --timeout=180s >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

render_chart > "${rendered}"

log "Validating the rendered chart against the hub (dry-run=server, strict)"
hub apply --dry-run=server --validate=strict -f "${rendered}" >/dev/null \
  || fail "rendered chart does not validate"
pass "all chart resources validate"

log "Validating the manifests carried in the AddOnTemplate against the managed cluster"
# The hub stores manifests in an AddOnTemplate without checking them against
# their own CRDs, so check them where they will actually be applied.
#
# AddOnTemplate variables are resolved by the add-on framework before the
# manifest reaches the cluster, so resolve them here too. Without this, strict
# validation sees a raw {{VAR}} and rejects it against the Subscription
# installPlanApproval enum (Automatic or Manual).
vars_sed="$(hub apply --dry-run=server -f "${rendered}" -o json \
  | jq -r '.items[]
           | select(.kind=="AddOnDeploymentConfig")
           | .spec.customizedVariables[]?
           | "s|{{" + .name + "}}|" + .value + "|g"')"

# The framework also puts the manifests in the AddOnDeploymentConfig's
# agentInstallNamespace: it renames the Namespace and sets the namespace of every
# namespaced object (pkg/addon/templateagent/decorator.go). Do the same here.
manifests="$(hub apply --dry-run=server -f "${rendered}" -o json \
  | jq '([.items[] | select(.kind=="AddOnDeploymentConfig") | .spec.agentInstallNamespace // ""][0]) as $ns
        | {apiVersion: "v1", kind: "List", items: [.items[] | select(.kind=="AddOnTemplate") | .spec.agentSpec.workload.manifests[]
            | if $ns == "" then .
              elif .kind == "Namespace" then .metadata.name = $ns
              elif (.metadata.namespace // "") != "" then .metadata.namespace = $ns
              else . end]}' \
  | sed ${vars_sed:+-e "${vars_sed}"})"

# CLUSTER_NAME is filled in per cluster by the framework and is expected to
# survive here; anything else left unresolved means a missing customizedVariable
# and would be applied literally on the managed cluster.
unresolved="$(grep -o '{{[A-Z_][A-Z0-9_]*}}' <<<"${manifests}" | grep -v '^{{CLUSTER_NAME}}$' | sort -u || true)"
[[ -z "${unresolved}" ]] \
  || fail "AddOnTemplate manifests have unresolved variables (no matching customizedVariable): ${unresolved}"

# A dry-run of the namespaced objects fails if their namespace is missing, so
# create it only when it is absent and let the exit trap remove it again.
# Note `create --dry-run=client -o yaml | apply -f -` is NOT a dry run: the
# flag applies to create, and the apply it feeds is real.
if spoke get namespace "${OPERATOR_NS}" >/dev/null 2>&1; then
  echo "    namespace ${OPERATOR_NS} already exists, leaving it alone"
else
  spoke create namespace "${OPERATOR_NS}" >/dev/null
  created_operator_ns=true
fi
spoke apply --dry-run=server --validate=strict -f - <<<"${manifests}" >/dev/null \
  || fail "AddOnTemplate manifests do not validate on the managed cluster"
pass "ClusterRole, Namespace, OperatorGroup and Subscription validate (AddOnDeploymentConfig variables resolved)"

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

# The add-on installs through the global Placement, the same install strategy
# managed-serviceaccount uses, so enabling the MCE component reaches every
# managed cluster.
install_strategy="$(doc '.items[] | select(.kind=="ClusterManagementAddOn") | .spec.installStrategy.type // "Manual"')"
[[ "${install_strategy}" == "Placements" ]] \
  || fail "ClusterManagementAddOn installStrategy is '${install_strategy}', expected 'Placements'"

placement="$(doc '.items[] | select(.kind=="ClusterManagementAddOn") | .spec.installStrategy.placements[0] | "\(.namespace)/\(.name)"')"
[[ "${placement}" == "open-cluster-management-global-set/global" ]] \
  || fail "installStrategy placement is '${placement}', expected 'open-cluster-management-global-set/global'"
pass "ClusterManagementAddOn installs via the global Placement (${placement})"

# The chart leaves rolloutStrategy out and the API defaults it to All. It only
# paces config changes to clusters the Placement already selects; it does not
# select clusters or control OLM upgrades of the operator.
if grep -q 'rolloutStrategy' "${rendered}"; then
  fail "rendered chart sets rolloutStrategy; leave it to the API default"
fi
rollout="$(doc '.items[] | select(.kind=="ClusterManagementAddOn") | .spec.installStrategy.placements[0].rolloutStrategy.type')"
[[ "${rollout}" == "All" ]] \
  || fail "hub defaults rolloutStrategy.type to '${rollout}', expected 'All'"
pass "chart omits rolloutStrategy; the hub defaults it to All"

# That Placement must exist on the hub, or the add-on reaches no cluster.
hub -n open-cluster-management-global-set get placement global >/dev/null 2>&1 \
  || fail "Placement 'global' not found in open-cluster-management-global-set on this hub"
pass "Placement global exists in open-cluster-management-global-set"

# The add-on installs cert-manager and nothing else: the Subscription package is
# fixed in the AddOnTemplate, not a variable an override could change.
sub_package="$(doc '.items[] | select(.kind=="AddOnTemplate") | .spec.agentSpec.workload.manifests[] | select(.kind=="Subscription") | .spec.name')"
[[ "${sub_package}" == "${OPERATOR_PACKAGE}" ]] \
  || fail "AddOnTemplate Subscription package is '${sub_package}', expected '${OPERATOR_PACKAGE}'"
pass "AddOnTemplate Subscription package is pinned to ${OPERATOR_PACKAGE}"

log "Rendered chart is valid"
