#!/usr/bin/env bash
# Step 3: a managed cluster whose klusterlet runs in hosted mode.
#
# Installs the add-on on a managed cluster whose klusterlet runs in hosted mode
# and checks that the work agent can manage the OperatorGroup through the
# add-on's aggregate-to-work ClusterRole.
#
# The cluster must already be imported in Hosted mode. On ACM that means a
# ManagedCluster annotated
#   import.open-cluster-management.io/klusterlet-deploy-mode: Hosted
#   import.open-cluster-management.io/hosting-cluster-name: <hosting cluster>
# plus an auto-import-secret holding its kubeconfig. See
# docs/deploy.md. This script imports nothing and creates no clusters.
#
# Required:
#   HOSTED_CLUSTER   ManagedCluster name of the hosted-mode cluster
#   HOSTED_CONTEXT   kubectl context for that cluster
# Tools: kubectl, helm.

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

HOSTED_CLUSTER="${HOSTED_CLUSTER:-}"
HOSTED_CONTEXT="${HOSTED_CONTEXT:-}"
[[ -n "${HOSTED_CLUSTER}" && -n "${HOSTED_CONTEXT}" ]] \
  || fail "set HOSTED_CLUSTER and HOSTED_CONTEXT to a cluster already imported in Hosted mode"

hosted() { kubectl --context "${HOSTED_CONTEXT}" "$@"; }

hosted_work() {
  hub -n "${HOSTED_CLUSTER}" get manifestwork \
    -l "open-cluster-management.io/addon-name=${ADDON_NAME}" -o jsonpath="$1"
}
hosted_sub() {
  hosted -n "${OPERATOR_NS}" get subscriptions.operators.coreos.com "${SUBSCRIPTION_NAME}" -o jsonpath="$1"
}
hosted_csv_phase() {
  local csv
  csv="$(hosted_sub '{.status.installedCSV}')"
  [[ -n "${csv}" ]] || return 1
  hosted -n "${OPERATOR_NS}" get csv "${csv}" -o jsonpath='{.status.phase}'
}
hosted_mca_available() {
  hub -n "${HOSTED_CLUSTER}" get managedclusteraddon "${ADDON_NAME}" \
    -o jsonpath='{.status.conditions[?(@.type=="Available")].status}'
}
hosted_mca_gone() { ! hub -n "${HOSTED_CLUSTER}" get managedclusteraddon "${ADDON_NAME}" >/dev/null 2>&1; }
hosted_no_works() { [[ -z "$(hosted_work '{.items[*].metadata.name}')" ]]; }

# ---------------------------------------------------------------------------
log "Checking ${HOSTED_CLUSTER} is imported in Hosted mode"
hub get managedcluster "${HOSTED_CLUSTER}" >/dev/null 2>&1 \
  || fail "ManagedCluster '${HOSTED_CLUSTER}' not found; import it in Hosted mode first"

mode="$(hub get managedcluster "${HOSTED_CLUSTER}" \
  -o jsonpath='{.metadata.annotations.import\.open-cluster-management\.io/klusterlet-deploy-mode}' 2>/dev/null)"
[[ "${mode}" == "Hosted" ]] \
  || fail "ManagedCluster '${HOSTED_CLUSTER}' has klusterlet-deploy-mode '${mode:-Default}', expected 'Hosted'"
pass "${HOSTED_CLUSTER} is imported in Hosted mode"

wait_until "ManagedCluster ${HOSTED_CLUSTER} is available" \
  equals True hub get managedcluster "${HOSTED_CLUSTER}" \
    -o jsonpath='{.status.conditions[?(@.type=="ManagedClusterConditionAvailable")].status}'

hosted cluster-info >/dev/null 2>&1 \
  || fail "cannot reach the hosted cluster with context '${HOSTED_CONTEXT}'"
hosted get crd subscriptions.operators.coreos.com >/dev/null 2>&1 \
  || fail "OLM v0 is not installed on ${HOSTED_CLUSTER}"
pass "hosted cluster reachable with OLM present"

# The hosted work agent acts on the managed cluster as a ServiceAccount the
# klusterlet creates there. Resolve it from the klusterlet itself rather than
# guessing, because both halves of the name vary:
#
#   - the namespace is the klusterlet's spec.namespace. clusteradm leaves it at
#     open-cluster-management-agent; ACM's import controller sets
#     open-cluster-management-<cluster>. Hard-coding either breaks the other.
#   - the ServiceAccount is klusterlet-<cluster>-work-sa or, where the
#     klusterlet is not per-cluster named, klusterlet-work-sa.
#
# Do not fall back to a "work-sa" suffix search. On a real cluster that is
# ambiguous twice over: governance-policy-framework-sa ends in "work-sa"
# (frameWORK-SA) wherever the GRC add-ons are installed, and a self-managed
# cluster also carries the default-mode klusterlet-work-sa. Picking the first
# match impersonates an unrelated identity and reports a misleading failure
# while the add-on is in fact working.
work_sa() {
  local ns name
  ns="$(hub get klusterlet -o jsonpath="{.items[?(@.spec.clusterName=='${HOSTED_CLUSTER}')].spec.namespace}" 2>/dev/null)"
  ns="${ns%% *}"
  [[ -n "${ns}" ]] || ns="open-cluster-management-agent"
  for name in "klusterlet-${HOSTED_CLUSTER}-work-sa" "klusterlet-work-sa"; do
    if hosted -n "${ns}" get serviceaccount "${name}" >/dev/null 2>&1; then
      echo "system:serviceaccount:${ns}:${name}"
      return
    fi
  done
}
work_sa_exists() { [[ -n "$(work_sa)" ]]; }
wait_until "hosted work agent ServiceAccount exists on ${HOSTED_CLUSTER}" work_sa_exists
WORK_SA="$(work_sa)"
pass "work agent identity: ${WORK_SA}"

can_manage_operatorgroups() {
  [[ "$(hosted auth can-i create operatorgroups.operators.coreos.com -n "${OPERATOR_NS}" --as="${WORK_SA}" 2>/dev/null)" == "yes" ]]
}

# ---------------------------------------------------------------------------
log "Applying the chart on the hub"
apply_chart

if can_manage_operatorgroups; then
  echo "    note: ${WORK_SA} can already manage OperatorGroups before opt-in; the RBAC check below proves less"
else
  pass "before opt-in, ${WORK_SA} cannot manage OperatorGroups"
fi

# ---------------------------------------------------------------------------
log "Opting ${HOSTED_CLUSTER} in"
hosted delete namespace "${OPERATOR_NS}" --ignore-not-found --wait=true --timeout="${TIMEOUT}s" >/dev/null
opt_in "${HOSTED_CLUSTER}"
wait_until "ManifestWork is applied" \
  contains True hosted_work '{.items[*].status.conditions[?(@.type=="Applied")].status}'

wait_until "${WORK_SA} can manage OperatorGroups (aggregated ClusterRole)" can_manage_operatorgroups
operatorgroup_exists() { [[ -n "$(hosted -n "${OPERATOR_NS}" get operatorgroup -o name 2>/dev/null)" ]]; }
wait_until "OperatorGroup was created on ${HOSTED_CLUSTER}" operatorgroup_exists
wait_until "Subscription state is AtLatestKnown" equals AtLatestKnown hosted_sub '{.status.state}'
wait_until "CSV phase is Succeeded" equals Succeeded hosted_csv_phase
wait_until "ManagedClusterAddOn Available=True" equals True hosted_mca_available

# ---------------------------------------------------------------------------
log "Opting ${HOSTED_CLUSTER} out"
hub -n "${HOSTED_CLUSTER}" delete managedclusteraddon "${ADDON_NAME}" --wait=false
wait_until "ManagedClusterAddOn is removed" hosted_mca_gone
wait_until "ManifestWork is removed" hosted_no_works
sleep 15
equals Succeeded hosted_csv_phase || fail "operator is no longer Succeeded after opt-out"
pass "operator kept on ${HOSTED_CLUSTER}"

log "All hosted-mode checks passed"
