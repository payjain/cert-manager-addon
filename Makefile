KIND_CLUSTER ?= cert-manager-addon-e2e
export KIND_CLUSTER

CHART := charts/cert-manager-addon

.PHONY: lint test-structure check e2e-setup test-validate test-e2e test-e2e-auto-catalog e2e e2e-cleanup

## Lint the chart (templates must stay plain YAML for the ACM installer generator)
lint:
	yamllint -d relaxed $(CHART)/templates/
	helm lint $(CHART)
	helm template cert-manager-addon $(CHART) > /dev/null

## Offline structural regression tests on the rendered chart (no cluster needed)
test-structure:
	python3 -m unittest discover -s tests -v

## Everything that runs without a cluster
check: lint test-structure

## Create a kind cluster with an OCM hub, a self-registered managed cluster, OLM and the policy add-ons
e2e-setup:
	bash test/e2e/setup.sh

## Step 1: server-side dry-run of the rendered chart against the hub
test-validate:
	bash test/e2e/validate.sh

## Step 2: deploy the addon and check cert-manager installs and works (catalog named explicitly)
test-e2e:
	CATALOG_SOURCE=explicit bash test/e2e/e2e.sh

## Step 3: same, with an empty catalog source so the policy controller must find the catalog
test-e2e-auto-catalog:
	CATALOG_SOURCE=auto bash test/e2e/e2e.sh

## Setup + all test steps
e2e: e2e-setup test-validate test-e2e test-e2e-auto-catalog

## Delete the kind cluster
e2e-cleanup:
	kind delete cluster --name $(KIND_CLUSTER)
