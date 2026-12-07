CHART := charts/cert-manager-addon

.PHONY: lint installer-lint check preflight test-validate test-e2e test-e2e-hosted e2e

## Lint the chart (templates must stay plain YAML for the installer generator)
lint:
	yamllint -d relaxed $(CHART)/templates/
	helm lint $(CHART)
	helm template cert-manager-addon $(CHART) > /dev/null

## Run the MCE installer's chart generator (installer-dev-tools) on the chart
installer-lint:
	bash hack/installer-lint.sh

## Everything that runs without a cluster. This is what CI runs.
check: lint installer-lint

# ---------------------------------------------------------------------------
# The targets below need a real OpenShift hub with MCE. They provision nothing.
# One kubeconfig is enough: the hub is also the managed cluster (local-cluster).
#
#   export HUB_KUBECONFIG=<kubeconfig of the OpenShift hub>
#   make e2e
#
# Another managed cluster (default mode):
#   export MANAGED_CLUSTER=<ManagedCluster name> MANAGED_KUBECONFIG=<its kubeconfig>
# A managed cluster imported in Hosted mode (fails if it is not Hosted):
#   MANAGED_CLUSTER=<name> MANAGED_KUBECONFIG=<its kubeconfig> make test-e2e-hosted
# Install the operator in another namespace (agentInstallNamespace):
#   export OPERATOR_NAMESPACE=<namespace>
# Test what MCE ships instead of this repository's chart:
#   export INSTALL_METHOD=mce
# ---------------------------------------------------------------------------

## Step 0: check the hub and managed cluster meet the prerequisites (creates nothing)
preflight:
	bash test/e2e/preflight.sh

## Step 1: server-side dry-run of the rendered chart against the hub
test-validate:
	bash test/e2e/validate.sh

## Step 2: install, verify the operator and a Certificate, remove
test-e2e:
	bash test/e2e/e2e.sh

## Step 2 on a managed cluster imported in Hosted mode
test-e2e-hosted:
	@test -n "$(MANAGED_CLUSTER)" -a -n "$(MANAGED_KUBECONFIG)" || { echo "set MANAGED_CLUSTER and MANAGED_KUBECONFIG to the Hosted-mode cluster"; exit 1; }
	EXPECT_HOSTED=true bash test/e2e/preflight.sh
	EXPECT_HOSTED=true bash test/e2e/e2e.sh

## Preflight + validate + install
e2e: preflight test-validate test-e2e
