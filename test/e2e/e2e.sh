#!/usr/bin/env bash
# Step 2: deploys the add-on end to end and checks that cert-manager actually
# installs and works on the managed cluster, then checks:
#   - opt-out keeps the operator
#   - opting in again adopts the existing install
#   - a per-cluster AddOnDeploymentConfig (here: Manual install plan approval)
#   - disabling the component (deleting the chart resources, as the MCE
#     installer does) removes the add-on and keeps the operator
#   - an existing install under other names conflicts, and the migration
#     guide's removal steps fix it
#
# Note: ManagedClusterAddOn Available=True only means the ManifestWork was
# applied. This add-on has no Deployment for the framework to health-check, so
# the test checks the Subscription, CSV and a real Certificate.
#
# Needs: a hub + managed cluster with OLM, created by setup.sh. No GRC policy
# add-ons: the add-on must work on an MCE hub. Tools: kubectl, helm, jq.

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TEST_NS="cert-manager-addon-e2e"

work_jsonpath() {
  hub -n "${MANAGED_CLUSTER}" get manifestwork \
    -l "open-cluster-management.io/addon-name=${ADDON_NAME}" -o jsonpath="$1"
}

addon_works() {
  hub -n "${MANAGED_CLUSTER}" get manifestwork \
    -l "open-cluster-management.io/addon-name=${ADDON_NAME}" -o name
}

# Always fully qualify the OLM Subscription. On an ACM managed cluster two CRDs
# register the plural "subscriptions" -- apps.open-cluster-management.io/v1
# (application subscriptions) and operators.coreos.com/v1alpha1 (OLM) -- and the
# bare name resolves to the ACM one. A bare `get subscription` therefore returns
# nothing on a real ACM hub even though the operator installed fine, which shows
# up as a confusing timeout here.
subscription_name() {
  spoke -n "${OPERATOR_NS}" get subscriptions.operators.coreos.com -o jsonpath='{.items[0].metadata.name}'
}

subscription_field() {
  local sub
  sub="$(subscription_name)"
  [[ -n "${sub}" ]] || return 1
  spoke -n "${OPERATOR_NS}" get subscriptions.operators.coreos.com "${sub}" -o jsonpath="$1"
}

csv_phase() {
  local csv
  csv="$(subscription_field '{.status.installedCSV}')"
  [[ -n "${csv}" ]] || return 1
  spoke -n "${OPERATOR_NS}" get csv "${csv}" -o jsonpath='{.status.phase}'
}

feedback_value() {
  work_jsonpath "{.items[*].status.resourceStatus.manifests[?(@.resourceMeta.kind==\"Subscription\")].statusFeedback.values[?(@.name==\"$1\")].fieldValue.string}"
}

apply_test_certificate() {
  spoke apply -f - <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: ${TEST_NS}
---
apiVersion: cert-manager.io/v1
kind: Issuer
metadata:
  name: selfsigned
  namespace: ${TEST_NS}
spec:
  selfSigned: {}
---
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: e2e-cert
  namespace: ${TEST_NS}
spec:
  secretName: e2e-cert-tls
  commonName: e2e.example.com
  dnsNames: [e2e.example.com]
  issuerRef:
    name: selfsigned
    kind: Issuer
EOF
}

certificate_ready() {
  spoke -n "${TEST_NS}" get certificate e2e-cert \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}'
}

no_addon_works() { [[ -z "$(addon_works)" ]]; }
mca_gone() { ! hub -n "${MANAGED_CLUSTER}" get managedclusteraddon "${ADDON_NAME}" >/dev/null 2>&1; }

# ---------------------------------------------------------------------------
log "Cleaning up any earlier run"
# Start without the operator, so an earlier run's install (kept on opt-out on
# purpose) cannot be adopted instead of resolving the catalog again.
if spoke get namespace "${OPERATOR_NS}" >/dev/null 2>&1; then
  spoke delete namespace "${OPERATOR_NS}" --wait=true --timeout="${TIMEOUT}s" >/dev/null
fi
pass "operator namespace ${OPERATOR_NS} is not present"

# ---------------------------------------------------------------------------
log "Applying the chart on the hub"
apply_chart

# ---------------------------------------------------------------------------
log "Before opt-in: add-on must not be installed"
hub -n "${MANAGED_CLUSTER}" delete managedclusteraddon "${ADDON_NAME}" --ignore-not-found >/dev/null
sleep 10
mca_gone || fail "ManagedClusterAddOn was created without an opt-in"
pass "no ManagedClusterAddOn until the cluster opts in"

# ---------------------------------------------------------------------------
log "Opting ${MANAGED_CLUSTER} in"
opt_in "${MANAGED_CLUSTER}"

wait_until "ManifestWork is applied" \
  contains True work_jsonpath '{.items[*].status.conditions[?(@.type=="Applied")].status}'

# ---------------------------------------------------------------------------
log "Checking the operator install on the managed cluster"
wait_until "Subscription exists in ${OPERATOR_NS}" \
  spoke -n "${OPERATOR_NS}" get subscriptions.operators.coreos.com "${SUBSCRIPTION_NAME}"

# The AddOnDeploymentConfig supplies the Subscription variables. If the config
# is not wired to the ClusterManagementAddOn the framework applies the manifest
# with the placeholders intact, so assert the resolved value.
wait_until "Subscription installPlanApproval resolved to ${EXPECTED_UPGRADE_APPROVAL}" \
  equals "${EXPECTED_UPGRADE_APPROVAL}" subscription_field '{.spec.installPlanApproval}'

# `kubectl get <kind>` exits 0 with empty output when nothing matches, so a
# bare `get operatorgroup` would pass before any OperatorGroup exists. Require
# non-empty output instead.
operatorgroup_exists() {
  [[ -n "$(spoke -n "${OPERATOR_NS}" get operatorgroup -o name 2>/dev/null)" ]]
}
wait_until "OperatorGroup was created in ${OPERATOR_NS}" operatorgroup_exists

wait_until "Subscription package resolved to ${OPERATOR_PACKAGE} (from the AddOnDeploymentConfig)" \
  equals "${OPERATOR_PACKAGE}" subscription_field '{.spec.name}'

wait_until "Subscription uses catalog ${CATALOG_SOURCE_NS}/${CATALOG_SOURCE} (from the AddOnDeploymentConfig)" \
  equals "${CATALOG_SOURCE_NS}/${CATALOG_SOURCE}" \
    subscription_field '{.spec.sourceNamespace}/{.spec.source}'

wait_until "Subscription state is AtLatestKnown" \
  equals AtLatestKnown subscription_field '{.status.state}'

wait_until "CSV phase is Succeeded" equals Succeeded csv_phase

# ---------------------------------------------------------------------------
log "Checking status reported back to the hub"
wait_until "ManifestWork feedback state=AtLatestKnown" equals AtLatestKnown feedback_value state

wait_until "ManagedClusterAddOn Available=True" \
  equals True hub -n "${MANAGED_CLUSTER}" get managedclusteraddon "${ADDON_NAME}" \
    -o jsonpath='{.status.conditions[?(@.type=="Available")].status}'

# ---------------------------------------------------------------------------
log "Checking cert-manager issues a certificate"
wait_until "cert-manager CRDs are installed" spoke get crd certificates.cert-manager.io
# Retry the apply because the webhook can take a moment to start serving.
wait_until "Issuer and Certificate accepted by the webhook" apply_test_certificate
wait_until "Certificate is Ready" equals True certificate_ready
wait_until "TLS secret was created" spoke -n "${TEST_NS}" get secret e2e-cert-tls

# ---------------------------------------------------------------------------
log "Opting ${MANAGED_CLUSTER} out"
ns_uid_before="$(spoke get namespace "${OPERATOR_NS}" -o jsonpath='{.metadata.uid}')"
csv_before="$(subscription_field '{.status.installedCSV}')"
hub -n "${MANAGED_CLUSTER}" delete managedclusteraddon "${ADDON_NAME}" --wait=false

wait_until "ManagedClusterAddOn is removed" mca_gone
wait_until "ManifestWork is removed" no_addon_works

# Opting out must not uninstall cert-manager: every manifest is orphaned on
# purpose.
sleep 15
ns_uid_after="$(spoke get namespace "${OPERATOR_NS}" -o jsonpath='{.metadata.uid}' 2>/dev/null || true)"
[[ "${ns_uid_after}" == "${ns_uid_before}" ]] \
  || fail "namespace ${OPERATOR_NS} was deleted on opt-out"
pass "namespace ${OPERATOR_NS} was kept"

equals Succeeded csv_phase || fail "operator CSV ${csv_before} is no longer Succeeded after opt-out"
pass "operator CSV ${csv_before} is still installed"

equals True certificate_ready || fail "existing Certificate is no longer Ready after opt-out"
pass "existing Certificate is still Ready"

spoke -n "${OPERATOR_NS}" get subscriptions.operators.coreos.com "${SUBSCRIPTION_NAME}" >/dev/null \
  || fail "Subscription was deleted on opt-out"
pass "Subscription was kept"

spoke get clusterrole open-cluster-management:cert-manager-addon:agent >/dev/null \
  || fail "work agent ClusterRole was deleted on opt-out"
pass "work agent ClusterRole was kept"

count_in_operator_ns() {
  spoke -n "${OPERATOR_NS}" get "$1" -o name 2>/dev/null | wc -l | tr -d ' '
}

mca_available() {
  hub -n "${MANAGED_CLUSTER}" get managedclusteraddon "${ADDON_NAME}" \
    -o jsonpath='{.status.conditions[?(@.type=="Available")].status}'
}

# ---------------------------------------------------------------------------
log "Opting ${MANAGED_CLUSTER} in again: the existing install is adopted"
# The operator, OperatorGroup and Subscription were left on the cluster with
# the add-on's names. Opting in again must take them over, not add a second
# OperatorGroup or Subscription (OLM stops resolving with two OperatorGroups).
opt_in "${MANAGED_CLUSTER}"
wait_until "ManifestWork is applied" \
  contains True work_jsonpath '{.items[*].status.conditions[?(@.type=="Applied")].status}'
wait_until "ManagedClusterAddOn Available=True" equals True mca_available

[[ "$(count_in_operator_ns operatorgroups.operators.coreos.com)" == 1 ]] \
  || fail "expected one OperatorGroup in ${OPERATOR_NS}, got $(count_in_operator_ns operatorgroups.operators.coreos.com)"
[[ "$(count_in_operator_ns subscriptions.operators.coreos.com)" == 1 ]] \
  || fail "expected one Subscription in ${OPERATOR_NS}, got $(count_in_operator_ns subscriptions.operators.coreos.com)"
pass "still one OperatorGroup and one Subscription in ${OPERATOR_NS}"

ns_uid_adopted="$(spoke get namespace "${OPERATOR_NS}" -o jsonpath='{.metadata.uid}')"
[[ "${ns_uid_adopted}" == "${ns_uid_before}" ]] || fail "namespace ${OPERATOR_NS} was recreated"
equals "${csv_before}" subscription_field '{.status.installedCSV}' \
  || fail "installed CSV changed from ${csv_before} to $(subscription_field '{.status.installedCSV}')"
wait_until "CSV ${csv_before} is still Succeeded" equals Succeeded csv_phase
equals True certificate_ready || fail "existing Certificate is no longer Ready"
pass "same namespace, operator and Certificate after adoption"

hub -n "${MANAGED_CLUSTER}" delete managedclusteraddon "${ADDON_NAME}" --wait=false
wait_until "ManagedClusterAddOn is removed" mca_gone
wait_until "ManifestWork is removed" no_addon_works
spoke delete namespace "${TEST_NS}" --wait=false

# ---------------------------------------------------------------------------
log "Per-cluster AddOnDeploymentConfig: Manual install plan approval"
# A config referenced from the ManagedClusterAddOn replaces the default one.
# With Manual approval, OLM must hold even the first install until the
# InstallPlan is approved.
MANUAL_ADC="${ADC_NAME}-manual"
spoke delete namespace "${OPERATOR_NS}" --wait=true --timeout="${TIMEOUT}s" >/dev/null
pass "operator namespace ${OPERATOR_NS} removed for a fresh install"

hub apply -f - <<JSON
{"apiVersion":"addon.open-cluster-management.io/v1alpha1","kind":"AddOnDeploymentConfig",
 "metadata":{"name":"${MANUAL_ADC}","namespace":"${ADC_NS}"},
 "spec":{"agentInstallNamespace":"${OPERATOR_NS}","customizedVariables":$(adc_variables Manual)}}
JSON
opt_in "${MANAGED_CLUSTER}" "${MANUAL_ADC}"
wait_until "ManifestWork is applied" \
  contains True work_jsonpath '{.items[*].status.conditions[?(@.type=="Applied")].status}'

wait_until "Subscription installPlanApproval is Manual (from ${MANUAL_ADC})" \
  equals Manual subscription_field '{.spec.installPlanApproval}'

installplan_approved() {
  spoke -n "${OPERATOR_NS}" get installplans.operators.coreos.com -o jsonpath='{.items[0].spec.approved}'
}
wait_until "InstallPlan is waiting for approval" equals false installplan_approved

sleep 20
csv_installed() { [[ -n "$(spoke -n "${OPERATOR_NS}" get csv -o name 2>/dev/null)" ]]; }
! csv_installed || fail "a CSV was installed before the InstallPlan was approved"
pass "nothing installed before approval"

ip="$(spoke -n "${OPERATOR_NS}" get installplans.operators.coreos.com -o jsonpath='{.items[0].metadata.name}')"
spoke -n "${OPERATOR_NS}" patch installplans.operators.coreos.com "${ip}" --type=merge -p '{"spec":{"approved":true}}' >/dev/null
pass "approved InstallPlan ${ip}"
wait_until "CSV phase is Succeeded after approval" equals Succeeded csv_phase
wait_until "ManagedClusterAddOn Available=True" equals True mca_available

# ---------------------------------------------------------------------------
log "Disabling the component: the chart resources are deleted on the hub"
# The MCE installer deletes the chart's resources when the component is
# disabled. Clusters that opted in must lose the add-on and keep the operator.
csv_manual="$(subscription_field '{.status.installedCSV}')"
render_chart | hub delete -f - --wait=false >/dev/null
pass "ClusterManagementAddOn, AddOnTemplate and AddOnDeploymentConfig deleted"

wait_until "ManagedClusterAddOn is removed with the ClusterManagementAddOn" mca_gone
wait_until "ManifestWork is removed" no_addon_works
sleep 15
equals Succeeded csv_phase || fail "operator CSV ${csv_manual} is no longer Succeeded after disable"
spoke -n "${OPERATOR_NS}" get subscriptions.operators.coreos.com "${SUBSCRIPTION_NAME}" >/dev/null \
  || fail "Subscription was deleted when the component was disabled"
pass "operator ${csv_manual} and its Subscription were kept"

hub -n "${ADC_NS}" delete addondeploymentconfig "${MANUAL_ADC}" --ignore-not-found >/dev/null

# ---------------------------------------------------------------------------
log "Existing install under other names: conflicts until removed (migration guide)"
# An install made outside the add-on (OperatorHub console, oc apply) usually has
# its own OperatorGroup and Subscription names. The docs say it must be removed
# before opting in; check both the conflict and the documented removal steps.
EXISTING_OG="cert-manager-operator-x7k2p"
EXISTING_SUB="existing-cert-manager"
existing_package="${OPERATOR_PACKAGE}" existing_channel="${OPERATOR_CHANNEL}"
existing_source="${CATALOG_SOURCE}" existing_source_ns="${CATALOG_SOURCE_NS}"

apply_chart
spoke delete namespace "${OPERATOR_NS}" --wait=true --timeout="${TIMEOUT}s" >/dev/null
spoke apply -f - <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: ${OPERATOR_NS}
---
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: ${EXISTING_OG}
  namespace: ${OPERATOR_NS}
spec: {}
---
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: ${EXISTING_SUB}
  namespace: ${OPERATOR_NS}
spec:
  name: ${existing_package}
  channel: ${existing_channel}
  source: ${existing_source}
  sourceNamespace: ${existing_source_ns}
  installPlanApproval: Automatic
EOF

existing_csv() {
  spoke -n "${OPERATOR_NS}" get subscriptions.operators.coreos.com "${EXISTING_SUB}" -o jsonpath='{.status.installedCSV}'
}
existing_csv_succeeded() {
  local csv
  csv="$(existing_csv)"
  [[ -n "${csv}" ]] && equals Succeeded spoke -n "${OPERATOR_NS}" get csv "${csv}" -o jsonpath='{.status.phase}'
}
wait_until "existing install (OperatorGroup ${EXISTING_OG}, Subscription ${EXISTING_SUB}) is Succeeded" existing_csv_succeeded
EXISTING_CSV="$(existing_csv)"

opt_in "${MANAGED_CLUSTER}"
wait_until "ManifestWork is applied" \
  contains True work_jsonpath '{.items[*].status.conditions[?(@.type=="Applied")].status}'

# Two OperatorGroups in one namespace make OLM fail the CSV with
# TooManyOperatorGroups; two Subscriptions for one package fail resolution.
conflict_reported() {
  [[ "$(spoke -n "${OPERATOR_NS}" get csv "${EXISTING_CSV}" -o jsonpath='{.status.reason}' 2>/dev/null)" == "TooManyOperatorGroups" ]] \
    || spoke -n "${OPERATOR_NS}" get subscriptions.operators.coreos.com -o json \
      | jq -e '[.items[].status.conditions[]? | select(.type=="ResolutionFailed" and .status=="True")] | length > 0' >/dev/null
}
wait_until "OLM reports the conflict" conflict_reported
printf '    observed: %s OperatorGroups, %s Subscriptions; CSV %s phase=%s reason=%s\n' \
  "$(count_in_operator_ns operatorgroups.operators.coreos.com)" \
  "$(count_in_operator_ns subscriptions.operators.coreos.com)" \
  "${EXISTING_CSV}" \
  "$(spoke -n "${OPERATOR_NS}" get csv "${EXISTING_CSV}" -o jsonpath='{.status.phase}' 2>/dev/null)" \
  "$(spoke -n "${OPERATOR_NS}" get csv "${EXISTING_CSV}" -o jsonpath='{.status.reason}' 2>/dev/null)"
spoke -n "${OPERATOR_NS}" get subscriptions.operators.coreos.com -o json \
  | jq -r '.items[] | .metadata.name as $n | .status.conditions[]? | select(.type=="ResolutionFailed" and .status=="True") | "    observed: Subscription \($n) ResolutionFailed: \(.message)"' \
  | cut -c1-240 || true

# Removal steps from docs/migration-guide.md (same namespace, other names).
spoke -n "${OPERATOR_NS}" delete subscriptions.operators.coreos.com "${EXISTING_SUB}" >/dev/null
spoke -n "${OPERATOR_NS}" delete csv "${EXISTING_CSV}" >/dev/null
spoke -n "${OPERATOR_NS}" delete operatorgroup "${EXISTING_OG}" >/dev/null
pass "removed the existing Subscription, CSV and OperatorGroup as the migration guide says"

one_og_one_sub() {
  [[ "$(count_in_operator_ns operatorgroups.operators.coreos.com)" == 1 \
    && "$(count_in_operator_ns subscriptions.operators.coreos.com)" == 1 ]]
}
wait_until "one OperatorGroup and one Subscription left (the add-on's)" one_og_one_sub
wait_until "Subscription state is AtLatestKnown" equals AtLatestKnown subscription_field '{.status.state}'
wait_until "CSV phase is Succeeded" equals Succeeded csv_phase
wait_until "ManagedClusterAddOn Available=True" equals True mca_available

hub -n "${MANAGED_CLUSTER}" delete managedclusteraddon "${ADDON_NAME}" --wait=false
wait_until "ManagedClusterAddOn is removed" mca_gone

log "All e2e checks passed"
