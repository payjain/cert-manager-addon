# Migrating to the cert-manager Add-on

This guide covers migrating managed clusters that already have cert-manager
installed (manually, via Policy, or via Helm) to the cert-manager add-on.

The add-on installs `openshift-cert-manager-operator` with OperatorGroup
`cert-manager-operator` and Subscription `openshift-cert-manager-operator` in
the `cert-manager-operator` namespace, the standard namespace for the Red Hat
operator. Existing Certificate resources are preserved throughout the
migration because CRDs are not removed.

## 1. Pre-Migration Assessment

Run these commands **on each managed cluster** (or via hub with `--context`):

```bash
# Check for existing cert-manager Subscriptions
oc get subscriptions.operators.coreos.com -A | grep cert-manager

# Check for installed CSVs
oc get csv -A | grep cert-manager

# Check which namespace the operator runs in
oc get pods -A | grep cert-manager

# Check for existing Certificates (these will be preserved)
oc get certificates -A
oc get issuers -A
oc get clusterissuers
```

Record the existing Subscription namespace and CSV name for each cluster.

- **Existing install in `cert-manager-operator` with exactly those names:**
  the add-on adopts the OperatorGroup and Subscription, so no removal is
  needed. Verify this on a test cluster before migrating a fleet.
- **Any other existing install** (an OperatorGroup or Subscription with a
  different name, as the OperatorHub console creates, or an install in another
  namespace such as `openshift-operators`): remove it first, as below.
  Otherwise OLM sees two OperatorGroups in the namespace, or two Subscriptions
  for the package, and stops resolving.

## 2. Migration Path A: Manual / Direct Installation

Use this path when cert-manager was installed directly via `oc apply`,
OperatorHub UI, or Helm chart (no ACM Policy managing it).

### Step 1: Remove the existing Subscription (per managed cluster)

Skip this step only if the existing install already uses the add-on's names
in `cert-manager-operator`. If it is in `cert-manager-operator` under other
names, also delete its OperatorGroup:
`oc --context=$CLUSTER_CTX delete operatorgroup -n cert-manager-operator <name>`.

```bash
CLUSTER_CTX="<managed-cluster-context>"
EXISTING_NS="<namespace-where-subscription-exists>"  # e.g., openshift-operators

# Delete the Subscription (stops OLM from managing upgrades)
oc --context=$CLUSTER_CTX delete subscriptions.operators.coreos.com -n $EXISTING_NS \
  openshift-cert-manager-operator

# Delete the CSV (removes the operator Deployment, but keeps CRDs)
CSV_NAME=$(oc --context=$CLUSTER_CTX get csv -n $EXISTING_NS \
  -o name | grep cert-manager)
oc --context=$CLUSTER_CTX delete $CSV_NAME -n $EXISTING_NS
```

### Step 2: Verify CRDs and Certificates remain

```bash
# CRDs should still exist
oc --context=$CLUSTER_CTX get crd certificates.cert-manager.io

# Existing Certificates should still show their last-known status
oc --context=$CLUSTER_CTX get certificates -A
```

### Step 3: Enable the add-on (on hub)

The add-on rolls out to **every** managed cluster at once (the `global` Placement, as for managed-serviceaccount). Finish steps 1 and 2 on all clusters that have an existing install before you enable it.

```bash
# Enable the MCE component (or, standalone: helm template ... | oc apply -f -)

# Verify the add-on is applied on a cluster (AVAILABLE=True)
oc get managedclusteraddon -n <cluster-name> cert-manager-addon
```

### Step 4: Wait for the add-on operator to reconcile

The new operator installation picks up existing CRDs and Certificate
resources. No re-issuance occurs unless certificates are near expiry.

## 3. Migration Path B: Policy-Based Installation

Use this path when cert-manager is deployed via an ACM Policy that creates
and enforces a Subscription on managed clusters.

### Step 1: Disable the Policy (on hub)

```bash
# Option A: Set the Policy to inform-only (stops enforcement)
oc patch policy <cert-manager-policy-name> -n <policy-namespace> \
  --type merge -p '{"spec":{"remediationAction":"inform"}}'

# Option B: Delete the Policy entirely
oc delete policy <cert-manager-policy-name> -n <policy-namespace>
```

If using a PolicySet or PlacementBinding, remove those as well:

```bash
oc delete placementbinding <binding-name> -n <policy-namespace>
```

### Step 2: Remove existing Subscriptions on managed clusters

After the Policy is disabled, remove the Subscription and CSV from each
managed cluster (same commands as Path A, Step 1).

ManagedCluster resource names do not always match kubeconfig context names.
Build an explicit mapping before running the cleanup loop:

```bash
# Build a cluster-name → kubeconfig-context mapping.
# Replace the context values with the actual context names from your kubeconfig.
declare -A CLUSTER_CTX_MAP=(
  ["cluster1"]="cluster1-context"
  ["cluster2"]="cluster2-context"
  # Add one entry per managed cluster
)

EXISTING_NS="openshift-operators"  # adjust if your Policy used a different namespace

for cluster in "${!CLUSTER_CTX_MAP[@]}"; do
  ctx="${CLUSTER_CTX_MAP[$cluster]}"
  echo "=== $cluster (context: $ctx) ==="
  oc --context=$ctx delete subscriptions.operators.coreos.com -n $EXISTING_NS \
    openshift-cert-manager-operator --ignore-not-found
  CSV=$(oc --context=$ctx get csv -n $EXISTING_NS -o name 2>/dev/null | grep cert-manager)
  [ -n "$CSV" ] && oc --context=$ctx delete $CSV -n $EXISTING_NS
done
```

### Step 3: Enable the add-on (on hub)

Enable the MCE component once the Policy is disabled and steps 1 and 2 are done on every cluster. The add-on rolls out to all managed clusters; there is no per-cluster selection.

## 4. Post-Migration Verification

Run after the add-on reports AVAILABLE=True.

```bash
CLUSTER_CTX="<managed-cluster-context>"

# Verify no duplicate Subscriptions
oc --context=$CLUSTER_CTX get subscriptions.operators.coreos.com -A | grep cert-manager
# Should show exactly ONE Subscription, in cert-manager-operator

# Verify the Subscription is AtLatestKnown
oc --context=$CLUSTER_CTX -n cert-manager-operator \
  get subscriptions.operators.coreos.com openshift-cert-manager-operator -o jsonpath='{.status.state}{"\n"}'

# Verify exactly one OperatorGroup in cert-manager-operator
oc --context=$CLUSTER_CTX get operatorgroup -n cert-manager-operator

# Verify CSV is Succeeded
oc --context=$CLUSTER_CTX get csv -n cert-manager-operator | grep cert-manager
# Phase should be "Succeeded"

# Verify operator pods are running
oc --context=$CLUSTER_CTX get pods -A | grep cert-manager

# Verify existing Certificates are still valid
oc --context=$CLUSTER_CTX get certificates -A \
  -o custom-columns='NAMESPACE:.metadata.namespace,NAME:.metadata.name,READY:.status.conditions[?(@.type=="Ready")].status'
# All should show READY=True

# Verify Issuers are intact
oc --context=$CLUSTER_CTX get issuers -A
oc --context=$CLUSTER_CTX get clusterissuers
```

On the hub, verify via ManifestWork feedback:

```bash
oc get manifestwork -n <cluster-name> -l open-cluster-management.io/addon-name=cert-manager-addon \
  -o json | jq '.items[].status.resourceStatus.manifests[]
    | select(.resourceMeta.kind=="Subscription")
    | .statusFeedback.values'
# state should be "AtLatestKnown"
```

## 5. Rollback

If the migration fails, revert to the previous installation method.

### Step 1: Remove the add-on (on hub)

The add-on cannot be removed from a single cluster: addon-manager recreates a deleted ManagedClusterAddOn. Disable the MCE component (or, standalone, delete the ClusterManagementAddOn), which removes it from all clusters:

```bash
oc delete clustermanagementaddon cert-manager-addon   # standalone install only
```

### Step 2: Wait for cleanup

```bash
# Verify ManagedClusterAddOn is removed
oc get managedclusteraddon -n <cluster-name> cert-manager-addon
# Should return "not found" after 1-2 minutes
```

### Step 3: Re-apply the original installation

Removing the add-on keeps the `cert-manager-operator` namespace and deletes
the add-on's Subscription and OperatorGroup; the cert-manager CRDs and
Certificate objects are not deleted. If the original install used a different
namespace, delete the CSV left in `cert-manager-operator` first to avoid a
duplicate operator.

```bash
CLUSTER_CTX="<managed-cluster-context>"
ORIGINAL_NS="openshift-operators"  # use your original namespace

# Re-create the Subscription
oc --context=$CLUSTER_CTX apply -f <your-original-subscription.yaml>

# Or re-enable the Policy (if using Path B)
oc patch policy <cert-manager-policy-name> -n <policy-namespace> \
  --type merge -p '{"spec":{"remediationAction":"enforce"}}'
```

Existing CRDs and Certificate resources are not affected by this rollback.
The restored operator will resume reconciling them.
