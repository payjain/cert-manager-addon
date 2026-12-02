#!/usr/bin/env python3
"""Offline structural checks for charts/cert-manager-addon.

These run without a cluster and are the fast counterpart to
test/e2e/validate.sh, which needs a live hub. Each assertion here guards a
failure mode that has actually occurred in this repository -- see the comment
above each test.

Run:  python3 -m unittest discover -s tests -v
      make test-structure
"""

import os
import re
import subprocess
import unittest

import yaml

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CHART = os.path.join(REPO_ROOT, "charts", "cert-manager-addon")
TEMPLATE_DIR = os.path.join(CHART, "templates")

# Variables the add-on framework substitutes itself; they are expected to
# survive rendering and need no AddOnDeploymentConfig entry.
BUILTIN_VARS = {
    "CLUSTER_NAME",
    "INSTALL_NAMESPACE",
    "HUB_KUBECONFIG",
    "MANAGED_KUBECONFIG",
    "CLUSTER_ID",
}

VAR_RE = re.compile(r"\{\{([A-Z_][A-Z0-9_]*)\}\}")


def render_chart():
    out = subprocess.run(
        ["helm", "template", "cert-manager-addon", CHART],
        capture_output=True, text=True, check=True,
    ).stdout
    return [d for d in yaml.safe_load_all(out) if d]


class ChartStructure(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.docs = render_chart()
        cls.by_kind = {}
        for d in cls.docs:
            cls.by_kind.setdefault(d["kind"], []).append(d)

    def one(self, kind):
        items = self.by_kind.get(kind, [])
        self.assertEqual(len(items), 1, f"expected exactly one {kind}, got {len(items)}")
        return items[0]

    # The ACM installer generator reads every template with yaml.safe_load and
    # dumps it back. Line-level Helm control flow is not valid YAML, so it
    # would make the generator skip the chart -- silently, at build time.
    def test_templates_parse_as_plain_yaml(self):
        for name in sorted(os.listdir(TEMPLATE_DIR)):
            path = os.path.join(TEMPLATE_DIR, name)
            with self.subTest(template=name), open(path, encoding="utf-8") as fh:
                try:
                    list(yaml.safe_load_all(fh))
                except yaml.YAMLError as err:
                    self.fail(f"{name} is not loadable by yaml.safe_load: {err}")

    # Regression guard. manifestConfigs previously sat under
    # spec.agentSpec.workload, which the AddOnTemplate CRD rejects with
    # 'unknown field "spec.agentSpec.workload.manifestConfigs"'. YAML linting
    # cannot see this because the structure is valid YAML.
    def test_manifest_configs_is_a_sibling_of_workload(self):
        agent_spec = self.one("AddOnTemplate")["spec"]["agentSpec"]
        self.assertIn("manifestConfigs", agent_spec)
        self.assertNotIn(
            "manifestConfigs", agent_spec.get("workload", {}),
            "manifestConfigs must sit on spec.agentSpec, not spec.agentSpec.workload",
        )

    # An AddOnTemplate variable with no matching customizedVariable is applied
    # to the managed cluster literally. For upgradeApproval that trips the
    # OperatorPolicy enum and the add-on never installs.
    def test_every_template_variable_has_a_value(self):
        template_text = yaml.safe_dump(self.one("AddOnTemplate"))
        used = set(VAR_RE.findall(template_text))
        adc = self.one("AddOnDeploymentConfig")
        defined = {v["name"] for v in adc["spec"].get("customizedVariables", [])}
        missing = used - defined - BUILTIN_VARS
        self.assertFalse(
            missing,
            f"AddOnTemplate uses variables with no customizedVariable: {sorted(missing)}",
        )

    # OperatorPolicy.spec.upgradeApproval is a required enum of Automatic or
    # None. It may be a variable here, but then its default must be valid.
    def test_upgrade_approval_resolves_to_a_valid_enum(self):
        policy = self._operator_policy()
        raw = str(policy["spec"]["upgradeApproval"])
        adc = self.one("AddOnDeploymentConfig")
        values = {v["name"]: v["value"] for v in adc["spec"].get("customizedVariables", [])}
        resolved = VAR_RE.sub(lambda m: str(values.get(m.group(1), m.group(0))), raw)
        self.assertIn(
            resolved, {"Automatic", "None"},
            f"upgradeApproval resolves to {resolved!r}; the CRD allows only Automatic or None",
        )

    # Setting agentInstallNamespace makes the framework relocate every
    # namespaced manifest into the agent install namespace, which would move
    # the OperatorPolicy and its RBAC out of open-cluster-management-policies.
    def test_agent_install_namespace_is_empty(self):
        adc = self.one("AddOnDeploymentConfig")
        self.assertEqual(adc["spec"].get("agentInstallNamespace", ""), "")

    # A ClusterManagementAddOn referencing a config or placement the chart does
    # not ship leaves the add-on installing nothing, with no error.
    def test_cma_references_resolve_within_the_chart(self):
        cma = self.one("ClusterManagementAddOn")
        shipped = {(d["kind"], d["metadata"]["name"]) for d in self.docs}

        wanted = {
            "addontemplates": "AddOnTemplate",
            "addondeploymentconfigs": "AddOnDeploymentConfig",
        }
        for cfg in cma["spec"].get("defaultConfigs", []):
            kind = wanted.get(cfg["resource"])
            if kind:
                self.assertIn(
                    (kind, cfg["name"]), shipped,
                    f"defaultConfigs references {kind}/{cfg['name']}, which the chart does not ship",
                )

        placement = self.one("Placement")
        refs = cma["spec"]["installStrategy"]["placements"]
        self.assertTrue(
            any(
                r["name"] == placement["metadata"]["name"]
                and r["namespace"] == placement["metadata"]["namespace"]
                for r in refs
            ),
            "installStrategy does not reference the Placement shipped by the chart",
        )

    # Removing the add-on must not take cert-manager with it. The OperatorPolicy
    # is the one manifest that is meant to go.
    def test_persistent_manifests_are_orphaned_on_removal(self):
        orphan = "addon.open-cluster-management.io/deletion-orphan"
        manifests = self.one("AddOnTemplate")["spec"]["agentSpec"]["workload"]["manifests"]
        for m in manifests:
            name = m["metadata"]["name"]
            annotations = m["metadata"].get("annotations", {})
            with self.subTest(manifest=f"{m['kind']}/{name}"):
                if m["kind"] == "OperatorPolicy":
                    self.assertNotIn(orphan, annotations)
                else:
                    self.assertIn(
                        orphan, annotations,
                        f"{m['kind']}/{name} would be deleted on opt-out",
                    )

    # The installer generator's escape step is not idempotent. A template that
    # is already escaped must not be escaped again, or Helm cannot parse it.
    def test_no_double_escaped_variables(self):
        for name in sorted(os.listdir(TEMPLATE_DIR)):
            with open(os.path.join(TEMPLATE_DIR, name), encoding="utf-8") as fh:
                text = fh.read()
            with self.subTest(template=name):
                self.assertNotIn(
                    "{{ `{{ `", text,
                    "doubly-escaped template variable; Helm cannot parse this",
                )

    def _operator_policy(self):
        manifests = self.one("AddOnTemplate")["spec"]["agentSpec"]["workload"]["manifests"]
        policies = [m for m in manifests if m["kind"] == "OperatorPolicy"]
        self.assertEqual(len(policies), 1)
        return policies[0]


if __name__ == "__main__":
    unittest.main(verbosity=2)
