# Agents

This document describes the AI agents and workflows used to develop and maintain this repository.

## Repository Purpose

This repository contains the OCM add-on chart that installs the OpenShift cert-manager operator on managed clusters through the template add-on framework. The operator is installed by a plain OLM OperatorGroup and Subscription; the add-on has no agent Deployment and no container image. The ClusterManagementAddOn uses the managed-serviceaccount install strategy (the `global` Placement, rollout `All`), so the add-on is installed on every managed cluster. Chart templates carry no explanatory comments (they land on customer clusters); design notes live in the README. The chart is shipped by the MCE installer (backplane-operator) as a toggleable component.

## Agent Workflows

### Chart Authoring

- **Tool:** Claude Code
- **Scope:** Updating the chart (`charts/cert-manager-addon/`), the e2e tests, deployment guides and checklists
- **Constraint:** templates stay plain YAML (no Helm control flow), because the installer generator (`stolostron/installer-dev-tools`, `generate-charts.py`) loads and rewrites them as YAML

### Validation

- **Pre-merge:** `make check` (`make lint` + `make installer-lint`, both offline; this is what CI runs). `make e2e` against a real OpenShift hub with MCE is manual -- set `HUB_KUBECONFIG` (and `MANAGED_CLUSTER`/`MANAGED_KUBECONFIG` for a cluster other than `local-cluster`). Paste the results into the PR.
- **Installer compatibility:** `make installer-lint` runs `generate-charts.py` with `hack/charts-config-entry.yaml` and checks the generated chart renders. Add every new AddOnTemplate variable to that entry's `escape-template-variables`.
- **Post-merge:** deploy to a staging MCE hub and verify the Subscription is `AtLatestKnown`, the CSV is `Succeeded`, and a test Certificate becomes Ready on target managed clusters

## CI Workflows

### `.github/workflows/manifest-lint.yml`

Runs on PRs that touch `charts/` or `hack/` and on push to `main`: `yamllint` on the templates, `helm lint`, `helm template`, and `hack/installer-lint.sh` (the installer's chart generator).

### End-to-end tests are not in CI

There is no automated e2e. The suite needs an OpenShift hub with MCE and an OLM catalog carrying `openshift-cert-manager-operator`, which GitHub Actions cannot provision, so it is run by hand against a claimed cluster and the output pasted into the PR.

## Contributing

When modifying the chart:
1. Keep resource names and variable defaults in sync across the templates and `test/e2e/lib.sh`
2. Document resource dependencies in file-level comments
3. Run `make check` before submitting a PR, and `make e2e` against a real hub for anything that changes the chart or the install flow.
4. Verify the operator install end to end (Subscription, CSV, a Certificate), not just ManifestWork application
