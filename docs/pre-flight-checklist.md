# Pre-Flight Checklist

Complete these checks **before** installing the cert-manager add-on.

## 1. Hub access

- [ ] Connected to the hub cluster (not a managed cluster)
  ```bash
  oc whoami --show-server
  ```
- [ ] Cluster-admin on the hub
  ```bash
  oc auth can-i '*' '*' --all-namespaces
  ```

## 2. Add-on framework

- [ ] Add-on CRDs exist (part of ACM/MCE)
  ```bash
  oc get crd clustermanagementaddons.addon.open-cluster-management.io \
            managedclusteraddons.addon.open-cluster-management.io \
            addontemplates.addon.open-cluster-management.io
  ```
- [ ] Add-on manager is running
  ```bash
  oc get deployment -n open-cluster-management-hub cluster-manager-addon-manager-controller
  ```

## 3. Managed clusters

- [ ] Target clusters are joined and available
  ```bash
  oc get managedcluster
  ```
- [ ] Every managed cluster is ready for the operator. Enabling the add-on installs it on all clusters in the `global` ClusterSet at once; there is no per-cluster opt-in. Clusters without OLM v0 or the `redhat-operators` catalog will report a failed install.

## 4. Operator catalog on target clusters

Run per target cluster, with its own kubeconfig context.

- [ ] OLM v0 is available (the add-on does not support clusters with only OLM v1)
  ```bash
  oc --context=<managed-cluster-context> get crd subscriptions.operators.coreos.com clusterserviceversions.operators.coreos.com
  ```
- [ ] The package is available from a catalog
  ```bash
  oc --context=<managed-cluster-context> get packagemanifest openshift-cert-manager-operator
  ```
- [ ] The `stable-v1` channel exists (or the channel you will set in `CHANNEL`)
  ```bash
  oc --context=<managed-cluster-context> get packagemanifest openshift-cert-manager-operator \
    -o jsonpath='{.status.channels[*].name}'
  ```
- [ ] The default catalog is `redhat-operators` in `openshift-marketplace`
  ```bash
  oc --context=<managed-cluster-context> -n openshift-marketplace get catalogsource redhat-operators
  ```
- [ ] Disconnected clusters: the package is mirrored. If the mirrored catalog has another name, plan a second AddOnDeploymentConfig with that `CATALOG_SOURCE` for those clusters (see [deploy.md](deploy.md#other-subscription-settings-for-some-clusters)).

## 5. Hub resource conflicts

- [ ] No existing add-on with the same name
  ```bash
  oc get clustermanagementaddon cert-manager-addon            # expect NotFound
  ```

## 6. Existing cert-manager installs

- [ ] Check for existing installs on target clusters
  ```bash
  oc --context=<managed-cluster-context> get subscriptions.operators.coreos.com,csv -A | grep cert-manager
  ```
  The add-on creates OperatorGroup `cert-manager-operator` and Subscription `openshift-cert-manager-operator` in `cert-manager-operator` (the namespace is the AddOnDeploymentConfig's `agentInstallNamespace`; the package, channel and catalog are AddOnDeploymentConfig variables). An existing install is adopted only if it uses exactly those names in that namespace. Anything else (an OperatorGroup or Subscription with another name, as the OperatorHub console creates, or an install in another namespace) must be removed first, or OLM sees two OperatorGroups or two Subscriptions for the package. See [migration-guide.md](migration-guide.md).

## Ready to deploy

Continue with [deploy.md](deploy.md).
