# Deployment Guide

Copy-paste commands to deploy the cert-manager add-on from this repository's chart. When the add-on is shipped by the ACM installer, MCH applies the same resources and you only need steps 1, 4 and 5.

## Prerequisites

```bash
# Connected to the hub
oc whoami --show-server

# Managed clusters are available
oc get managedcluster

# Policy add-ons are running on target clusters (ACM enables them by default)
oc get managedclusteraddon -A | grep config-policy-controller
```

Run [pre-flight-checklist.md](pre-flight-checklist.md) first.

## 1. Opt clusters in

```bash
oc label managedcluster <cluster-name> cert-manager=enabled
```

## 2. Install the add-on on the hub

```bash
helm template cert-manager-addon charts/cert-manager-addon | oc apply -f -
```

This creates, in `open-cluster-management` unless noted:

| Kind | Name |
|------|------|
| ManagedClusterSetBinding | `global` |
| Placement | `cert-manager-placement` |
| AddOnTemplate (cluster-scoped) | `cert-manager-addon-template` |
| ClusterManagementAddOn (cluster-scoped) | `cert-manager-addon` |

## 3. Check cluster selection

```bash
oc get placementdecision -n open-cluster-management \
  -l cluster.open-cluster-management.io/placement=cert-manager-placement \
  -o jsonpath='{range .items[*].status.decisions[*]}{.clusterName}{"\n"}{end}'
```

Expected: the clusters labeled `cert-manager=enabled`.

## 4. Monitor the rollout

```bash
watch -n 5 'oc get managedclusteraddon -A | grep cert-manager-addon'
```

The rollout is progressive: 2 clusters at a time. `AVAILABLE: True` means the ManifestWork was applied. It does **not** mean the operator is installed yet. Use step 5 for that.

## 5. Verify the operator install

The OperatorPolicy compliance is reported back to the hub through ManifestWork feedback:

```bash
for cluster in $(oc get managedclusteraddon -A --no-headers | awk '$2=="cert-manager-addon"{print $1}'); do
  printf '%s: ' "$cluster"
  oc get manifestwork -n "$cluster" -l open-cluster-management.io/addon-name=cert-manager-addon -o json \
    | jq -r '[.items[].status.resourceStatus.manifests[]?
        | select(.resourceMeta.kind=="OperatorPolicy")
        | .statusFeedback.values[]? | select(.name=="compliant") | .fieldValue.string] | first // "no feedback yet"'
done
```

Expected: `Compliant` for every cluster.

To check a cluster directly:

```bash
CTX=<managed-cluster-context>

# Policy state and messages
oc --context "$CTX" -n open-cluster-management-policies get operatorpolicy openshift-cert-manager-operator \
  -o jsonpath='{.status.compliant}{"\n"}{range .status.conditions[*]}{.type}: {.message}{"\n"}{end}'

# Subscription and CSV
oc --context "$CTX" -n cert-manager-operator get subscriptions.operators.coreos.com,csv

# cert-manager operand
oc --context "$CTX" -n cert-manager get pods
```

**The add-on is fully installed when:**
1. `ManagedClusterAddOn` shows `AVAILABLE: True`
2. The OperatorPolicy is `Compliant`
3. The CSV in `cert-manager-operator` is `Succeeded`
4. cert-manager pods are running in `cert-manager`

## Remove the add-on from one cluster

```bash
oc label managedcluster <cluster-name> cert-manager-
```

The ManagedClusterAddOn, ManifestWork and OperatorPolicy are removed. The operator, the `cert-manager-operator` namespace, the cert-manager CRDs and existing Certificates stay on the cluster. The Role and RoleBindings `cert-manager-addon-operatorpolicy-manager` in `open-cluster-management-policies` also stay, so the work agent never loses the permission it needs to remove the OperatorPolicy.

## Remove the add-on from the hub

```bash
oc delete clustermanagementaddon cert-manager-addon
oc get managedclusteraddon -A | grep cert-manager-addon   # wait until empty
oc delete addontemplate cert-manager-addon-template
oc delete addondeploymentconfig cert-manager-addon-config -n open-cluster-management
oc delete placement cert-manager-placement -n open-cluster-management
```

The `global` ManagedClusterSetBinding is left in place on purpose: other add-ons (for example mtv-operator) use it for their Placements in `open-cluster-management`.

To also uninstall the operator from a managed cluster:

```bash
oc --context "$CTX" -n cert-manager-operator delete subscriptions.operators.coreos.com --all
oc --context "$CTX" -n cert-manager-operator delete csv --all
```

## Troubleshooting

| Symptom | Check |
|---------|-------|
| Placement selects no clusters | Cluster label `cert-manager=enabled`; `oc get managedclustersetbinding global -n open-cluster-management` |
| No ManagedClusterAddOn | `oc get clustermanagementaddon cert-manager-addon -o yaml` (installStrategy, rollout status) |
| ManifestWork not applied | `oc get manifestwork -n <cluster> -l open-cluster-management.io/addon-name=cert-manager-addon -o yaml` |
| OperatorPolicy `NonCompliant` | Policy conditions (step 5); package in a catalog: `oc --context "$CTX" get packagemanifest openshift-cert-manager-operator` |

Hub logs: `oc logs -n open-cluster-management-hub deploy/cluster-manager-addon-manager-controller`
