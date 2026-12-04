# Deployment Guide

The add-on ships with MCE as the Technology Preview component `cert-manager-addon-preview`, disabled by default. Enabling the component installs the add-on on every managed cluster; disabling it removes it.

The commands below use the MCE namespace:

```bash
MCE_NS=$(oc get multiclusterengine multiclusterengine -o jsonpath='{.spec.targetNamespace}')
MCE_NS=${MCE_NS:-multicluster-engine}
```

Run [pre-flight-checklist.md](pre-flight-checklist.md) first.

## 1. Enable the component

```bash
oc patch multiclusterengine multiclusterengine --type=merge -p '{"spec":{"overrides":{"components":[{"name":"cert-manager-addon-preview","enabled":true}]}}}'
```

MCE then creates:

| Kind | Name |
|------|------|
| AddOnDeploymentConfig (in `$MCE_NS`) | `cert-manager-addon-config` |
| AddOnTemplate (cluster-scoped) | `cert-manager-addon-template` |
| ClusterManagementAddOn (cluster-scoped) | `cert-manager-addon` |

The ClusterManagementAddOn uses the same install strategy as managed-serviceaccount: the `global` Placement in `open-cluster-management-global-set` with rollout `All`. addon-manager creates the `cert-manager-addon` ManagedClusterAddOn in every managed cluster's namespace, and the operator is installed on all of them.

MCE reconciles these resources: don't edit them. Use a second AddOnDeploymentConfig for other settings (step 2).

## 2. Per-cluster settings (optional)

### Other Subscription settings for some clusters

The default config installs package `openshift-cert-manager-operator`, channel `stable-v1`, from `redhat-operators` in `openshift-marketplace`, with `installPlanApproval: Automatic`. For clusters that need something else (a mirrored catalog on disconnected clusters, or manual approval), create another AddOnDeploymentConfig and add it to those clusters' ManagedClusterAddOn, which addon-manager has already created. It replaces the default completely, so set `agentInstallNamespace` and all seven variables:

```bash
oc apply -f - <<EOF
apiVersion: addon.open-cluster-management.io/v1beta1
kind: AddOnDeploymentConfig
metadata:
  name: cert-manager-addon-config-mirror
  namespace: ${MCE_NS}
spec:
  agentInstallNamespace: cert-manager-operator
  customizedVariables:
    - name: OPERATOR_GROUP_NAME
      value: cert-manager-operator
    - name: SUBSCRIPTION_NAME
      value: openshift-cert-manager-operator
    - name: OPERATOR_PACKAGE
      value: openshift-cert-manager-operator
    - name: CHANNEL
      value: stable-v1
    - name: CATALOG_SOURCE
      value: <mirrored-catalog-name>
    - name: CATALOG_SOURCE_NAMESPACE
      value: openshift-marketplace
    - name: UPGRADE_APPROVAL
      value: Manual
EOF

oc patch managedclusteraddon cert-manager-addon -n <cluster-name> --type merge -p '{"spec":{"configs":[{"group":"addon.open-cluster-management.io","resource":"addondeploymentconfigs","name":"cert-manager-addon-config-mirror","namespace":"'"${MCE_NS}"'"}]}}'
```

`agentInstallNamespace` is the namespace the operator is installed in (default `cert-manager-operator`): the add-on framework creates that Namespace and puts the OperatorGroup and Subscription in it. Use a namespace **dedicated to the operator**, not a shared one such as `openshift-operators`. Always set it: if it is omitted the API defaults it to `open-cluster-management-agent-addon`.

With `UPGRADE_APPROVAL: Manual`, OLM leaves every InstallPlan pending, including the first install. Approve it on the managed cluster:

```bash
oc --context "$CTX" -n cert-manager-operator get installplan
oc --context "$CTX" -n cert-manager-operator patch installplan <name> --type=merge -p '{"spec":{"approved":true}}'
```

## 3. Monitor the install

```bash
watch -n 5 'oc get managedclusteraddon -A | grep cert-manager-addon'
```

`AVAILABLE: True` means the ManifestWork was applied. It does **not** mean the operator is installed yet. Use step 4 for that.

## 4. Verify the operator install

The Subscription state is reported back to the hub through ManifestWork feedback:

```bash
for cluster in $(oc get managedclusteraddon -A --no-headers | awk '$2=="cert-manager-addon"{print $1}'); do
  printf '%s: ' "$cluster"
  oc get manifestwork -n "$cluster" -l open-cluster-management.io/addon-name=cert-manager-addon -o json \
    | jq -r '[.items[].status.resourceStatus.manifests[]?
        | select(.resourceMeta.kind=="Subscription")
        | .statusFeedback.values[]? | "\(.name)=\(.fieldValue.string)"] | join(" ") | if . == "" then "no feedback yet" else . end'
done
```

Expected: `state=AtLatestKnown installedCSV=cert-manager-operator.v<version>` for every cluster. `UpgradePending` means an InstallPlan is waiting for approval.

To check a cluster directly:

```bash
CTX=<managed-cluster-context>

# Subscription, InstallPlan and CSV
oc --context "$CTX" -n cert-manager-operator get subscriptions.operators.coreos.com,installplan,csv

# Why a Subscription is not resolving
oc --context "$CTX" -n cert-manager-operator get subscriptions.operators.coreos.com openshift-cert-manager-operator \
  -o jsonpath='{.status.state}{"\n"}{range .status.conditions[*]}{.type}={.status}: {.message}{"\n"}{end}'

# cert-manager operand
oc --context "$CTX" -n cert-manager get pods
```

**The add-on is fully installed when:**
1. `ManagedClusterAddOn` shows `AVAILABLE: True`
2. The Subscription state is `AtLatestKnown`
3. The CSV in `cert-manager-operator` is `Succeeded`
4. cert-manager pods are running in `cert-manager`

## Remove the add-on

Disable the component:

```bash
oc patch multiclusterengine multiclusterengine --type=merge -p '{"spec":{"overrides":{"components":[{"name":"cert-manager-addon-preview","enabled":false}]}}}'
```

There is no per-cluster removal: addon-manager recreates a deleted ManagedClusterAddOn, because the `global` Placement selects every cluster.

The ManagedClusterAddOns and ManifestWorks are removed. Removing the add-on keeps the operator namespace (it carries `addon.open-cluster-management.io/deletion-orphan`) and deletes everything else the add-on created: the Subscription, the OperatorGroup and the work-agent ClusterRole. The add-on does not delete the cert-manager CRDs or Certificate objects. OLM does not delete the operator's CSV when its Subscription is deleted; to remove the operator completely:

```bash
oc --context "$CTX" -n cert-manager-operator delete csv --all
```

Use the namespace from `agentInstallNamespace` if a cluster uses another one.

## Development: install from this repository

To try a chart change on a hub without MCE packaging it (the component must be disabled):

```bash
helm template cert-manager-addon charts/cert-manager-addon --set global.namespace="${MCE_NS}" | oc apply -f -
# remove: delete the ClusterManagementAddOn first, wait for the ManagedClusterAddOns to go, then the rest
helm template cert-manager-addon charts/cert-manager-addon --set global.namespace="${MCE_NS}" | oc delete -f -
```

## Troubleshooting

| Symptom | Check |
|---------|-------|
| No ManagedClusterAddOn | The cluster must be in the `global` ClusterSet: `oc get placementdecision -n open-cluster-management-global-set -l cluster.open-cluster-management.io/placement=global` |
| ManagedClusterAddOn has no ManifestWork | `oc get managedclusteraddon cert-manager-addon -n <cluster> -o yaml` (conditions, `status.configReferences`) |
| ManifestWork not applied | `oc get manifestwork -n <cluster> -l open-cluster-management.io/addon-name=cert-manager-addon -o yaml` |
| Subscription spec shows `{{CHANNEL}}` or similar | The AddOnDeploymentConfig in use is missing that variable; a config referenced from the ManagedClusterAddOn must set all seven |
| Subscription not `AtLatestKnown` | Subscription conditions (step 4); package in the catalog: `oc --context "$CTX" get packagemanifest openshift-cert-manager-operator` |
| Subscription `UpgradePending` | `UPGRADE_APPROVAL` is `Manual`: approve the InstallPlan (step 2) |

Hub logs: `oc logs -n open-cluster-management-hub deploy/cluster-manager-addon-manager-controller`
