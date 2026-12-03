#!/usr/bin/env bash
# Step 0: check that the target hub can run this suite, before anything is
# applied. Nothing is created.
#
# Replaces the old kind-provisioning setup: against a real ACM/MCE hub the
# cluster, OLM and the operator catalog already exist, so the useful thing is
# to confirm they are what the add-on needs and fail fast with a clear reason
# if not.

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

log "Hub: ${HUB_CONTEXT}"
hub cluster-info >/dev/null 2>&1 || fail "cannot reach the hub with context '${HUB_CONTEXT}'"
pass "hub is reachable"

mch="$(hub get multiclusterhub -A -o jsonpath='{.items[0].status.currentVersion}' 2>/dev/null || true)"
mce="$(hub get multiclusterengine -o jsonpath='{.items[0].status.currentVersion}' 2>/dev/null || true)"
[[ -n "${mch}${mce}" ]] || fail "no MultiClusterHub or MultiClusterEngine found; this is not an ACM/MCE hub"
pass "ACM/MCE present (MCH='${mch:-none}' MCE='${mce:-none}')"

log "Add-on framework"
for crd in clustermanagementaddons.addon.open-cluster-management.io \
           addontemplates.addon.open-cluster-management.io \
           addondeploymentconfigs.addon.open-cluster-management.io \
           managedclusteraddons.addon.open-cluster-management.io; do
  hub get crd "${crd}" >/dev/null 2>&1 || fail "missing CRD ${crd}"
done
pass "ClusterManagementAddOn, AddOnTemplate, AddOnDeploymentConfig and ManagedClusterAddOn CRDs present"

log "Managed cluster ${MANAGED_CLUSTER}"
hub get managedcluster "${MANAGED_CLUSTER}" >/dev/null 2>&1 \
  || fail "ManagedCluster '${MANAGED_CLUSTER}' not found on the hub"
avail="$(hub get managedcluster "${MANAGED_CLUSTER}" \
  -o jsonpath='{.status.conditions[?(@.type=="ManagedClusterConditionAvailable")].status}' 2>/dev/null)"
[[ "${avail}" == "True" ]] || fail "ManagedCluster '${MANAGED_CLUSTER}' is not Available (got '${avail:-unknown}')"
pass "ManagedCluster ${MANAGED_CLUSTER} is Available"

log "OLM on ${MANAGED_CLUSTER}"
spoke get crd subscriptions.operators.coreos.com >/dev/null 2>&1 \
  || fail "OLM v0 is not installed on the managed cluster; the add-on installs through an OLM Subscription"
pass "OLM v0 is present"
if spoke get crd clusterextensions.olm.operatorframework.io >/dev/null 2>&1; then
  echo "    note: OLM v1 is also present; the add-on does not use it"
fi

log "Operator catalog"
cat_src="$(spoke get packagemanifest "${OPERATOR_PACKAGE}" -n "${CATALOG_SOURCE_NS}" \
  -o jsonpath='{.status.catalogSource}' 2>/dev/null || true)"
[[ -n "${cat_src}" ]] \
  || fail "package '${OPERATOR_PACKAGE}' not found in ${CATALOG_SOURCE_NS}; check the catalog on the managed cluster"
channels="$(spoke get packagemanifest "${OPERATOR_PACKAGE}" -n "${CATALOG_SOURCE_NS}" \
  -o jsonpath='{range .status.channels[*]}{.name}{" "}{end}' 2>/dev/null)"
grep -qw "${OPERATOR_CHANNEL}" <<<"${channels}" \
  || fail "channel '${OPERATOR_CHANNEL}' not offered by ${OPERATOR_PACKAGE}; available: ${channels}"
pass "${OPERATOR_PACKAGE} available from '${cat_src}', channel '${OPERATOR_CHANNEL}'"

log "Conflicting cert-manager install"
if spoke get ns "${OPERATOR_NS}" >/dev/null 2>&1; then
  subs="$(spoke -n "${OPERATOR_NS}" get subscriptions.operators.coreos.com -o name 2>/dev/null | wc -l | tr -d ' ')"
  ogs="$(spoke -n "${OPERATOR_NS}" get operatorgroup -o name 2>/dev/null | wc -l | tr -d ' ')"
  echo "    note: namespace ${OPERATOR_NS} already exists (${subs} Subscription(s), ${ogs} OperatorGroup(s))"
  echo "    the add-on adopts an install only under its own names; see docs/migration-guide.md"
else
  pass "no existing ${OPERATOR_NS} namespace"
fi

log "Preflight passed"
