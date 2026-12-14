# cert-manager-addon

OCM add-on that installs the **OpenShift cert-manager operator** on managed clusters through the template add-on framework, for fleet-wide certificate lifecycle management.

The add-on is a Helm chart with no container image of its own. It is packaged for the MCE installer (backplane-operator), in the same shape as the managed-serviceaccount add-on. The installer changes are not done yet; deployment guides will be written once they are.

**Status: Technology Preview.**

## How it works

```
Hub (namespace from the chart's global.namespace)
├── ClusterManagementAddOn  cert-manager-addon
│   ├── defaultConfigs → AddOnTemplate cert-manager-addon-template
│   ├── defaultConfigs → AddOnDeploymentConfig cert-manager-addon-config
│   └── installStrategy → Placement global (open-cluster-management-global-set)
├── AddOnDeploymentConfig   cert-manager-addon-config (agentInstallNamespace + 6 variables)
└── AddOnTemplate           cert-manager-addon-template

Every managed cluster (through a ManifestWork; only the namespace is kept when the add-on is removed)
├── ClusterRole     open-cluster-management:cert-manager-addon:agent
│                   (aggregated into the work agent's role: lets it manage OperatorGroups)
├── Namespace       <agentInstallNamespace>, default cert-manager-operator
├── OperatorGroup   {{OPERATOR_GROUP_NAME}} (AllNamespaces)
└── Subscription    {{SUBSCRIPTION_NAME}}
    └── OLM installs the operator (channel stable-v1 from redhat-operators by default)
```

- **Rollout:** the same install strategy as the managed-serviceaccount add-on: the `global` Placement in `open-cluster-management-global-set`. There is no per-cluster opt-out: addon-manager recreates a deleted `ManagedClusterAddOn`.
- **Rollout strategy:** the chart does not set `rolloutStrategy`; the OCM API defaults it to `All`. It only controls how a change to the add-on's configs (AddOnTemplate, AddOnDeploymentConfig) reaches the clusters the Placement already selects. The Placement selects the clusters, and OLM upgrades the operator through the Subscription channel and `UPGRADE_APPROVAL`.
- **Install:** a plain OLM v0 OperatorGroup and Subscription. The managed cluster needs only the klusterlet and OLM v0 (`operators.coreos.com`); clusters with only OLM v1 are not supported yet.
- **Health:** the Subscription `status.state` and `status.installedCSV` are reported to the hub as ManifestWork feedback.
- **Removal:** keeps the operator namespace and deletes the Subscription, OperatorGroup and work-agent ClusterRole.
- **Klusterlet modes:** default and Hosted (`make test-e2e-hosted`).

## Configuration

The default AddOnDeploymentConfig `cert-manager-addon-config`:

| Field | Default | MCE override key | Sets |
|---|---|---|---|
| `agentInstallNamespace` | `cert-manager-operator` | `cert_manager_addon_operator_namespace` | the operator namespace |
| `OPERATOR_GROUP_NAME` | `cert-manager-operator` | `cert_manager_addon_operator_group_name` | OperatorGroup name |
| `SUBSCRIPTION_NAME` | `openshift-cert-manager-operator` | `cert_manager_addon_subscription_name` | Subscription name |
| `CHANNEL` | `stable-v1` | `cert_manager_addon_channel` | Subscription `spec.channel` |
| `CATALOG_SOURCE` | `redhat-operators` | `cert_manager_addon_catalog_source` | Subscription `spec.source` |
| `CATALOG_SOURCE_NAMESPACE` | `openshift-marketplace` | `cert_manager_addon_catalog_source_namespace` | Subscription `spec.sourceNamespace` |
| `UPGRADE_APPROVAL` | `Automatic` | `cert_manager_addon_upgrade_approval` | Subscription `spec.installPlanApproval` |

The Subscription package (`spec.name`) is not configurable: it is pinned to `openshift-cert-manager-operator` in the AddOnTemplate, so the add-on installs only the cert-manager operator.

The hub-wide values follow MCE ⇒ AddOnDeploymentConfig ⇒ AddOnTemplate. Each value in the AddOnDeploymentConfig is a backplane-operator template expression that reads its key from `global.templateOverrides` and falls back to the default above. An admin sets a key in the ConfigMap named by the MCE annotation `installer.multicluster.openshift.io/template-override-configmap`; backplane-operator renders it into the AddOnDeploymentConfig, and the template framework passes it to the AddOnTemplate. The expressions are escaped in the chart (``{{ `{{ ... }}` }}``) so that the installer generator's build-time `helm template` leaves them for backplane-operator to render at runtime, the escaping managed-serviceaccount uses for `CLUSTER_NAME`. Rendered once, outside MCE, the chart leaves the expressions unrendered; `test/e2e/lib.sh` `render_chart` shows both stages.

A cluster can use other values through another AddOnDeploymentConfig listed in its ManagedClusterAddOn `spec.configs`. It replaces the default, so it must set `agentInstallNamespace` and all six variables.

## Design notes

These explain choices in the chart templates, which carry no comments.

- **Work-agent ClusterRole grants `operatorgroups` only, scoped to the add-on's OperatorGroup.** The work agent is bound to the Kubernetes `admin` role. On OpenShift, OLM's `aggregate-olm-edit` adds create/update/delete on `subscriptions` to `admin`, but `operatorgroups` only get read access (get/list/watch). So the agent can already manage the Subscription but not create an OperatorGroup. The ClusterRole adds `create` (Kubernetes cannot restrict `create` by name) and `get`/`update`/`patch`/`delete` only on the OperatorGroup named `OPERATOR_GROUP_NAME` (`resourceNames`); it adds no list/watch. The agent cannot change or delete any other OperatorGroup. The e2e test checks this with `oc auth can-i` as the work agent before install, after install and after removal. The ClusterRole carries `open-cluster-management.io/aggregate-to-work: "true"`, which the klusterlet aggregates into the work agent's role in default and Hosted mode.
- **The namespace comes from `agentInstallNamespace`.** There is no agent, but `agentInstallNamespace` is how the template framework sets the namespace: it renames the Namespace manifest to that value and sets it on every namespaced manifest (stolostron/ocm `pkg/addon/templateagent/decorator.go`). The `cert-manager-operator` written in the template is replaced by it. A template variable cannot be used for `metadata.namespace`: the AddOnTemplate API validates it as a namespace name and rejects `{{...}}`. An omitted `agentInstallNamespace` defaults to `open-cluster-management-agent-addon`.
- **Feedback rule matches by `*`.** `manifestConfigs` are passed to the ManifestWork as written, without variable substitution, so the rule cannot name the templated Subscription. It is the only Subscription in the ManifestWork.
- **Every cluster needs all six variables.** A variable with no value is applied literally and the Subscription fails.
- **AllNamespaces OperatorGroup** (empty `spec`), in the `cert-manager-operator` namespace by default. The operator's CSV also lists OwnNamespace and SingleNamespace, but the OpenShift documentation recommends AllNamespaces for cert-manager Operator 1.15.0 and later and says OwnNamespace and SingleNamespace support will be deprecated.
- **Removal keeps the namespace, deletes the rest.** Only the Namespace carries `addon.open-cluster-management.io/deletion-orphan` (and the add-on namespace label), as managed-serviceaccount's namespace does. The add-on does not delete the cert-manager CRDs or Certificate objects.
- **Templates stay plain YAML** (no `{{- if }}` blocks): the installer chart generator (`stolostron/installer-dev-tools`, `generate-charts.py`) loads and rewrites them as YAML. Every AddOnTemplate variable must be listed in the charts-config `escape-template-variables` (`hack/charts-config-entry.yaml`).

## Repository layout

| Path | Purpose |
|------|---------|
| `charts/cert-manager-addon/` | The add-on chart |
| `hack/` | Installer generator check and the proposed charts-config entry |
| `test/e2e/` | End-to-end test, run by hand against a real OpenShift hub with MCE |

## Testing

```bash
make check       # offline: yamllint + helm lint + helm template + the MCE installer's chart generator
```

`make check` is what CI runs. `make installer-lint` runs `generate-charts.py` from `stolostron/installer-dev-tools` with `hack/charts-config-entry.yaml`, the way backplane-operator pulls the chart, renders the generated chart and checks that every AddOnTemplate variable survived.

The end-to-end test needs a real OpenShift hub with MCE and the `redhat-operators` catalog. It provisions nothing, and one kubeconfig is enough: the hub is also the managed cluster (`local-cluster`).

```bash
export HUB_KUBECONFIG=<kubeconfig of the OpenShift hub>
make e2e         # preflight + server-side dry-run + the e2e test
```

It applies this repository's chart and checks that:

1. the add-on reaches the managed cluster with no per-cluster step (global Placement)
2. the operator namespace (`agentInstallNamespace`), the OperatorGroup and Subscription names and the Subscription settings come from the AddOnDeploymentConfig
3. the ClusterRole grants `operatorgroups` only, and the work agent gains exactly that: before install it can create Subscriptions but not OperatorGroups, after install both, with update/delete only on the add-on's OperatorGroup, after removal OperatorGroups again not
4. the operator installs from `redhat-operators` (Subscription `AtLatestKnown`, CSV `Succeeded`) and its state reaches the hub
5. cert-manager issues a Certificate
6. removing the add-on keeps the namespace and deletes the Subscription, OperatorGroup and ClusterRole

Options:

- `MANAGED_CLUSTER=<name> MANAGED_KUBECONFIG=<kubeconfig> make test-e2e-hosted`: the same test on a managed cluster imported in Hosted mode; fails if it is not.
- `OPERATOR_NAMESPACE=<namespace>`: install the operator in another namespace, set through the MCE override key `cert_manager_addon_operator_namespace` in the runtime render, which reaches `agentInstallNamespace`.
- `MANAGED_CLUSTER=<name> MANAGED_KUBECONFIG=<kubeconfig>`: another managed cluster in default mode.
- `GLOBAL_NAMESPACE=<namespace>`: the chart's `global.namespace` (default `open-cluster-management`).
- `INSTALL_METHOD=mce`: enable and disable the `cert-manager-addon-preview` MCE component instead of applying the chart.
- `KEEP_OPERATOR=true`: keep the operator installed at the end. By default a passing run deletes the operator's CSV and namespace; a failing run leaves everything in place for debugging.

## Related

- **Jira:** [ACM-43686](https://redhat.atlassian.net/browse/ACM-43686) — Implement cert-manager add-on in dedicated stolostron repository
- **Parent Epic:** [ACM-42688](https://redhat.atlassian.net/browse/ACM-42688) — cert-manager ACM add-on for fleet-wide certificate management
- **RFE:** [RFE-9771](https://redhat.atlassian.net/browse/RFE-9771) — Provide cert-manager as a native ACM add-on
