# QE Scope: cert-manager Add-on

This file tracks QE test cases for the cert-manager add-on. Items 1–7 are in
the existing QE scope; item 8 below adds detach-time coverage.

## 8. Detach / hub migration

### Why

Item 7 ("Negative / edge") only covers failures at enable time. Customers
moving clusters to a new ACM hub (for example with Global Hub) need detach to
finish cleanly. If the add-on blocks or hangs a detach, it can't be used for
that scenario.

The add-on adds no finalizers and has no pre-delete hook, so it should not
block detach on its own. The known risk is the standard ManifestWork cleanup
finalizer when the managed cluster is offline. That is general add-on
framework behavior, but it still needs to be tested and documented.

### Setup

- ACM hub with at least one OpenShift managed cluster labeled
  `cert-manager=enabled`.
- `ManagedClusterAddOn` `cert-manager-addon` is `Available=True`.
- A test Issuer and Certificate are `Ready` on the managed cluster.

Before each run, record the add-on objects and their finalizers on the hub:

```bash
C=<cluster-name>
oc get managedclusteraddon cert-manager-addon -n "$C" -o jsonpath='{.metadata.finalizers}{"\n"}'
oc get manifestwork -n "$C" -l open-cluster-management.io/addon-name=cert-manager-addon \
  -o custom-columns=NAME:.metadata.name,FINALIZERS:.metadata.finalizers
```

### Scenarios

| ID | Scenario | Steps | Expected |
|----|----------|-------|----------|
| 8a | Detach, cluster online | `oc delete managedcluster "$C"` | ManagedCluster and namespace `$C` are gone within 10 minutes, with no manual finalizer removal |
| 8b | Detach, cluster offline | Stop the klusterlet or cut network to the cluster, then detach as in 8a | Detach completes, or a documented recovery step clears it. Record which object and finalizer held it, if any |
| 8c | Detach while the add-on is still installing or stuck | Detach before the add-on is `Available` (for example, with the catalog source unavailable) | Same as 8a. A failed install must not block detach |
| 8d | Global Hub migration, target hub has the add-on | Migrate the cluster to a hub that also has the add-on and the label | Source hub cleans up fully. Operator stays installed and the target hub's `ManagedClusterAddOn` becomes `Available=True` |
| 8e | Global Hub migration, target hub has no add-on | Migrate the cluster to a hub without the add-on | Detach completes. Record what happens to the operator after the old AppliedManifestWork is evicted |
| 8f | Disable on one cluster | `oc label managedcluster "$C" cert-manager-` | `ManagedClusterAddOn` is removed. Other add-ons in `open-cluster-management-agent-addon` keep running |

### Checks on the managed cluster

Run after each scenario (for 8d and 8e, after the AppliedManifestWork
eviction grace period):

```bash
# No AppliedManifestWork left from the old hub
oc get appliedmanifestwork | grep cert-manager-addon

# Add-on ClusterRole removed
oc get clusterrole open-cluster-management:cert-manager-addon:agent

# Nothing stuck terminating
oc get ns | grep Terminating

# Other add-ons unaffected (8f)
oc get pods -n open-cluster-management-agent-addon

# Record what is left behind
oc get subscription,operatorgroup -n open-cluster-management-agent-addon | grep cert-manager
oc get csv -A | grep cert-manager-operator

# Existing certificates still work
oc get crd | grep cert-manager.io
oc get certificate -A
```

### If detach hangs

Collect this from the hub and attach it to the bug:

```bash
oc get managedclusteraddon,manifestwork -n "$C" -o json | \
  jq '.items[] | {kind, name: .metadata.name, finalizers: .metadata.finalizers, deleting: .metadata.deletionTimestamp}'
oc get ns "$C" -o jsonpath='{.status.conditions}{"\n"}'
```

### Pass / fail

- **Pass:** every scenario completes without anyone removing finalizers by
  hand, the add-on leaves nothing behind on the hub, and existing
  Certificates stay `Ready`.
- **Fail:** any detach that only finishes after manually editing finalizers.
- Any expected leftovers on the managed cluster (for example the CSV, CRDs, or
  the cert-manager operand) must be listed in the add-on docs.
