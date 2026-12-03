CHART := charts/cert-manager-addon

.PHONY: lint test-structure check preflight test-validate test-e2e test-e2e-hosted e2e

## Lint the chart (templates must stay plain YAML for the installer generator)
lint:
	yamllint -d relaxed $(CHART)/templates/
	helm lint $(CHART)
	helm template cert-manager-addon $(CHART) > /dev/null

## Offline structural regression tests on the rendered chart (no cluster needed)
test-structure:
	python3 -m unittest discover -s tests -v

## Everything that runs without a cluster. This is what CI runs.
check: lint test-structure

# ---------------------------------------------------------------------------
# The targets below need a real ACM or MCE hub. They provision nothing: point
# them at a hub you already have.
#
#   export HUB_CONTEXT=<kubectl context for the hub>
#   export MANAGED_CLUSTER=local-cluster      # ManagedCluster to install on
#   export SPOKE_CONTEXT=$HUB_CONTEXT         # context for that cluster
#   make e2e
#
# Hosted mode additionally needs a cluster already imported in Hosted mode:
#   export HOSTED_CLUSTER=<ManagedCluster name>
#   export HOSTED_CONTEXT=<kubectl context for it>
#   make test-e2e-hosted
# ---------------------------------------------------------------------------

## Step 0: check the hub meets the add-on's prerequisites (creates nothing)
preflight:
	bash test/e2e/preflight.sh

## Step 1: server-side dry-run of the rendered chart against the hub
test-validate:
	bash test/e2e/validate.sh

## Step 2: install, verify cert-manager, opt-out, adoption, per-cluster config, disable
test-e2e:
	bash test/e2e/e2e.sh

## Step 3: the same install on a hosted-mode managed cluster
test-e2e-hosted:
	bash test/e2e/hosted.sh

## Preflight + validate + install (hosted mode is separate; it needs its own cluster)
e2e: preflight test-validate test-e2e
