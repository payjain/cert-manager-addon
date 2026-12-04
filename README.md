# cert-manager-addon

OCM add-on that installs the **OpenShift cert-manager operator** on selected managed clusters through the template add-on framework, for fleet-wide certificate lifecycle management.

The add-on is a Helm chart with no container image of its own. It is packaged so the MCE installer (backplane-operator) can ship it as a toggleable component, in the same shape as the managed-serviceaccount add-on.

**Status: Technology Preview.** In MCE the component is named `cert-manager-addon-preview` and is disabled by default. The chart directory keeps the name `cert-manager-addon`, so it does not move when the component reaches GA.

## How it works

```
Hub (the MCE namespace, multicluster-engine by default)
├── ClusterManagementAddOn  cert-manager-addon
│   ├── defaultConfigs → AddOnTemplate cert-manager-addon-template
│   ├── defaultConfigs → AddOnDeploymentConfig cert-manager-addon-config
│   └── installStrategy → Placement global (open-cluster-management-global-set), rollout All
├── AddOnDeploymentConfig   cert-manager-addon-config (namespace, names and Subscription settings as variables)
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
- **Install:** a plain OLM v0 OperatorGroup and Subscription. The managed cluster needs only the klusterlet and OLM.
- **Settings:** package, channel, catalog source and install plan approval come from AddOnDeploymentConfig variables, the same pattern as the fleet-navigation add-on, so they can differ per cluster (see [Configuration](#configuration)).
- **Health:** the Subscription `status.state` and `status.installedCSV` are reported to the hub as ManifestWork feedback.
- **Removal:** disabling the component keeps the operator namespace and deletes the Subscription, OperatorGroup and work-agent ClusterRole.
- **OLM v0 required:** the add-on uses the OLM v0 APIs (`operators.coreos.com`). Clusters with only OLM v1 (`ClusterExtension`) are not supported yet.

## Install

Enable the MCE component `cert-manager-addon-preview` (see [docs/deploy.md](docs/deploy.md)). To confirm that the operator is installed, check the Subscription state reported to the hub (deploy.md step 4); `ManagedClusterAddOn Available=True` only means the ManifestWork was applied.

## Repository layout

| Path | Purpose |
|------|---------|
| `charts/cert-manager-addon/` | The add-on chart, consumed by the MCE installer |
| `test/e2e/` | end-to-end test, run by hand against a real OpenShift hub with MCE (`make e2e`) |
| `docs/` | Deployment guide, pre-flight checklist, migration and issuer guides |

The chart templates must stay plain YAML (no `{{- if }}` blocks), because the installer chart generator (`stolostron/installer-dev-tools`, `generate-charts.py`) loads and rewrites them as YAML.

## Configuration

- **Cluster selection:** every managed cluster in the `global` ClusterSet, as for managed-serviceaccount. To stop the add-on, disable the MCE component (or delete the ClusterManagementAddOn when installed standalone).
- **Variables:** the default AddOnDeploymentConfig `cert-manager-addon-config` sets `agentInstallNamespace` (`cert-manager-operator`, the operator namespace) and the variables `OPERATOR_GROUP_NAME` (`cert-manager-operator`), `SUBSCRIPTION_NAME` (`openshift-cert-manager-operator`), `OPERATOR_PACKAGE` (`openshift-cert-manager-operator`), `CHANNEL` (`stable-v1`), `CATALOG_SOURCE` (`redhat-operators`), `CATALOG_SOURCE_NAMESPACE` (`openshift-marketplace`) and `UPGRADE_APPROVAL` (`Automatic`; `Manual` leaves every InstallPlan, including the first install, pending until it is approved on the managed cluster). When the chart is shipped by MCE, don't edit the default config; the installer reconciles it back. To use other values on some clusters (for example a mirrored catalog on disconnected clusters), create another AddOnDeploymentConfig with `agentInstallNamespace` and **all seven** variables, and add it to those clusters' ManagedClusterAddOn `spec.configs`. See [docs/deploy.md](docs/deploy.md#other-subscription-settings-for-some-clusters).

## Design notes

These explain choices in the chart templates, which stay free of comments because they are applied to managed clusters.

- **Plain OLM v0 OperatorGroup and Subscription.** The managed cluster needs only the klusterlet and OLM.
- **Work-agent ClusterRole.** The work agent is bound to the Kubernetes `admin` role. On OpenShift, OLM's `aggregate-olm-edit` adds create/update/delete on `subscriptions` to `admin`, and `aggregate-olm-view` adds only get/list/watch on `operatorgroups`. So the agent can already manage the Subscription but not create an OperatorGroup (measured on an ACM-provisioned work agent with no add-on ClusterRole: `subscriptions` yes, `operatorgroups` no, not cluster-admin). The chart ships a ClusterRole for `operatorgroups` only, labelled `open-cluster-management.io/aggregate-to-work: "true"`, which the klusterlet aggregates into the work agent's role in default and hosted mode (the fleet-navigation add-on uses the same label).
- **The namespace comes from `agentInstallNamespace`; the names are variables.** There is no agent, but `agentInstallNamespace` is how the template framework sets the namespace: it renames the Namespace manifest to that value and puts every namespaced manifest (the OperatorGroup and Subscription) in it. A template variable cannot be used for `metadata.namespace`, because the AddOnTemplate API validates it as a namespace name. The field must be set: an empty value keeps the namespace written in the template, and an omitted one defaults to `open-cluster-management-agent-addon`. The OperatorGroup and Subscription names are variables (`OPERATOR_GROUP_NAME`, `SUBSCRIPTION_NAME`), so a cluster can match an existing install's names. The feedback rule matches the Subscription by wildcard (`name: '*'`, `namespace: '*'`); it is the only Subscription in the ManifestWork. Use a namespace dedicated to the operator.
- **`AddOnDeploymentConfig` as a `defaultConfig`.** Every cluster must get values for all seven variables; a variable with no value is applied literally and the Subscription fails.
- **AllNamespaces OperatorGroup** (empty `spec`): the only install mode the Red Hat cert-manager operator supports.
- **Removal keeps namespaces, deletes the rest** (per review). The operator namespace carries the add-on namespace label (`addon.open-cluster-management.io/namespace: 'true'`) and `addon.open-cluster-management.io/deletion-orphan`, as managed-serviceaccount's namespace does; the ClusterRole, OperatorGroup and Subscription carry no annotation, so removing the add-on deletes them. The add-on framework builds the ManifestWork delete option from this annotation (`agentSpec.deleteOption` in an AddOnTemplate is not used). The add-on does not delete the cert-manager CRDs or Certificate objects.
- **Install state reported to the hub.** The Subscription `status.state` and `status.installedCSV` come back as ManifestWork feedback.
- **Namespaces on the hub** (`open-cluster-management` for the AddOnDeploymentConfig and its reference) are rewritten to the MCE namespace by the installer chart generator.

## Testing

```bash
make check       # offline: yamllint + helm lint + helm template + the MCE installer's chart generator
```

`make check` is what CI runs. `make installer-lint` runs `generate-charts.py` from `stolostron/installer-dev-tools` with the proposed charts-config entry (`hack/charts-config-entry.yaml`), the way backplane-operator pulls the chart, then renders the generated chart with the MCE namespace and checks that every AddOnTemplate variable survived. The end-to-end test needs a real OpenShift hub with MCE and the `redhat-operators` catalog. It provisions nothing, and one kubeconfig is enough: the hub is also the managed cluster (`local-cluster`).

```bash
export HUB_KUBECONFIG=<kubeconfig of the OpenShift hub>

make preflight   # OpenShift + MCE on the hub, OLM and the package on the managed cluster
make e2e         # preflight + server-side dry-run + the e2e test
```

`make e2e` applies this repository's chart (the `cert-manager-addon-preview` MCE component must be disabled) and checks that:

1. the add-on reaches the managed cluster with no per-cluster step (global Placement)
2. the namespace, OperatorGroup and Subscription names and the Subscription settings come from the AddOnDeploymentConfig
3. the work-agent ClusterRole grants `operatorgroups` only
4. the operator installs from `redhat-operators` (Subscription `AtLatestKnown`, CSV `Succeeded`) and its state reaches the hub
5. cert-manager issues a Certificate
6. removing the add-on keeps the namespace and deletes the Subscription, OperatorGroup and ClusterRole

Options:

- `MANAGED_CLUSTER=<name> MANAGED_KUBECONFIG=<kubeconfig>`: run against another managed cluster, for example one imported in Hosted mode.
- `INSTALL_METHOD=mce`: enable and disable the MCE component instead of applying the chart, to test what MCE ships.
- `KEEP_OPERATOR=true`: keep the operator installed at the end. By default a passing run deletes the operator's CSV and namespace. A failing run leaves everything in place for debugging.

`make test-validate` creates nothing on the hub and is safe to point at a live hub.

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
