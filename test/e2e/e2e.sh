#!/usr/bin/env bash
# End-to-end test on a real OpenShift hub with MCE. Checks that:
#   1. installing the add-on reaches the managed cluster with no per-cluster
#      step (the global Placement, as managed-serviceaccount)
#   2. the operator namespace (agentInstallNamespace), the OperatorGroup and
#      Subscription names and the Subscription settings come from the
#      AddOnDeploymentConfig
#   3. the work-agent ClusterRole grants operatorgroups only: before install the
#      work agent can create Subscriptions but not OperatorGroups, after install
#      it can create both and update/delete only the add-on's OperatorGroup,
#      after removal OperatorGroups again not
#   4. the operator installs from redhat-operators and its state reaches the hub
#   5. cert-manager issues a Certificate
#   6. removing the add-on keeps the namespace and deletes everything else
#
# Works on a managed cluster in default or Hosted mode (EXPECT_HOSTED=true makes
# Hosted mode required). Run test/e2e/preflight.sh first. Settings are in lib.sh. With
# INSTALL_METHOD=chart (default) the chart in this repository is applied, so the
# MCE component must be disabled; INSTALL_METHOD=mce tests what MCE ships.
#
# When every check passes, the test deletes the operator's CSV and namespace
# (the add-on keeps the namespace on removal) unless KEEP_OPERATOR=true. When a
# check fails, everything is left in place for debugging.

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TEST_NS="cert-manager-addon-e2e"
KEEP_OPERATOR="${KEEP_OPERATOR:-false}"

work_jsonpath() {
  hub -n "${MANAGED_CLUSTER}" get manifestwork \
    -l "open-cluster-management.io/addon-name=${ADDON_NAME}" -o jsonpath="$1"
}

no_addon_works() {
  [[ -z "$(hub -n "${MANAGED_CLUSTER}" get manifestwork \
    -l "open-cluster-management.io/addon-name=${ADDON_NAME}" -o name 2>/dev/null)" ]]
}

# Always fully qualify the OLM Subscription: on a hub with application
# lifecycle installed, apps.open-cluster-management.io also registers
# "subscriptions", and a bare `get subscription` resolves to that one.
subscription_field() {
  spoke -n "${OPERATOR_NS}" get subscriptions.operators.coreos.com "${SUBSCRIPTION_NAME}" -o jsonpath="$1"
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

operatorgroup_exists() {
  spoke -n "${OPERATOR_NS}" get operatorgroups.operators.coreos.com "${OPERATOR_GROUP_NAME}" >/dev/null 2>&1
}

subscription_exists() {
  spoke -n "${OPERATOR_NS}" get subscriptions.operators.coreos.com "${SUBSCRIPTION_NAME}" >/dev/null 2>&1
}

clusterrole_exists() { spoke get clusterrole "${CLUSTERROLE_NAME}" >/dev/null 2>&1; }

subscription_gone() { ! subscription_exists; }
operatorgroup_gone() { ! operatorgroup_exists; }
clusterrole_gone() { ! clusterrole_exists; }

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

cleanup_operator() {
  spoke delete namespace "${TEST_NS}" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  [[ "${KEEP_OPERATOR}" == true ]] && return 0
  spoke -n "${OPERATOR_NS}" delete csv --all --ignore-not-found >/dev/null 2>&1 || true
  spoke delete namespace "${OPERATOR_NS}" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

# ---------------------------------------------------------------------------
log "Starting point: managed cluster ${MANAGED_CLUSTER}, install method ${INSTALL_METHOD}, operator namespace ${OPERATOR_NS}"

if hosted_mode; then
  pass "${MANAGED_CLUSTER} is imported in Hosted mode"
else
  [[ "${EXPECT_HOSTED}" != true ]] \
    || fail "ManagedCluster ${MANAGED_CLUSTER} is not imported in Hosted mode (klusterlet-deploy-mode annotation is not Hosted)"
  pass "${MANAGED_CLUSTER} is imported in default mode"
fi

# The work agent's identity on the managed cluster, to show that the add-on's
# ClusterRole is what lets it create the OperatorGroup.
WORK_SA="$(work_sa)"
[[ -n "${WORK_SA}" ]] || fail "cannot find the work agent ServiceAccount for ${MANAGED_CLUSTER}"
pass "work agent identity: ${WORK_SA}"
og_before="$(work_sa_can "${WORK_SA}" create operatorgroups.operators.coreos.com)"

# A cert-manager operator already in the namespace would be adopted instead of
# installed, which proves nothing. Ask for a clean cluster rather than delete
# someone's install.
spoke get namespace "${OPERATOR_NS}" >/dev/null 2>&1 \
  && fail "namespace ${OPERATOR_NS} already exists on ${MANAGED_CLUSTER}; remove it and rerun"
pass "no ${OPERATOR_NS} namespace on ${MANAGED_CLUSTER}"

if [[ "${INSTALL_METHOD}" == chart ]]; then
  [[ "$(mce_component_enabled)" != true ]] \
    || fail "MCE component ${MCE_COMPONENT} is enabled; disable it to test this chart, or use INSTALL_METHOD=mce"
  hub get clustermanagementaddon "${ADDON_NAME}" >/dev/null 2>&1 \
    && fail "ClusterManagementAddOn ${ADDON_NAME} already exists on the hub; remove the add-on first"
  pass "add-on not installed on the hub"
fi
if [[ "${og_before}" == yes ]]; then
  echo "    note: ${WORK_SA} can already create OperatorGroups before install; the permission check in step 3 proves less"
else
  pass "before install, the work agent cannot create OperatorGroups"
fi
[[ "$(work_sa_can "${WORK_SA}" create subscriptions.operators.coreos.com)" == yes ]] \
  || fail "before install, the work agent cannot create Subscriptions; the add-on's ClusterRole does not grant them"
pass "before install, the work agent can already create Subscriptions (no add-on grant needed)"

on_exit() {
  local rc=$?
  (( rc == 0 )) && return 0
  echo "    Left in place for debugging. To clean up: remove the add-on" >&2
  echo "    (INSTALL_METHOD=${INSTALL_METHOD}), then on ${MANAGED_CLUSTER} delete namespaces ${TEST_NS} and ${OPERATOR_NS}." >&2
}
trap on_exit EXIT

# ---------------------------------------------------------------------------
log "1. Installing the add-on: it must reach ${MANAGED_CLUSTER} with no per-cluster step"
install_addon
wait_until "ClusterManagementAddOn ${ADDON_NAME} exists" hub get clustermanagementaddon "${ADDON_NAME}"
ADC_NS="$(adc_namespace)"
[[ -n "${ADC_NS}" ]] || fail "ClusterManagementAddOn ${ADDON_NAME} has no AddOnDeploymentConfig in defaultConfigs"
if [[ "${INSTALL_METHOD}" == chart ]]; then
  [[ "${ADC_NS}" == "${GLOBAL_NAMESPACE}" ]] \
    || fail "ClusterManagementAddOn references the AddOnDeploymentConfig in ${ADC_NS}, expected global.namespace ${GLOBAL_NAMESPACE}"
fi
wait_until "AddOnDeploymentConfig ${ADC_NAME} is in ${ADC_NS} (from the ClusterManagementAddOn)" \
  hub -n "${ADC_NS}" get addondeploymentconfig "${ADC_NAME}"
wait_until "addon-manager created the ManagedClusterAddOn in ${MANAGED_CLUSTER}" \
  hub -n "${MANAGED_CLUSTER}" get managedclusteraddon "${ADDON_NAME}"
wait_until "ManifestWork is applied" \
  contains True work_jsonpath '{.items[*].status.conditions[?(@.type=="Applied")].status}'

# ---------------------------------------------------------------------------
log "2. Namespace, names and Subscription settings come from the AddOnDeploymentConfig"
equals "${OPERATOR_NS}" hub -n "${ADC_NS}" get addondeploymentconfig "${ADC_NAME}" -o jsonpath='{.spec.agentInstallNamespace}' \
  || fail "AddOnDeploymentConfig agentInstallNamespace is not ${OPERATOR_NS}"
pass "AddOnDeploymentConfig agentInstallNamespace is ${OPERATOR_NS}"
wait_until "namespace ${OPERATOR_NS} exists" spoke get namespace "${OPERATOR_NS}"
wait_until "OperatorGroup ${OPERATOR_GROUP_NAME} exists in ${OPERATOR_NS}" operatorgroup_exists
wait_until "Subscription ${SUBSCRIPTION_NAME} exists in ${OPERATOR_NS}" subscription_exists
for check in \
  "${OPERATOR_PACKAGE}|{.spec.name}|package" \
  "${OPERATOR_CHANNEL}|{.spec.channel}|channel" \
  "${CATALOG_SOURCE}|{.spec.source}|catalog source" \
  "${CATALOG_SOURCE_NS}|{.spec.sourceNamespace}|catalog source namespace" \
  "${UPGRADE_APPROVAL}|{.spec.installPlanApproval}|install plan approval"; do
  IFS='|' read -r want path what <<<"${check}"
  equals "${want}" subscription_field "${path}" \
    || fail "Subscription ${what} is '$(subscription_field "${path}")', expected '${want}'"
  pass "Subscription ${what} is ${want}"
done

# ---------------------------------------------------------------------------
log "3. Work-agent ClusterRole grants operatorgroups only, and the work agent can use it"
clusterrole_exists || fail "ClusterRole ${CLUSTERROLE_NAME} not found on ${MANAGED_CLUSTER}"
resources="$(spoke get clusterrole "${CLUSTERROLE_NAME}" -o jsonpath='{.rules[*].resources[*]}' | tr ' ' '\n' | sort -u | xargs)"
[[ "${resources}" == operatorgroups ]] \
  || fail "ClusterRole ${CLUSTERROLE_NAME} grants '${resources}', expected 'operatorgroups' only"
pass "ClusterRole ${CLUSTERROLE_NAME} grants operatorgroups only"
wait_until "work agent can create OperatorGroups (ClusterRole aggregated)" \
  equals yes work_sa_can "${WORK_SA}" create operatorgroups.operators.coreos.com
# update/delete are scoped by resourceNames to the add-on's OperatorGroup.
# Wait for each: when the agent could create OperatorGroups before install, the
# create wait above passes before the add-on's ClusterRole is aggregated.
for verb in update delete; do
  wait_until "work agent can ${verb} OperatorGroup ${OPERATOR_GROUP_NAME} (ClusterRole aggregated)" \
    equals yes work_sa_can "${WORK_SA}" "${verb}" "operatorgroups.operators.coreos.com/${OPERATOR_GROUP_NAME}"
  if [[ "${og_before}" != yes ]]; then
    [[ "$(work_sa_can "${WORK_SA}" "${verb}" operatorgroups.operators.coreos.com/some-other-operatorgroup)" == no ]] \
      || fail "work agent can ${verb} an OperatorGroup that is not the add-on's"
  fi
done
pass "work agent can update/delete OperatorGroup ${OPERATOR_GROUP_NAME} and no other"

# ---------------------------------------------------------------------------
log "4. Operator installs and its state reaches the hub"
wait_until "Subscription state is AtLatestKnown" equals AtLatestKnown subscription_field '{.status.state}'
wait_until "CSV phase is Succeeded" equals Succeeded csv_phase
installed_csv="$(subscription_field '{.status.installedCSV}')"
pass "installed CSV: ${installed_csv}"
wait_until "ManifestWork feedback state=AtLatestKnown" equals AtLatestKnown feedback_value state
wait_until "ManifestWork feedback installedCSV=${installed_csv}" equals "${installed_csv}" feedback_value installedCSV
wait_until "ManagedClusterAddOn Available=True" \
  equals True hub -n "${MANAGED_CLUSTER}" get managedclusteraddon "${ADDON_NAME}" \
    -o jsonpath='{.status.conditions[?(@.type=="Available")].status}'

# ---------------------------------------------------------------------------
log "5. cert-manager issues a Certificate"
wait_until "cert-manager CRDs are installed" spoke get crd certificates.cert-manager.io
# Retried because the cert-manager webhook can take a moment to start serving.
wait_until "Issuer and Certificate accepted by the webhook" apply_test_certificate
wait_until "Certificate is Ready" equals True certificate_ready
wait_until "TLS secret was created" spoke -n "${TEST_NS}" get secret e2e-cert-tls

# ---------------------------------------------------------------------------
log "6. Removing the add-on keeps the namespace and deletes everything else"
remove_addon
wait_until "ManagedClusterAddOn is removed" mca_gone
wait_until "ManifestWork is removed" no_addon_works
wait_until "Subscription ${SUBSCRIPTION_NAME} is deleted" subscription_gone
wait_until "OperatorGroup ${OPERATOR_GROUP_NAME} is deleted" operatorgroup_gone
wait_until "ClusterRole ${CLUSTERROLE_NAME} is deleted" clusterrole_gone
if [[ "${og_before}" != yes ]]; then
  wait_until "work agent can no longer create OperatorGroups" \
    equals no work_sa_can "${WORK_SA}" create operatorgroups.operators.coreos.com
fi
spoke get namespace "${OPERATOR_NS}" >/dev/null 2>&1 \
  || fail "namespace ${OPERATOR_NS} was deleted; it must be kept on removal"
pass "namespace ${OPERATOR_NS} is kept"

cleanup_operator
log "All e2e checks passed"
