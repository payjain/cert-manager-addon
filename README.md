# cert-manager-addon

OCM add-on that installs the **OpenShift cert-manager operator** on selected managed clusters through the template add-on framework, for fleet-wide certificate lifecycle management.

The add-on is a Helm chart with no container image of its own. It is packaged so the MCE installer (backplane-operator) can ship it as a toggleable component, in the same shape as the managed-serviceaccount add-on.

**Status: Technology Preview.** In MCE the component is named `cert-manager-addon-preview` and is disabled by default. The chart directory keeps the name `cert-manager-addon`, so it does not move when the component reaches GA.

## How it works

```
Hub (namespace open-cluster-management; the MCE namespace when shipped by MCE)
├── ClusterManagementAddOn  cert-manager-addon
│   ├── defaultConfigs → AddOnTemplate cert-manager-addon-template
│   ├── defaultConfigs → AddOnDeploymentConfig cert-manager-addon-config
│   └── installStrategy → Placement global (open-cluster-management-global-set), rollout All
├── AddOnDeploymentConfig   cert-manager-addon-config (Subscription variables; agentInstallNamespace cert-manager-operator)
└── AddOnTemplate           cert-manager-addon-template

Every managed cluster (through a ManifestWork; only the namespace is kept when the add-on is removed)
├── ClusterRole     open-cluster-management:cert-manager-addon:agent
│                   (aggregated into the work agent's role: lets it manage OperatorGroups)
├── Namespace       cert-manager-operator
├── OperatorGroup   cert-manager-operator/cert-manager-operator (AllNamespaces)
└── Subscription    cert-manager-operator/openshift-cert-manager-operator
    └── OLM installs the operator (channel stable-v1 from redhat-operators by default)
```

- **Rollout:** the same install strategy as the managed-serviceaccount add-on: the `global` Placement in `open-cluster-management-global-set`, rollout `All`. Enabling the MCE component installs the operator on every managed cluster; disabling it removes the add-on from all of them. There is no per-cluster opt-out: addon-manager recreates a deleted `ManagedClusterAddOn`.
- **Install:** a plain OLM v0 OperatorGroup and Subscription. The managed cluster needs only the klusterlet and OLM; there is no dependency on GRC, which MCE does not ship.
- **Settings:** package, channel, catalog source and install plan approval come from AddOnDeploymentConfig variables, the same pattern as the fleet-navigation add-on, so they can differ per cluster (see [Configuration](#configuration)).
- **Health:** the Subscription `status.state` and `status.installedCSV` are reported to the hub as ManifestWork feedback.
- **Removal:** disabling the component keeps the operator namespace and deletes the Subscription, OperatorGroup and work-agent ClusterRole.
- **OLM v0 required:** the add-on uses the OLM v0 APIs (`operators.coreos.com`). Clusters with only OLM v1 (`ClusterExtension`) are not supported yet.

## Quick start (standalone)

```bash
# Install the add-on on the hub. It rolls out to every managed cluster.
helm template cert-manager-addon charts/cert-manager-addon | oc apply -f -

# Watch the rollout (AVAILABLE=True means the ManifestWork was applied)
watch -n 5 'oc get managedclusteraddon -A | grep cert-manager-addon'
```

To confirm that the operator is actually installed, check the Subscription state (see [docs/deploy.md](docs/deploy.md)).

## Repository layout

| Path | Purpose |
|------|---------|
| `charts/cert-manager-addon/` | The add-on chart, consumed by the MCE installer |
| `test/e2e/` | end-to-end tests, run against a real ACM/MCE hub (`make e2e`) |
| `docs/` | Deployment guide, pre-flight checklist, migration and issuer guides |

The chart templates must stay plain YAML (no `{{- if }}` blocks), because the installer chart generator (`stolostron/installer-dev-tools`, `generate-charts.py`) loads and rewrites them as YAML.

## Configuration

- **Cluster selection:** every managed cluster in the `global` ClusterSet, as for managed-serviceaccount. To stop the add-on, disable the MCE component (or delete the ClusterManagementAddOn when installed standalone).
- **Subscription settings:** the default AddOnDeploymentConfig `cert-manager-addon-config` sets `OPERATOR_PACKAGE` (`openshift-cert-manager-operator`), `CHANNEL` (`stable-v1`), `CATALOG_SOURCE` (`redhat-operators`), `CATALOG_SOURCE_NAMESPACE` (`openshift-marketplace`) and `UPGRADE_APPROVAL` (`Automatic`; `Manual` leaves every InstallPlan, including the first install, pending until it is approved on the managed cluster). When the chart is shipped by MCE, don't edit the default config; the installer reconciles it back. To use other values on some clusters (for example a mirrored catalog on disconnected clusters), create another AddOnDeploymentConfig with **all five** variables and add it to those clusters' ManagedClusterAddOn `spec.configs`. See [docs/deploy.md](docs/deploy.md#other-subscription-settings-for-some-clusters).

## Design notes

These explain choices in the chart templates, which stay free of comments because they are applied to managed clusters.

- **Plain OLM v0 OperatorGroup and Subscription.** The managed cluster needs only the klusterlet and OLM.
- **Work-agent ClusterRole.** The work agent is bound to the Kubernetes `admin` role. On OpenShift, OLM's `aggregate-olm-edit` adds create/update/delete on `subscriptions` to `admin`, and `aggregate-olm-view` adds only get/list/watch on `operatorgroups`. Nothing lets the agent create an OperatorGroup, so the chart ships a ClusterRole labelled `open-cluster-management.io/aggregate-to-work: "true"`, which the klusterlet aggregates into the work agent's role in default and hosted mode (the fleet-navigation add-on uses the same label).
- **Configurable operator namespace** (the managed-serviceaccount pattern). The template writes the default, `cert-manager-operator` (the namespace Red Hat documents for this operator), and the AddOnDeploymentConfig sets the same value as `agentInstallNamespace`. A config with another `agentInstallNamespace` makes the add-on framework rename the Namespace and move the OperatorGroup and Subscription into it. The feedback rule matches the Subscription in any namespace (`namespace: '*'`). `agentInstallNamespace` must always be set: the API defaults an omitted value to `open-cluster-management-agent-addon`. Use a namespace dedicated to the operator.
- **`AddOnDeploymentConfig` as a `defaultConfig`.** Every cluster must get values for all five variables; a variable with no value is applied literally and the Subscription fails.
- **AllNamespaces OperatorGroup** (empty `spec`): the only install mode the Red Hat cert-manager operator supports.
- **Removal keeps namespaces, deletes the rest** (per review). The operator namespace carries the add-on namespace label (`addon.open-cluster-management.io/namespace: 'true'`) and `addon.open-cluster-management.io/deletion-orphan`, as managed-serviceaccount's namespace does; the ClusterRole, OperatorGroup and Subscription carry no annotation, so removing the add-on deletes them. The add-on framework builds the ManifestWork delete option from this annotation (`agentSpec.deleteOption` in an AddOnTemplate is not used). The add-on does not delete the cert-manager CRDs or Certificate objects.
- **Install state reported to the hub.** The Subscription `status.state` and `status.installedCSV` come back as ManifestWork feedback.
- **Namespaces on the hub** (`open-cluster-management` for the AddOnDeploymentConfig and its reference) are rewritten to the MCE namespace by the installer chart generator.

## Testing

```bash
make check       # offline: yamllint + helm lint + helm template + chart structure tests
```

`make check` is what CI runs. Everything else needs a real ACM or MCE hub -- the suite provisions nothing, so point it at a hub you already have:

```bash
export HUB_CONTEXT=<kubectl context for the hub>
export MANAGED_CLUSTER=local-cluster     # ManagedCluster to install on
export SPOKE_CONTEXT=$HUB_CONTEXT        # context for that cluster

make preflight   # hub reachable, add-on CRDs, OLM, catalog carries the package
make e2e         # preflight + validate + install, opt-out, adoption,
                 # per-cluster Manual approval, disable, migration conflict
```

Hosted mode needs a cluster already imported with `import.open-cluster-management.io/klusterlet-deploy-mode: Hosted` (see [docs/deploy.md](docs/deploy.md)):

```bash
export HOSTED_CLUSTER=<ManagedCluster name>
export HOSTED_CONTEXT=<kubectl context for it>
make test-e2e-hosted
```

`make test-validate` creates nothing and is safe to point at a live hub. The other targets install the operator on the target cluster, and by design opting out leaves it in place, so clean up afterwards if that matters.

These tests used to run on kind. That was dropped: a kind cluster has no `redhat-operators` catalog and no GRC add-ons, so it could not represent the target environment, and it hid defects that only showed up on a real ACM hub.

## Documentation

| Document | Description |
|----------|-------------|
| [docs/deploy.md](docs/deploy.md) | Step-by-step deployment, verification and cleanup |
| [docs/pre-flight-checklist.md](docs/pre-flight-checklist.md) | Checks before installing |
| [docs/migration-guide.md](docs/migration-guide.md) | Migrating existing cert-manager installs to the add-on |
| [docs/issuer-guides.md](docs/issuer-guides.md) | Issuer and ClusterIssuer configuration examples |

## Related

- **Jira:** [ACM-43686](https://redhat.atlassian.net/browse/ACM-43686) — Implement cert-manager add-on in dedicated stolostron repository
- **Parent Epic:** [ACM-42688](https://redhat.atlassian.net/browse/ACM-42688) — cert-manager ACM add-on for fleet-wide certificate management
- **RFE:** [RFE-9771](https://redhat.atlassian.net/browse/RFE-9771) — Provide cert-manager as a native ACM add-on
- **Developer Guide:** [RHACM Add-on Developer Guide](https://github.com/OpenShift-Fleet/agentic-sdlc/blob/main/workflows/rhacm-addon/developer-guide.md)
