#!/usr/bin/env bash
# Creates a kind cluster that acts as an OCM hub and registers itself as a
# managed cluster, then installs OLM so Subscriptions can be resolved.
#
# Needs: kind, kubectl, clusteradm, helm, curl.

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

OLM_VERSION="${OLM_VERSION:-v0.46.0}"

log "Creating kind cluster ${KIND_CLUSTER}"
if kind get clusters | grep -qx "${KIND_CLUSTER}"; then
  echo "    already exists, reusing it"
else
  kind create cluster --name "${KIND_CLUSTER}" --wait 120s
fi

log "Installing OCM hub"
clusteradm init --wait --context "${HUB_CONTEXT}"

log "Registering ${MANAGED_CLUSTER} with the hub"
if hub get managedcluster "${MANAGED_CLUSTER}" >/dev/null 2>&1; then
  echo "    already registered"
else
  # The printed join line starts with os.Args[0] (a full path on Windows), so
  # read the token and API server from it instead of running it as is.
  token_out="$(clusteradm get token --context "${HUB_CONTEXT}" | tr -d '\r')"
  hub_token="$(sed -n 's/.* join --hub-token \([^ ]*\) .*/\1/p' <<<"${token_out}")"
  hub_api="$(sed -n 's/.* --hub-apiserver \([^ ]*\) .*/\1/p' <<<"${token_out}")"
  [[ -n "${hub_token}" && -n "${hub_api}" ]] || fail "could not read the join token from: ${token_out}"
  # The hub address in a kind kubeconfig is localhost, which does not work from
  # inside the cluster, so use the internal endpoint instead.
  clusteradm join --hub-token "${hub_token}" --hub-apiserver "${hub_api}" \
    --cluster-name "${MANAGED_CLUSTER}" --wait --force-internal-endpoint-lookup \
    --context "${SPOKE_CONTEXT}"
fi
clusteradm accept --clusters "${MANAGED_CLUSTER}" --wait --context "${HUB_CONTEXT}"
wait_until "ManagedCluster ${MANAGED_CLUSTER} is available" \
  equals True hub get managedcluster "${MANAGED_CLUSTER}" \
    -o jsonpath='{.status.conditions[?(@.type=="ManagedClusterConditionAvailable")].status}'

log "Installing OLM ${OLM_VERSION}"
if spoke get crd subscriptions.operators.coreos.com >/dev/null 2>&1; then
  echo "    already installed"
else
  base="https://github.com/operator-framework/operator-lifecycle-manager/releases/download/${OLM_VERSION}"
  spoke create -f "${base}/crds.yaml"
  spoke wait --for=condition=Established -f "${base}/crds.yaml" --timeout=120s
  spoke create -f "${base}/olm.yaml"
fi
spoke -n olm rollout status deploy/olm-operator --timeout="${TIMEOUT}s"
spoke -n olm rollout status deploy/catalog-operator --timeout="${TIMEOUT}s"
if [[ "${USE_COMMUNITY_OPERATOR}" == "true" ]]; then
  wait_until "CatalogSource ${COMMUNITY_SOURCE} is ready" \
    equals READY spoke -n "${COMMUNITY_SOURCE_NS}" get catalogsource "${COMMUNITY_SOURCE}" \
      -o jsonpath='{.status.connectionState.lastObservedState}'
fi

log "Installing the policy add-ons (OperatorPolicy support)"
# The add-on installs cert-manager through an OperatorPolicy, which the
# config-policy-controller enforces. ACM enables these add-ons by default.
clusteradm install hub-addon --names governance-policy-framework --context "${HUB_CONTEXT}"
clusteradm addon enable --names governance-policy-framework,config-policy-controller \
  --clusters "${MANAGED_CLUSTER}" --context "${HUB_CONTEXT}"
wait_until "OperatorPolicy CRD is installed on ${MANAGED_CLUSTER}" \
  spoke get crd operatorpolicies.policy.open-cluster-management.io
wait_until "config-policy-controller is available" \
  equals True hub -n "${MANAGED_CLUSTER}" get managedclusteraddon config-policy-controller \
    -o jsonpath='{.status.conditions[?(@.type=="Available")].status}'

# config-policy-controller only reconciles OperatorPolicy when started with
# --enable-operator-policy=true, and it only watches open-cluster-management-policies
# in that mode. The flag defaults to false upstream; clusteradm sets it from
# v1.4.0 on (config-policy-controller v0.20.x). With an older clusteradm the
# CRD is installed but nothing acts on the policy, and the run fails much later
# with an unexplained timeout waiting for the Subscription. Fail fast instead.
cpc_args="$(spoke -n open-cluster-management-agent-addon get deploy config-policy-controller \
  -o jsonpath='{.spec.template.spec.containers[0].args}' 2>/dev/null || true)"
case "${cpc_args}" in
  *--enable-operator-policy=true*)
    pass "config-policy-controller has --enable-operator-policy=true"
    ;;
  *)
    fail "config-policy-controller was deployed without --enable-operator-policy=true, so the
    OperatorPolicy will never be reconciled. This needs clusteradm v1.4.0 or newer
    (yours: $(clusteradm version 2>/dev/null | sed -n 's/.*version[[:space:]]*:\(.*\)/\1/p' | head -1)).
    Args: ${cpc_args}"
    ;;
esac
# The template puts the OperatorPolicy in this namespace, as mtv-operator does.
spoke create namespace "${POLICY_NS}" --dry-run=client -o yaml | spoke apply -f -

log "Setup done"
