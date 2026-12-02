# Agents

This document describes the AI agents and workflows used to develop and maintain this repository.

## Repository Purpose

This repository contains the RHACM add-on chart that installs the OpenShift cert-manager operator on managed clusters through the template add-on framework. The operator is installed by an OperatorPolicy; the add-on has no agent Deployment and no container image. The chart is shipped by the ACM installer (multiclusterhub-operator) as a toggleable component.

## Agent Workflows

### Chart Authoring

- **Tool:** Claude Code
- **Scope:** Updating the chart (`charts/cert-manager-addon/`), the e2e tests, deployment guides and checklists
- **Constraint:** templates stay plain YAML (no Helm control flow), because the ACM installer generator (`stolostron/installer-dev-tools`, `generate-charts.py`) loads and rewrites them as YAML

### Validation

- **Pre-merge:** `make check` (`make lint` + `make test-structure`, both offline), and `make e2e` (kind hub + managed cluster with OLM and the policy add-ons; needs clusteradm v1.4.0 or newer)
- **Installer compatibility:** run `generate-charts.py` with the proposed `charts-config.yaml` entry and check the generated chart renders
- **Post-merge:** deploy to a staging ACM hub and verify the OperatorPolicy is `Compliant`, the CSV is `Succeeded`, and a test Certificate becomes Ready on target managed clusters

## CI Workflows

### `.github/workflows/manifest-lint.yml`

Runs on PRs that touch `charts/` and on push to `main`: `yamllint` on the templates, `helm lint`, and `helm template`.

### `.github/workflows/e2e.yml`

Runs on PRs that touch `charts/`, `test/e2e/` or the `Makefile`: creates a kind cluster with an OCM hub, OLM and the policy add-ons, then runs `make test-validate`, `make test-e2e` (catalog source named) and `make test-e2e-auto-catalog` (catalog source empty, resolved by the policy controller).

## Contributing

When modifying the chart:
1. Keep resource names in sync across templates and `test/e2e/lib.sh`
2. Document resource dependencies in file-level comments
3. Run `make check` and `make e2e` before submitting a PR. `make test-structure` holds offline regression tests for structural bugs that linting cannot see (manifestConfigs nesting, unresolved AddOnTemplate variables, missing deletion-orphan, doubly-escaped variables) -- add a case there when you fix one.
4. Verify the operator install end to end (OperatorPolicy, Subscription, CSV, a Certificate), not just ManifestWork application
