# Agents

This document describes the AI agents and workflows used to develop and maintain this repository.

## Repository Purpose

This repository contains the OCM add-on chart that installs the OpenShift cert-manager operator on managed clusters through the template add-on framework. The operator is installed by a plain OLM OperatorGroup and Subscription (no GRC dependency); the add-on has no agent Deployment and no container image. The ClusterManagementAddOn uses the managed-serviceaccount install strategy (the `global` Placement, rollout `All`), so the add-on is installed on every managed cluster. Chart templates carry no explanatory comments (they land on customer clusters); design notes live in the README. The chart is shipped by the MCE installer (backplane-operator) as a toggleable component.

## Agent Workflows

### Chart Authoring

- **Tool:** Claude Code
- **Scope:** Updating the chart (`charts/cert-manager-addon/`), the e2e tests, deployment guides and checklists
- **Constraint:** templates stay plain YAML (no Helm control flow), because the installer generator (`stolostron/installer-dev-tools`, `generate-charts.py`) loads and rewrites them as YAML

### Validation

- **Pre-merge:** `make check` (`make lint` + `make test-structure`, both offline, and all CI runs). `make e2e` against a real ACM/MCE hub is manual -- set `HUB_CONTEXT`, `MANAGED_CLUSTER` and `SPOKE_CONTEXT` first, and `HOSTED_CLUSTER`/`HOSTED_CONTEXT` for `make test-e2e-hosted`. Paste the results into the PR.
- **Installer compatibility:** run `generate-charts.py` with the proposed `charts-config.yaml` entry and check the generated chart renders
- **Post-merge:** deploy to a staging MCE hub and verify the Subscription is `AtLatestKnown`, the CSV is `Succeeded`, and a test Certificate becomes Ready on target managed clusters

## CI Workflows

### `.github/workflows/manifest-lint.yml`

Runs on PRs that touch `charts/` and on push to `main`: `yamllint` on the templates, `helm lint`, and `helm template`.

### End-to-end tests are not in CI

There is no automated e2e. The suite needs a real ACM/MCE hub with an OLM catalog carrying `openshift-cert-manager-operator`, which GitHub Actions cannot provision, so it is run by hand against a claimed cluster and the output pasted into the PR. A kind-based workflow existed previously and was removed: without `redhat-operators` or the GRC add-ons it could not represent the target environment, and it hid defects that only appeared on a real hub.

## Contributing

When modifying the chart:
1. Keep resource names in sync across templates and `test/e2e/lib.sh`
2. Document resource dependencies in file-level comments
3. Run `make check` before submitting a PR, and `make e2e` against a real hub for anything that changes the chart or the install flow. `make test-structure` holds offline regression tests for structural bugs that linting cannot see (manifestConfigs nesting, unresolved AddOnTemplate variables, missing deletion-orphan, doubly-escaped variables) -- add a case there when you fix one.
4. Verify the operator install end to end (Subscription, CSV, a Certificate), not just ManifestWork application
