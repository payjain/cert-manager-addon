#!/usr/bin/env bash
# Runs the MCE installer's chart generator (stolostron/installer-dev-tools,
# generate-charts.py) on this checkout with hack/charts-config-entry.yaml, the
# way backplane-operator pulls the chart, then renders the generated chart with
# the MCE namespace and checks that every AddOnTemplate variable survived.
#
# Needs: git, helm, python3. Set INSTALLER_DEV_TOOLS_REF / BACKPLANE_REF to pin.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="${REPO_ROOT}/hack/charts-config-entry.yaml"
INSTALLER_DEV_TOOLS_REF="${INSTALLER_DEV_TOOLS_REF:-main}"
BACKPLANE_REF="${BACKPLANE_REF:-main}"
MCE_NS="${MCE_NS:-multicluster-engine}"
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
helm template cert-manager-addon "${CHART}" --set global.namespace="${MCE_NS}" > "${RENDERED}"
echo "PASS: generated chart renders"

VARS="$("${WORK}/venv/bin/python" -c 'import sys,yaml; print(" ".join(yaml.safe_load(open(sys.argv[1]))["components"][0]["charts"][0]["escape-template-variables"]))' "${CONFIG}")"
for v in ${VARS}; do
  grep -q "{{${v}}}" "${RENDERED}" || { echo "FAIL: {{${v}}} is missing from the rendered AddOnTemplate"; exit 1; }
done
echo "PASS: every AddOnTemplate variable survives generation"

ADC_NS="$("${WORK}/venv/bin/python" -c 'import sys,yaml; print(" ".join(d["metadata"].get("namespace","") for d in yaml.safe_load_all(open(sys.argv[1])) if d and d.get("kind")=="AddOnDeploymentConfig"))' "${RENDERED}")"
[[ "${ADC_NS}" == "${MCE_NS}" ]] \
  || { echo "FAIL: AddOnDeploymentConfig is in '${ADC_NS}', expected ${MCE_NS}"; exit 1; }
echo "PASS: AddOnDeploymentConfig follows global.namespace (${MCE_NS})"
