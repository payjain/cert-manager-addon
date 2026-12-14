#!/usr/bin/env bash
# Runs the MCE installer's chart generator (stolostron/installer-dev-tools,
# generate-charts.py) on this checkout with hack/charts-config-entry.yaml, the
# way backplane-operator pulls the chart, then renders the generated chart with
# a non-default global.namespace and checks that every AddOnTemplate variable
# survived, the AddOnDeploymentConfig follows global.namespace, and its values
# come from global.templateOverrides (MCE override keys) with the chart defaults
# as fallback.
#
# Needs: git, helm, python3. Set INSTALLER_DEV_TOOLS_REF / BACKPLANE_REF to pin.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="${REPO_ROOT}/hack/charts-config-entry.yaml"
INSTALLER_DEV_TOOLS_REF="${INSTALLER_DEV_TOOLS_REF:-main}"
BACKPLANE_REF="${BACKPLANE_REF:-main}"
GLOBAL_NAMESPACE="${GLOBAL_NAMESPACE:-global-namespace-under-test}"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

git clone -q --depth 1 --branch "${INSTALLER_DEV_TOOLS_REF}" \
  https://github.com/stolostron/installer-dev-tools.git "${WORK}/idt"
git clone -q --depth 1 --branch "${BACKPLANE_REF}" --filter=blob:none --sparse \
  https://github.com/stolostron/backplane-operator.git "${WORK}/bpo"
git -C "${WORK}/bpo" sparse-checkout set hack/bundle-automation

# The generator expects backplane-operator's chart-templates and validate_csv.py
# next to it, as in backplane-operator's hack/bundle-automation.
GEN="${WORK}/gen"
cp -r "${WORK}/idt/scripts/bundle-generation" "${GEN}"
cp -r "${WORK}/bpo/hack/bundle-automation/chart-templates" "${GEN}/"
cp "${WORK}/bpo/hack/bundle-automation/validate_csv.py" "${GEN}/"

python3 -m venv "${WORK}/venv"
"${WORK}/venv/bin/pip" install -q -r "${GEN}/requirements.txt"

# The generator clones the component; give it a branch at the commit under test.
SRC="${WORK}/src"
git clone -q --no-local "${REPO_ROOT}" "${SRC}"
git -C "${SRC}" fetch -q "${REPO_ROOT}" HEAD
git -C "${SRC}" branch -f under-test FETCH_HEAD

(cd "${GEN}" && PYTHONPATH=. "${WORK}/venv/bin/python" generate-charts.py \
  --config "${CONFIG}" --destination "${WORK}/out" \
  --component-fork "cert-manager-addon:file://${SRC}" \
  --component-branch "cert-manager-addon:under-test")

CHART="${WORK}/out/charts/toggle/cert-manager-addon"
[[ -d "${CHART}" ]] || { echo "FAIL: generator produced no chart at ${CHART}"; exit 1; }

RENDERED="${WORK}/rendered.yaml"
helm template cert-manager-addon "${CHART}" --set global.namespace="${GLOBAL_NAMESPACE}" > "${RENDERED}"
echo "PASS: generated chart renders"

VARS="$("${WORK}/venv/bin/python" -c 'import sys,yaml; print(" ".join(yaml.safe_load(open(sys.argv[1]))["components"][0]["charts"][0]["escape-template-variables"]))' "${CONFIG}")"
for v in ${VARS}; do
  grep -q "{{${v}}}" "${RENDERED}" || { echo "FAIL: {{${v}}} is missing from the rendered AddOnTemplate"; exit 1; }
done
echo "PASS: every AddOnTemplate variable survives generation"

ADC_NS="$("${WORK}/venv/bin/python" -c 'import sys,yaml; print(" ".join(d["metadata"].get("namespace","") for d in yaml.safe_load_all(open(sys.argv[1])) if d and d.get("kind")=="AddOnDeploymentConfig"))' "${RENDERED}")"
[[ "${ADC_NS}" == "${GLOBAL_NAMESPACE}" ]] \
  || { echo "FAIL: AddOnDeploymentConfig is in '${ADC_NS}', expected ${GLOBAL_NAMESPACE}"; exit 1; }
echo "PASS: AddOnDeploymentConfig follows global.namespace (${GLOBAL_NAMESPACE})"

# The AddOnDeploymentConfig values must reach the generated chart as runtime
# expressions: defaults with no override, the override value when one is set.
adc_values() {
  "${WORK}/venv/bin/python" -c '
import sys, yaml
for d in yaml.safe_load_all(open(sys.argv[1])):
    if d and d.get("kind") == "AddOnDeploymentConfig":
        s = d["spec"]
        print("agentInstallNamespace=" + s["agentInstallNamespace"])
        for v in s["customizedVariables"]:
            print(v["name"] + "=" + v["value"])
' "$1"
}
EXPECTED_DEFAULTS="agentInstallNamespace=cert-manager-operator
OPERATOR_GROUP_NAME=cert-manager-operator
SUBSCRIPTION_NAME=openshift-cert-manager-operator
CHANNEL=stable-v1
CATALOG_SOURCE=redhat-operators
CATALOG_SOURCE_NAMESPACE=openshift-marketplace
UPGRADE_APPROVAL=Automatic"
[[ "$(adc_values "${RENDERED}")" == "${EXPECTED_DEFAULTS}" ]]   || { echo "FAIL: AddOnDeploymentConfig values with no override are not the defaults:"; adc_values "${RENDERED}"; exit 1; }
echo "PASS: AddOnDeploymentConfig values default with no MCE override"

OVERRIDDEN="${WORK}/overridden.yaml"
OVERRIDES=(operator_namespace=ns-under-test operator_group_name=og-under-test
  subscription_name=sub-under-test operator_package=pkg-under-test channel=channel-under-test
  catalog_source=cs-under-test catalog_source_namespace=csns-under-test upgrade_approval=Manual)
SET_ARGS=()
for o in "${OVERRIDES[@]}"; do SET_ARGS+=(--set "global.templateOverrides.cert_manager_addon_${o}"); done
helm template cert-manager-addon "${CHART}" --set global.namespace="${GLOBAL_NAMESPACE}" "${SET_ARGS[@]}" > "${OVERRIDDEN}"
EXPECTED_OVERRIDES="agentInstallNamespace=ns-under-test
OPERATOR_GROUP_NAME=og-under-test
SUBSCRIPTION_NAME=sub-under-test
CHANNEL=channel-under-test
CATALOG_SOURCE=cs-under-test
CATALOG_SOURCE_NAMESPACE=csns-under-test
UPGRADE_APPROVAL=Manual"
[[ "$(adc_values "${OVERRIDDEN}")" == "${EXPECTED_OVERRIDES}" ]]   || { echo "FAIL: AddOnDeploymentConfig values do not follow the MCE overrides:"; adc_values "${OVERRIDDEN}"; exit 1; }
echo "PASS: every AddOnDeploymentConfig value follows its MCE override key"

# The operator package is pinned: the Subscription always installs
# openshift-cert-manager-operator, and the old override key
# cert_manager_addon_operator_package (set above) changes nothing.
sub_package() {
  "${WORK}/venv/bin/python" -c '
import sys, yaml
for d in yaml.safe_load_all(open(sys.argv[1])):
    if d and d.get("kind") == "AddOnTemplate":
        for m in d["spec"]["agentSpec"]["workload"]["manifests"]:
            if m.get("kind") == "Subscription":
                print(m["spec"]["name"])
' "$1"
}
for f in "${RENDERED}" "${OVERRIDDEN}"; do
  [[ "$(sub_package "${f}")" == "openshift-cert-manager-operator" ]] \
    || { echo "FAIL: Subscription package is '$(sub_package "${f}")', expected openshift-cert-manager-operator"; exit 1; }
done
! grep -q 'pkg-under-test' "${OVERRIDDEN}" \
  || { echo "FAIL: the cert_manager_addon_operator_package override reached the generated chart"; exit 1; }
echo "PASS: Subscription package is pinned to openshift-cert-manager-operator; the override key is ignored"
