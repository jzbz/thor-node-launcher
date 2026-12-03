#!/usr/bin/env python3
"""Tests for least-privilege RBAC, gateway ServiceAccount token isolation, ConfigMap volume modes, and daemon egress exclusions."""

import pathlib
import subprocess
import unittest
import yaml

REPO = pathlib.Path(__file__).resolve().parent.parent
TOKEN_PATH = "/var/run/secrets/kubernetes.io/serviceaccount"


def helm_template(chart: str, values_files=(), sets=()):
    cmd = ["helm", "template", "release", str(REPO / chart)]
    for vf in values_files:
        cmd += ["-f", str(REPO / vf)]
    for k, v in sets:
        cmd += ["--set", f"{k}={v}"]
    res = subprocess.run(cmd, check=True, capture_output=True, text=True)
    return [d for d in yaml.safe_load_all(res.stdout) if d]


class RbacAndEgressTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        # thornode-stack/charts is gitignored: build it from the local file:// charts so
        # the rendered subcharts are the ones in this checkout (as test-xmr-signer.py does).
        subprocess.run(
            ["helm", "dependency", "build", str(REPO / "thornode-stack"), "--skip-refresh"],
            check=True,
            capture_output=True,
        )

    def test_rbac_no_wildcard_configmap_or_service_writes(self):
        for net in ("mainnet", "stagenet", "chainnet"):
            for gw_enabled in ("true", "false"):
                with self.subTest(net=net, gateway_enabled=gw_enabled):
                    docs = helm_template(
                        "thornode-stack",
                        values_files=[f"thornode-stack/{net}.yaml"],
                        sets=[
                            ("global.net", net),
                            ("global.gateway.enabled", gw_enabled),
                            ("gateway.enabled", gw_enabled),
                            ("global.mnemonicSecret", "thornode-mnemonic"),
                            ("global.passwordSecret", "thornode-password"),
                        ],
                    )
                    roles = {d["metadata"]["name"]: d for d in docs if d["kind"] == "Role"}
                    expected_roles = ["thornode", "bifrost"] + (["gateway"] if gw_enabled == "true" else [])
                    for name in expected_roles:
                        self.assertIn(name, roles, f"missing Role {name}")
                        expected_svc = "gateway" if gw_enabled == "true" else name
                        for rule in roles[name]["rules"]:
                            resources = set(rule.get("resources", []))
                            verbs = set(rule.get("verbs", []))
                            rnames = rule.get("resourceNames", [])
                            if "configmaps" in resources and not rnames:
                                self.assertEqual(
                                    verbs,
                                    {"create"},
                                    f"{name} Role has unscoped ConfigMap access beyond create: {rule}",
                                )
                            elif "configmaps" in resources:
                                self.assertEqual(
                                    rnames,
                                    [f"{name}-external-ip"],
                                    f"{name} Role scopes ConfigMaps to an unexpected name: {rule}",
                                )
                            if "services" in resources:
                                self.assertEqual(
                                    rnames,
                                    [expected_svc],
                                    f"{name} Role has unexpected Service scope: {rule}",
                                )
                            if resources & {"configmaps", "services"}:
                                self.assertFalse(
                                    verbs & {"list", "watch", "*"},
                                    f"{name} Role grants list/watch on {sorted(resources)}: {rule}",
                                )

    def test_gateway_runtime_container_gets_no_service_account_token(self):
        docs = helm_template(
            "thornode-stack",
            values_files=["thornode-stack/mainnet.yaml"],
            sets=[
                ("global.net", "mainnet"),
                ("global.mnemonicSecret", "thornode-mnemonic"),
                ("global.passwordSecret", "thornode-password"),
            ],
        )
        gw_sa = next(
            d for d in docs if d["kind"] == "ServiceAccount" and d["metadata"]["name"] == "gateway"
        )
        self.assertIs(gw_sa.get("automountServiceAccountToken"), False)

        gw = next(
            d for d in docs if d["kind"] == "Deployment" and d["metadata"]["name"] == "gateway"
        )
        gw_spec = gw["spec"]["template"]["spec"]
        self.assertIs(gw_spec.get("automountServiceAccountToken"), False)

        gw_runtime = next(c for c in gw_spec["containers"] if c["name"] == "gateway")
        self.assertNotIn(TOKEN_PATH, [m["mountPath"] for m in gw_runtime.get("volumeMounts", [])])

        gw_init = next(c for c in gw_spec["initContainers"] if c["name"] == "init-external-ip")
        init_mount = next(m for m in gw_init["volumeMounts"] if m["mountPath"] == TOKEN_PATH)
        self.assertTrue(init_mount["readOnly"])
        volumes = {v["name"]: v for v in gw_spec["volumes"]}
        self.assertIn("projected", volumes[init_mount["name"]])

    def test_configmap_volume_modes_not_world_writable(self):
        docs = helm_template(
            "thornode-stack",
            values_files=["thornode-stack/mainnet.yaml"],
            sets=[
                ("global.net", "mainnet"),
                ("global.mnemonicSecret", "thornode-mnemonic"),
                ("global.passwordSecret", "thornode-password"),
            ],
        )
        gw = next(d for d in docs if d["kind"] == "Deployment" and d["metadata"]["name"] == "gateway")
        for vol in gw["spec"]["template"]["spec"]["volumes"]:
            if "configMap" in vol:
                self.assertEqual(vol["configMap"]["defaultMode"], 0o555)

        cfn = next(
            d for d in docs if d["kind"] == "CosmosFullNode" and d["metadata"]["name"] == "thornode"
        )
        for vol in cfn["spec"]["podTemplate"]["volumes"]:
            if vol["name"] == "scripts":
                self.assertEqual(vol["configMap"]["defaultMode"], 0o555)
            elif vol["name"] == "configs":
                self.assertEqual(vol["configMap"]["defaultMode"], 0o444)

        bf_pod = cfn["spec"]["additionalVersionedPods"][0]
        for vol in bf_pod["volumes"]:
            if vol["name"] == "scripts":
                self.assertEqual(vol["configMap"]["defaultMode"], 0o555)

    def test_external_egress_only_blocks_imds_and_cgnat(self):
        docs = helm_template(
            "thornode-stack",
            values_files=["thornode-stack/mainnet.yaml"],
            sets=[("global.net", "mainnet")],
        )
        np = next(
            d for d in docs if d["kind"] == "NetworkPolicy" and d["metadata"]["name"] == "external-egress-only"
        )
        egress = np["spec"]["egress"]
        ip_rule = next(
            r for r in egress if any(t.get("ipBlock", {}).get("cidr") == "0.0.0.0/0" for t in (r.get("to") or []))
        )
        exc = ip_rule["to"][0]["ipBlock"]["except"]
        for cidr in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16", "100.64.0.0/10"):
            self.assertIn(cidr, exc)
        dns_ports = {(p["protocol"], p["port"]) for r in egress for p in r.get("ports", []) if p.get("port") == 53}
        self.assertEqual(dns_ports, {("UDP", 53), ("TCP", 53)})
        # Only UDP/53 may go to any destination; TCP/53 must be limited to cluster DNS
        # and configured resolver CIDRs.
        tcp_dns_rules = [
            r
            for r in egress
            if any(p.get("protocol") == "TCP" and p.get("port") == 53 for p in r.get("ports", []))
        ]
        self.assertEqual(len(tcp_dns_rules), 1)
        expected_kube_dns = {
            "namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "kube-system"}},
            "podSelector": {"matchLabels": {"k8s-app": "kube-dns"}},
        }
        self.assertEqual(tcp_dns_rules[0]["ports"], [{"protocol": "TCP", "port": 53}])
        self.assertEqual(
            tcp_dns_rules[0]["to"],
            [expected_kube_dns, {"ipBlock": {"cidr": "169.254.20.10/32"}}],
        )

    def test_external_egress_only_tcp_dns_resolver_override(self):
        docs = helm_template(
            "thornode-stack",
            values_files=["thornode-stack/mainnet.yaml"],
            sets=[
                ("global.net", "mainnet"),
                ("common.networkPolicy.dnsTcpCidrs", "{169.254.169.254/32}"),
            ],
        )
        np = next(
            d for d in docs if d["kind"] == "NetworkPolicy" and d["metadata"]["name"] == "external-egress-only"
        )
        egress = np["spec"]["egress"]
        ip_rule = next(
            r for r in egress if any(t.get("ipBlock", {}).get("cidr") == "0.0.0.0/0" for t in (r.get("to") or []))
        )
        self.assertIn("169.254.0.0/16", ip_rule["to"][0]["ipBlock"]["except"])
        tcp_dns_rules = [
            r
            for r in egress
            if any(p.get("protocol") == "TCP" and p.get("port") == 53 for p in r.get("ports", []))
        ]
        self.assertEqual(len(tcp_dns_rules), 1)
        self.assertEqual(tcp_dns_rules[0]["ports"], [{"protocol": "TCP", "port": 53}])
        self.assertEqual(
            tcp_dns_rules[0]["to"],
            [
                {
                    "namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "kube-system"}},
                    "podSelector": {"matchLabels": {"k8s-app": "kube-dns"}},
                },
                {"ipBlock": {"cidr": "169.254.169.254/32"}},
            ],
        )

        # Emptying dnsTcpCidrs leaves only the kube-dns pod selector.
        docs_empty = helm_template(
            "thornode-stack",
            values_files=["thornode-stack/mainnet.yaml"],
            sets=[
                ("global.net", "mainnet"),
                ("common.networkPolicy.dnsTcpCidrs", "{}"),
            ],
        )
        np_empty = next(
            d for d in docs_empty if d["kind"] == "NetworkPolicy" and d["metadata"]["name"] == "external-egress-only"
        )
        tcp_dns_empty = [
            r
            for r in np_empty["spec"]["egress"]
            if any(p.get("protocol") == "TCP" and p.get("port") == 53 for p in r.get("ports", []))
        ]
        self.assertEqual(len(tcp_dns_empty), 1)
        self.assertEqual(
            tcp_dns_empty[0]["to"],
            [
                {
                    "namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "kube-system"}},
                    "podSelector": {"matchLabels": {"k8s-app": "kube-dns"}},
                }
            ],
        )


if __name__ == "__main__":
    unittest.main()
