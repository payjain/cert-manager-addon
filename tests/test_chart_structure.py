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

    # The installer generator reads every template with yaml.safe_load and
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
    # to the managed cluster literally, and the Subscription never resolves.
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

    # Subscription.spec.installPlanApproval is an enum of Automatic or Manual.
    # It is a variable here, so its default must be valid.
    def test_install_plan_approval_resolves_to_a_valid_enum(self):
        sub = self._subscription()
        raw = str(sub["spec"]["installPlanApproval"])
        adc = self.one("AddOnDeploymentConfig")
        values = {v["name"]: v["value"] for v in adc["spec"].get("customizedVariables", [])}
        resolved = VAR_RE.sub(lambda m: str(values.get(m.group(1), m.group(0))), raw)
        self.assertIn(
            resolved, {"Automatic", "Manual"},
            f"installPlanApproval resolves to {resolved!r}; OLM allows only Automatic or Manual",
        )

    # The Subscription settings must come from AddOnDeploymentConfig
    # variables, so they can be changed per cluster without editing the chart.
    def test_subscription_settings_are_variables(self):
        spec = self._subscription()["spec"]
        for field in ("name", "channel", "source", "sourceNamespace", "installPlanApproval"):
            with self.subTest(field=field):
                self.assertRegex(
                    str(spec.get(field, "")), r"^\{\{[A-Z_][A-Z0-9_]*\}\}$",
                    f"Subscription spec.{field} is hard-coded; use an AddOnDeploymentConfig variable",
                )

    # MCE ships no GRC, so nothing on a managed cluster would enforce policy
    # resources. The operator must be installed with plain OLM objects.
    def test_no_grc_dependency(self):
        manifests = self.one("AddOnTemplate")["spec"]["agentSpec"]["workload"]["manifests"]
        for m in manifests:
            with self.subTest(manifest=f"{m['kind']}/{m['metadata']['name']}"):
                self.assertNotIn("policy.open-cluster-management.io", m["apiVersion"])
        kinds = {m["kind"] for m in manifests}
        self.assertTrue({"OperatorGroup", "Subscription"} <= kinds)

    # The work agent's default "admin" binding does not cover OperatorGroups,
    # so the template must aggregate a ClusterRole that does.
    def test_work_agent_can_manage_operatorgroups(self):
        manifests = self.one("AddOnTemplate")["spec"]["agentSpec"]["workload"]["manifests"]
        roles = [
            m for m in manifests
            if m["kind"] == "ClusterRole"
            and m["metadata"].get("labels", {}).get("open-cluster-management.io/aggregate-to-work") == "true"
        ]
        self.assertTrue(
            any(
                "operators.coreos.com" in r.get("apiGroups", [])
                and "operatorgroups" in r.get("resources", [])
                for role in roles for r in role.get("rules", [])
            ),
            "no aggregate-to-work ClusterRole grants operatorgroups",
        )

    # The operator namespace is the AddOnDeploymentConfig's
    # agentInstallNamespace (the managed-serviceaccount pattern): the add-on
    # framework moves every namespaced manifest into it and renames the
    # Namespace. The default must match the namespace written in the template,
    # and the feedback rule must not pin a namespace, or it stops matching
    # when a cluster uses another one.
    def test_operator_namespace_is_the_agent_install_namespace(self):
        adc = self.one("AddOnDeploymentConfig")
        default_ns = adc["spec"].get("agentInstallNamespace")
        self.assertTrue(default_ns, "agentInstallNamespace must be set; the API defaults an omitted value to open-cluster-management-agent-addon")

        agent_spec = self.one("AddOnTemplate")["spec"]["agentSpec"]
        for m in agent_spec["workload"]["manifests"]:
            with self.subTest(manifest=f"{m['kind']}/{m['metadata']['name']}"):
                if m["kind"] == "Namespace":
                    self.assertEqual(m["metadata"]["name"], default_ns)
                elif "namespace" in m["metadata"]:
                    self.assertEqual(m["metadata"]["namespace"], default_ns)

        for mc in agent_spec["manifestConfigs"]:
            with self.subTest(feedback=mc["resourceIdentifier"]["name"]):
                self.assertEqual(mc["resourceIdentifier"].get("namespace"), "*")

    # A ClusterManagementAddOn referencing a config the chart does not ship
    # leaves the add-on installing nothing, with no error.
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

    # Same install strategy as the managed-serviceaccount toggle chart in
    # backplane-operator: every cluster through the MCE-owned global Placement.
    # The chart must not ship that Placement or a binding for it; MCE does.
    def test_install_strategy_matches_managed_serviceaccount(self):
        cma = self.one("ClusterManagementAddOn")
        self.assertEqual(
            cma["spec"].get("installStrategy"),
            {
                "type": "Placements",
                "placements": [
                    {
                        "name": "global",
                        "namespace": "open-cluster-management-global-set",
                        "rolloutStrategy": {"type": "All"},
                    }
                ],
            },
        )
        for kind in ("Placement", "ManagedClusterSetBinding"):
            self.assertNotIn(kind, self.by_kind, f"chart ships a {kind}; the global Placement comes from MCE")

    # Templates land on customer clusters: keep explanations in the README.
    def test_templates_have_no_comments(self):
        for name in sorted(os.listdir(TEMPLATE_DIR)):
            if not name.endswith(".yaml"):
                continue
            with open(os.path.join(TEMPLATE_DIR, name)) as f:
                for n, line in enumerate(f, 1):
                    self.assertFalse(line.lstrip().startswith("#"), f"{name}:{n} has a comment; move it to the README")

    # Same as managed-serviceaccount: the operator namespace is marked as an
    # add-on namespace, so the klusterlet syncs its pull secret and TLS profile
    # into it.
    def test_operator_namespace_is_labelled_as_addon_namespace(self):
        manifests = self.one("AddOnTemplate")["spec"]["agentSpec"]["workload"]["manifests"]
        namespaces = [m for m in manifests if m["kind"] == "Namespace"]
        self.assertEqual(len(namespaces), 1)
        self.assertEqual(
            namespaces[0]["metadata"].get("labels", {}).get("addon.open-cluster-management.io/namespace"), "true",
        )

    # Removal semantics (per review): namespaces are kept (orphaned),
    # everything else the add-on created is deleted.
    def test_only_namespaces_are_orphaned_on_removal(self):
        orphan = "addon.open-cluster-management.io/deletion-orphan"
        manifests = self.one("AddOnTemplate")["spec"]["agentSpec"]["workload"]["manifests"]
        for m in manifests:
            name = m["metadata"]["name"]
            annotations = m["metadata"].get("annotations") or {}
            with self.subTest(manifest=f"{m['kind']}/{name}"):
                if m["kind"] == "Namespace":
                    self.assertIn(orphan, annotations, "namespaces must be kept on removal")
                else:
                    self.assertNotIn(orphan, annotations, f"{m['kind']}/{name} must be deleted on removal")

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

    # The AddOnDeploymentConfig lives in the MCE namespace, which is not fixed.
    # Both it and the ClusterManagementAddOn reference to it must follow
    # global.namespace rather than a literal namespace.
    def test_config_namespace_follows_global_namespace(self):
        expr = "{{ .Values.global.namespace }}"
        adc = self.one("AddOnDeploymentConfig")
        cma = self.one("ClusterManagementAddOn")
        self.assertEqual(adc["metadata"]["namespace"], "open-cluster-management",
                         "rendered with the chart default")
        for name in ("addondeploymentconfig.yaml", "clustermanagementaddon.yaml"):
            with self.subTest(template=name), open(os.path.join(TEMPLATE_DIR, name), encoding="utf-8") as fh:
                self.assertIn(f"namespace: '{expr}'", fh.read())
        out = subprocess.run(
            ["helm", "template", "cert-manager-addon", CHART, "--set", "global.namespace=multicluster-engine"],
            capture_output=True, text=True, check=True,
        ).stdout
        docs = [d for d in yaml.safe_load_all(out) if d]
        adc_ns = next(d for d in docs if d["kind"] == "AddOnDeploymentConfig")["metadata"]["namespace"]
        ref_ns = next(
            c["namespace"]
            for d in docs if d["kind"] == "ClusterManagementAddOn"
            for c in d["spec"]["defaultConfigs"] if c["resource"] == "addondeploymentconfigs"
        )
        self.assertEqual((adc_ns, ref_ns), ("multicluster-engine", "multicluster-engine"))

    def _subscription(self):
        manifests = self.one("AddOnTemplate")["spec"]["agentSpec"]["workload"]["manifests"]
        subs = [m for m in manifests if m["kind"] == "Subscription"]
        self.assertEqual(len(subs), 1)
        return subs[0]


if __name__ == "__main__":
    unittest.main(verbosity=2)
