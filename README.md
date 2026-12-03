# cert-manager-addon

RHACM add-on that installs the **OpenShift cert-manager operator** on selected managed clusters through the template add-on framework, for fleet-wide certificate lifecycle management.

The add-on is a Helm chart with no container image of its own. It is packaged so the ACM installer (multiclusterhub-operator) can ship it as a toggleable component.

**Status: Technology Preview.** In the ACM installer the component is named `cert-manager-addon-preview` and is disabled by default. The chart directory keeps the name `cert-manager-addon`, so it does not move when the component reaches GA.

## How it works

```
Hub (namespace open-cluster-management)
├── ClusterManagementAddOn  cert-manager-addon
│   ├── defaultConfigs → AddOnTemplate cert-manager-addon-template
│   ├── defaultConfigs → AddOnDeploymentConfig cert-manager-addon-config
│   └── installStrategy → Placement cert-manager-placement (progressive, 2 at a time)
├── Placement               cert-manager-placement   (clusters labeled cert-manager=enabled)
├── ManagedClusterSetBinding global                  (lets the Placement see all clusters)
├── AddOnDeploymentConfig   cert-manager-addon-config (UPGRADE_APPROVAL; agentInstallNamespace "")
└── AddOnTemplate           cert-manager-addon-template

Each selected managed cluster (through a ManifestWork)
├── Role + RoleBindings  open-cluster-management-policies/cert-manager-addon-operatorpolicy-manager
│                   (lets the work agent manage the OperatorPolicy; kept when the add-on is removed)
├── Namespace       cert-manager-operator              (kept when the add-on is removed)
└── OperatorPolicy  open-cluster-management-policies/openshift-cert-manager-operator
    └── enforced by the GRC config-policy-controller:
        OperatorGroup + Subscription (channel stable-v1) + CSV in cert-manager-operator
```

- **Install:** an `OperatorPolicy` (`musthave`, `enforce`) installs `openshift-cert-manager-operator`, following the `mtv-operator` add-on in multiclusterhub-operator. The managed cluster needs the GRC policy add-ons, which ACM enables by default.
- **Catalog source:** not set, so the policy controller picks the catalog that has the package. This also works on disconnected clusters whose mirrored catalog has a different name. When the ACM installer ships the chart, it exposes `source`, `sourceNamespace`, `channel` and `startingCSV` as chart values.
- **Health:** the OperatorPolicy `status.compliant` value is reported to the hub as ManifestWork feedback.
- **Removal:** removing the add-on from a cluster deletes the OperatorPolicy but keeps the operator and the `cert-manager-operator` namespace, so existing Certificates keep working.
- **OLM v0 required:** OperatorPolicy drives the OLM v0 APIs (`operators.coreos.com`: Subscription, OperatorGroup, CSV) and has no OLM v1 (`ClusterExtension`) support, so managed clusters need OLM v0. Clusters with only OLM v1 are not supported yet; the mtv-operator and kubevirt-hyperconverged add-ons have the same limitation.

## Quick start (standalone)

```bash
# Opt clusters in
oc label managedcluster <cluster-name> cert-manager=enabled

# Install the add-on on the hub
helm template cert-manager-addon charts/cert-manager-addon | oc apply -f -

# Watch the rollout (AVAILABLE=True means the ManifestWork was applied)
watch -n 5 'oc get managedclusteraddon -A | grep cert-manager-addon'
```

To confirm that the operator is actually installed, check the OperatorPolicy compliance (see [docs/deploy.md](docs/deploy.md)).

## Repository layout

| Path | Purpose |
|------|---------|
| `charts/cert-manager-addon/` | The add-on chart, consumed by the ACM installer |
| `test/e2e/` | kind-based end-to-end test (`make e2e`) |
| `docs/` | Deployment guide, pre-flight checklist, migration and issuer guides |

The chart templates must stay plain YAML (no `{{- if }}` blocks), because the ACM installer chart generator (`stolostron/installer-dev-tools`, `generate-charts.py`) loads and rewrites them as YAML.

## Configuration

- **Cluster selection:** edit the label selector in `templates/placement.yaml`. The default opt-in label is `cert-manager=enabled`.
- **Rollout:** edit `rolloutStrategy` in `templates/clustermanagementaddon.yaml`.
- **Upgrade approval:** edit the `UPGRADE_APPROVAL` variable in `templates/addondeploymentconfig.yaml`. `OperatorPolicy.spec.upgradeApproval` accepts only `Automatic` (upgrade InstallPlans approved by the policy controller) or `None` (upgrades left pending and reported through the policy status). There is no `Manual`. The initial install InstallPlan is approved either way. To hold upgrades on part of the fleet, add a second `AddOnDeploymentConfig` with `UPGRADE_APPROVAL: None` and reference it from an extra `installStrategy` placement rather than changing the default.
- **Channel or catalog:** edit `spec.subscription` of the OperatorPolicy in `templates/addontemplate.yaml`. When the chart is shipped by the ACM installer, use the chart values under `global.openshiftCertManagerOperator` instead.

## Testing

```bash
make lint        # yamllint + helm lint + helm template
make e2e         # kind hub + managed cluster, OLM, policy add-ons, full install/opt-out test
make e2e-cleanup
```

kind has no `redhat-operators` catalog, so the e2e test points the OperatorPolicy at the community `cert-manager` package from `operatorhubio-catalog`.

Requires **clusteradm v1.4.0 or newer** (the version CI pins). Earlier versions deploy a config-policy-controller without `--enable-operator-policy=true`, which installs the OperatorPolicy CRD but never reconciles the policy. `make e2e-setup` checks for this and fails with an explanation.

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
