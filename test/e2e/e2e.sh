#!/usr/bin/env bash
# Step 2: deploys the add-on end to end and checks that cert-manager actually
# installs and works on the managed cluster, then checks opt-out.
#
# Note: ManagedClusterAddOn Available=True only means the ManifestWork was
# applied. This add-on has no Deployment for the framework to health-check, so
# the test checks the OperatorPolicy, Subscription, CSV and a real Certificate.
#
# Needs: a hub + managed cluster with OLM and the policy add-ons, created by
# setup.sh. Tools: kubectl, helm, jq.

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
# up as a confusing timeout here. kind has no ACM CRDs, so this only reproduces
# on a real hub.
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

policy_compliance() {
  spoke -n "${POLICY_NS}" get operatorpolicy "${POLICY_NAME}" -o jsonpath='{.status.compliant}'
}

feedback_value() {
  work_jsonpath "{.items[*].status.resourceStatus.manifests[?(@.resourceMeta.kind==\"OperatorPolicy\")].statusFeedback.values[?(@.name==\"$1\")].fieldValue.string}"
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
policy_gone() { ! spoke -n "${POLICY_NS}" get operatorpolicy "${POLICY_NAME}" >/dev/null 2>&1; }

# ---------------------------------------------------------------------------
log "Pass with catalog source: ${CATALOG_SOURCE}"
case "${CATALOG_SOURCE}" in
  explicit|auto) ;;
  *) fail "CATALOG_SOURCE must be explicit or auto, got '${CATALOG_SOURCE}'" ;;
esac

# Start without the operator, so an earlier pass's install (kept on opt-out on
# purpose) cannot be adopted instead of resolving the catalog again.
if spoke get namespace "${OPERATOR_NS}" >/dev/null 2>&1; then
  spoke delete namespace "${OPERATOR_NS}" --wait=true --timeout="${TIMEOUT}s" >/dev/null
fi
pass "operator namespace ${OPERATOR_NS} is not present"

# ---------------------------------------------------------------------------
log "Applying the chart on the hub"
render_chart | hub apply -f -

if [[ "${USE_COMMUNITY_OPERATOR}" == "true" ]]; then
  # Find the OperatorPolicy in the template and point it at the community package.
  kinds="$(hub get addontemplate "${TEMPLATE_NAME}" -o jsonpath='{.spec.agentSpec.workload.manifests[*].kind}')"
  idx=0; found=""
  for k in ${kinds}; do
    if [[ "${k}" == "OperatorPolicy" ]]; then found="${idx}"; break; fi
    idx=$((idx + 1))
  done
  [[ -n "${found}" ]] || fail "no OperatorPolicy found in AddOnTemplate ${TEMPLATE_NAME}"
  path="/spec/agentSpec/workload/manifests/${found}/spec/subscription"
  if [[ "${CATALOG_SOURCE}" == "explicit" ]]; then
    source_value="${COMMUNITY_SOURCE}"; source_ns_value="${COMMUNITY_SOURCE_NS}"
  else
    # Same as the ACM installer's default render: empty strings, not omitted.
    source_value=""; source_ns_value=""
  fi
  # "add" also replaces a field left by an earlier pass.
  hub patch addontemplate "${TEMPLATE_NAME}" --type=json -p "[
    {\"op\":\"test\",\"path\":\"/spec/agentSpec/workload/manifests/${found}/kind\",\"value\":\"OperatorPolicy\"},
    {\"op\":\"replace\",\"path\":\"${path}/name\",\"value\":\"${COMMUNITY_PACKAGE}\"},
    {\"op\":\"replace\",\"path\":\"${path}/channel\",\"value\":\"${COMMUNITY_CHANNEL}\"},
    {\"op\":\"add\",\"path\":\"${path}/source\",\"value\":\"${source_value}\"},
    {\"op\":\"add\",\"path\":\"${path}/sourceNamespace\",\"value\":\"${source_ns_value}\"},
    {\"op\":\"add\",\"path\":\"${path}/startingCSV\",\"value\":\"\"}
  ]"
  pass "OperatorPolicy set to ${COMMUNITY_PACKAGE}/${COMMUNITY_CHANNEL}, source='${source_value}' sourceNamespace='${source_ns_value}'"
fi

# ---------------------------------------------------------------------------
log "Before opt-in: add-on must not be installed"
hub label managedcluster "${MANAGED_CLUSTER}" cert-manager- >/dev/null 2>&1 || true
sleep 10
mca_gone || fail "ManagedClusterAddOn exists before the cluster was labeled"
pass "no ManagedClusterAddOn without the cert-manager=enabled label"

# ---------------------------------------------------------------------------
log "Opting ${MANAGED_CLUSTER} in"
hub label managedcluster "${MANAGED_CLUSTER}" cert-manager=enabled --overwrite

wait_until "Placement selects ${MANAGED_CLUSTER}" \
  contains "${MANAGED_CLUSTER}" hub -n "${PLACEMENT_NS}" get placementdecisions \
    -l "cluster.open-cluster-management.io/placement=${PLACEMENT_NAME}" \
    -o jsonpath='{.items[*].status.decisions[*].clusterName}'

wait_until "ManagedClusterAddOn is created automatically" \
  hub -n "${MANAGED_CLUSTER}" get managedclusteraddon "${ADDON_NAME}"

wait_until "ManifestWork is applied" \
  contains True work_jsonpath '{.items[*].status.conditions[?(@.type=="Applied")].status}'

# ---------------------------------------------------------------------------
log "Checking the operator install on the managed cluster"
wait_until "OperatorPolicy exists in ${POLICY_NS}" \
  spoke -n "${POLICY_NS}" get operatorpolicy "${POLICY_NAME}"

# The AddOnDeploymentConfig supplies UPGRADE_APPROVAL. If the config is not
# wired to the ClusterManagementAddOn the framework applies the manifest with
# the placeholder intact and the OperatorPolicy enum rejects it, so assert the
# resolved value rather than just that the policy exists.
upgrade_approval() {
  spoke -n "${POLICY_NS}" get operatorpolicy "${POLICY_NAME}" -o jsonpath='{.spec.upgradeApproval}'
}
wait_until "OperatorPolicy upgradeApproval resolved to ${EXPECTED_UPGRADE_APPROVAL}" \
  equals "${EXPECTED_UPGRADE_APPROVAL}" upgrade_approval

# `kubectl get <kind>` exits 0 with empty output when nothing matches, so a
# bare `get operatorgroup` would pass before any OperatorGroup exists. Require
# non-empty output instead.
operatorgroup_exists() {
  [[ -n "$(spoke -n "${OPERATOR_NS}" get operatorgroup -o name 2>/dev/null)" ]]
}
wait_until "OperatorGroup was created in ${OPERATOR_NS}" operatorgroup_exists

if [[ "${USE_COMMUNITY_OPERATOR}" == "true" ]]; then
  # In auto mode nothing names this catalog, so the policy controller found it.
  wait_until "Subscription uses catalog ${COMMUNITY_SOURCE_NS}/${COMMUNITY_SOURCE} (${CATALOG_SOURCE})" \
    equals "${COMMUNITY_SOURCE_NS}/${COMMUNITY_SOURCE}" \
      subscription_field '{.spec.sourceNamespace}/{.spec.source}'
fi

wait_until "Subscription state is AtLatestKnown" \
  equals AtLatestKnown subscription_field '{.status.state}'

wait_until "CSV phase is Succeeded" equals Succeeded csv_phase

wait_until "OperatorPolicy is Compliant" equals Compliant policy_compliance

# ---------------------------------------------------------------------------
log "Checking status reported back to the hub"
wait_until "ManifestWork feedback compliant=Compliant" equals Compliant feedback_value compliant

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
hub label managedcluster "${MANAGED_CLUSTER}" cert-manager-

wait_until "ManagedClusterAddOn is removed" mca_gone
wait_until "ManifestWork is removed" no_addon_works
wait_until "OperatorPolicy is removed from the managed cluster" policy_gone

# Opting out must not uninstall cert-manager: the namespace is orphaned on
# purpose, and deleting an OperatorPolicy leaves the Subscription and CSV.
sleep 15
ns_uid_after="$(spoke get namespace "${OPERATOR_NS}" -o jsonpath='{.metadata.uid}' 2>/dev/null || true)"
[[ "${ns_uid_after}" == "${ns_uid_before}" ]] \
  || fail "namespace ${OPERATOR_NS} was deleted on opt-out"
pass "namespace ${OPERATOR_NS} was kept"

equals Succeeded csv_phase || fail "operator CSV ${csv_before} is no longer Succeeded after opt-out"
pass "operator CSV ${csv_before} is still installed"

equals True certificate_ready || fail "existing Certificate is no longer Ready after opt-out"
pass "existing Certificate is still Ready"

spoke -n "${POLICY_NS}" get role,rolebinding cert-manager-addon-operatorpolicy-manager >/dev/null \
  || fail "work agent Role/RoleBinding was deleted on opt-out (removal could hang)"
pass "work agent Role and RoleBinding were kept"

spoke delete namespace "${TEST_NS}" --wait=false

log "All e2e checks passed"
