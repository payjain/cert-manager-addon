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
- [ ] Target clusters are labeled
  ```bash
  oc get managedcluster -l cert-manager=enabled
  # To opt a cluster in:
  oc label managedcluster <cluster-name> cert-manager=enabled
  ```

## 4. Policy add-ons on target clusters

The add-on installs the operator through an OperatorPolicy, which the GRC config-policy-controller enforces.

- [ ] `config-policy-controller` is available on every target cluster
  ```bash
  oc get managedclusteraddon -A | grep config-policy-controller
  ```
- [ ] OperatorPolicy CRD exists on target clusters
  ```bash
  oc --context=<managed-cluster-context> get crd operatorpolicies.policy.open-cluster-management.io
  ```
- [ ] Policy namespace exists on target clusters
  ```bash
  oc --context=<managed-cluster-context> get namespace open-cluster-management-policies
  ```

## 5. Operator catalog on target clusters

Run per target cluster, with its own kubeconfig context.

- [ ] OLM v0 is available (the add-on does not support clusters with only OLM v1)
  ```bash
  oc --context=<managed-cluster-context> get crd subscriptions.operators.coreos.com clusterserviceversions.operators.coreos.com
  ```
- [ ] The package is available from a catalog
  ```bash
  oc --context=<managed-cluster-context> get packagemanifest openshift-cert-manager-operator
  ```
- [ ] The `stable-v1` channel exists
  ```bash
  oc --context=<managed-cluster-context> get packagemanifest openshift-cert-manager-operator \
    -o jsonpath='{.status.channels[*].name}'
  ```
- [ ] Disconnected clusters: the package is mirrored. The catalog name does not matter; the policy finds the catalog that has the package.

## 6. Hub resource conflicts

- [ ] No existing add-on with the same name
  ```bash
  oc get clustermanagementaddon cert-manager-addon            # expect NotFound
  oc get placement cert-manager-placement -n open-cluster-management  # expect NotFound
  ```

## 7. Existing cert-manager installs

- [ ] Check for existing installs on target clusters
  ```bash
  oc --context=<managed-cluster-context> get subscriptions.operators.coreos.com,csv -A | grep cert-manager
  ```
  An existing install in `cert-manager-operator` is expected to be taken over by the OperatorPolicy. Installs in any other namespace must be removed first. See [migration-guide.md](migration-guide.md).

## Ready to deploy

Continue with [deploy.md](deploy.md).
