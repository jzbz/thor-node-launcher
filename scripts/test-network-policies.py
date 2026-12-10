#!/usr/bin/env python3
"""Tests for opt-in Ingress/Egress NetworkPolicies across thornode-stack."""

import pathlib
import subprocess
import unittest
import yaml

REPO = pathlib.Path(__file__).resolve().parent.parent


def helm_template(chart: str, values_files=(), sets=()):
    cmd = ["helm", "template", "release", str(REPO / chart)]
    for vf in values_files:
        cmd += ["-f", str(REPO / vf)]
    for k, v in sets:
        cmd += ["--set", f"{k}={v}"]
    res = subprocess.run(cmd, check=True, capture_output=True, text=True)
    return [d for d in yaml.safe_load_all(res.stdout) if d]


class NetworkPolicyTests(unittest.TestCase):
    OPT_IN_POLICIES = (
        "daemon-ingress-restricted",
        "gaia-daemon-ingress-restricted",
        "gateway",
        "thornode",
        "bifrost",
    )

    @classmethod
    def setUpClass(cls):
        # thornode-stack/charts is gitignored: build it from the local file:// charts so
        # the rendered subcharts are the ones in this checkout.
        subprocess.run(
            ["helm", "dependency", "build", str(REPO / "thornode-stack"), "--skip-refresh"],
            check=True,
            capture_output=True,
        )

    def test_disabled_by_default(self):
        docs = helm_template(
            "thornode-stack",
            values_files=["thornode-stack/mainnet.yaml"],
            sets=[("global.net", "mainnet")],
        )
        np_names = {d["metadata"]["name"] for d in docs if d["kind"] == "NetworkPolicy"}
        for name in self.OPT_IN_POLICIES:
            self.assertNotIn(name, np_names)

    def test_enabled_via_global_flag_across_networks(self):
        for net in ("mainnet", "stagenet", "chainnet"):
            with self.subTest(net=net):
                docs = helm_template(
                    "thornode-stack",
                    values_files=[f"thornode-stack/{net}.yaml"],
                    sets=[
                        ("global.net", net),
                        ("global.networkPolicy.enabled", "true"),
                    ],
                )
                nps = {d["metadata"]["name"]: d for d in docs if d["kind"] == "NetworkPolicy"}
                for name in self.OPT_IN_POLICIES:
                    self.assertIn(name, nps, f"missing NetworkPolicy {name} on {net}")

                for name in ("gateway", "thornode", "bifrost"):
                    self.assertEqual(set(nps[name]["spec"]["policyTypes"]), {"Ingress", "Egress"})
                for name in ("daemon-ingress-restricted", "gaia-daemon-ingress-restricted"):
                    self.assertEqual(nps[name]["spec"]["policyTypes"], ["Ingress"])

    def test_multi_validator_cross_namespace_daemons_and_erpc_allowed(self):
        docs = helm_template(
            "thornode-stack",
            values_files=["thornode-stack/mainnet.yaml"],
            sets=[
                ("global.net", "mainnet"),
                ("global.networkPolicy.enabled", "true"),
            ],
        )
        nps = {d["metadata"]["name"]: d for d in docs if d["kind"] == "NetworkPolicy"}

        # daemon-ingress-restricted allows bifrost and erpc from any namespace
        daemon_from = nps["daemon-ingress-restricted"]["spec"]["ingress"][0]["from"][0]
        self.assertEqual(daemon_from["podSelector"]["matchLabels"], {"app-name": "bifrost"})
        self.assertEqual(daemon_from["namespaceSelector"], {})
        daemon_erpc = [
            r
            for r in nps["daemon-ingress-restricted"]["spec"]["ingress"]
            if any(
                t.get("podSelector", {}).get("matchLabels") == {"app.kubernetes.io/name": "erpc"}
                and t.get("namespaceSelector") == {}
                for t in r.get("from", [])
            )
            and any(p.get("port") == 8545 for p in r.get("ports", []))
        ]
        self.assertTrue(daemon_erpc, "daemon-ingress-restricted missing erpc -> 8545 rule")

        # bifrost egress allows chain daemons, gaia-daemon, and erpc across namespaces
        bf_egress = nps["bifrost"]["spec"]["egress"]
        for expected_label in (
            {"network-policy": "external-egress-only"},
            {"app.kubernetes.io/name": "gaia-daemon"},
            {"app.kubernetes.io/name": "erpc"},
        ):
            match = [
                r
                for r in bf_egress
                if any(
                    t.get("podSelector", {}).get("matchLabels") == expected_label
                    and t.get("namespaceSelector") == {}
                    for t in r.get("to", [])
                )
            ]
            self.assertTrue(match, f"bifrost egress missing cross-namespace rule for {expected_label}")

        # bifrost egress allows peer validator gateways across namespaces on p2p (5040) and http (6040)
        gateway_egress = [
            r
            for r in bf_egress
            if any(
                t.get("podSelector", {}).get("matchLabels") == {"app.kubernetes.io/name": "gateway"}
                and t.get("namespaceSelector") == {}
                for t in r.get("to", [])
            )
            and {p.get("port") for p in r.get("ports", []) if p.get("protocol") == "TCP"}
            >= {5040, 6040}
        ]
        self.assertTrue(
            gateway_egress,
            "bifrost egress missing cross-namespace gateway rule on TCP 5040/6040",
        )

        # thornode egress also allows peer validator gateways across namespaces (p2p/rpc/api)
        tn_gateway_egress = [
            r
            for r in nps["thornode"]["spec"]["egress"]
            if any(
                t.get("podSelector", {}).get("matchLabels") == {"app.kubernetes.io/name": "gateway"}
                and t.get("namespaceSelector") == {}
                for t in r.get("to", [])
            )
            and {p.get("port") for p in r.get("ports", []) if p.get("protocol") == "TCP"}
            >= {27146, 27147, 1317}
        ]
        self.assertTrue(
            tn_gateway_egress,
            "thornode egress missing cross-namespace gateway rule on TCP 27146/27147/1317",
        )

        # bifrost ingress allows erpc prefetch sidecar on port 6040 across namespaces
        bf_ingress = nps["bifrost"]["spec"]["ingress"]
        erpc_in = [
            r
            for r in bf_ingress
            if any(
                t.get("podSelector", {}).get("matchLabels") == {"app.kubernetes.io/name": "erpc"}
                and t.get("namespaceSelector") == {}
                for t in r.get("from", [])
            )
            and any(p.get("port") == 6040 for p in r.get("ports", []))
        ]
        self.assertTrue(erpc_in, "bifrost ingress missing erpc -> 6040 rule")

    def test_thornode_ebifrost_and_link_local_exclusions(self):
        docs = helm_template(
            "thornode-stack",
            values_files=["thornode-stack/mainnet.yaml"],
            sets=[
                ("global.net", "mainnet"),
                ("global.networkPolicy.enabled", "true"),
            ],
        )
        nps = {d["metadata"]["name"]: d for d in docs if d["kind"] == "NetworkPolicy"}

        # ebifrost port 50051 on thornode is reachable only from bifrost
        ebifrost_rules = [
            r
            for r in nps["thornode"]["spec"]["ingress"]
            if any(p.get("port") == 50051 for p in r.get("ports", []))
        ]
        self.assertEqual(len(ebifrost_rules), 1)
        self.assertEqual(
            ebifrost_rules[0]["from"][0]["podSelector"]["matchLabels"]["app-name"],
            "bifrost",
        )

        # Every ipBlock egress rule across gateway/thornode/bifrost excludes 169.254.0.0/16
        for name in ("gateway", "thornode", "bifrost"):
            for rule in nps[name]["spec"]["egress"]:
                for to in rule.get("to", []):
                    if "ipBlock" in to:
                        self.assertIn(
                            "169.254.0.0/16",
                            to["ipBlock"].get("except", []),
                            f"{name} ipBlock rule missing link-local exclusion: {to}",
                        )

    def test_thornode_allows_cosmos_operator_status_polls(self):
        docs = helm_template(
            "thornode-stack",
            values_files=["thornode-stack/mainnet.yaml"],
            sets=[
                ("global.net", "mainnet"),
                ("global.networkPolicy.enabled", "true"),
            ],
        )
        nps = {d["metadata"]["name"]: d for d in docs if d["kind"] == "NetworkPolicy"}
        operator_rules = [
            r
            for r in nps["thornode"]["spec"]["ingress"]
            if any(
                t.get("namespaceSelector", {}).get("matchLabels")
                == {"kubernetes.io/metadata.name": "cosmos-operator-system"}
                for t in r.get("from", [])
            )
        ]
        self.assertEqual(len(operator_rules), 1, "thornode ingress missing cosmos-operator rule")
        ports = {p["port"] for p in operator_rules[0]["ports"]}
        self.assertEqual(ports, {27147, 1251})

    def test_thornode_allows_fullnode_autoupdate_job(self):
        docs = helm_template(
            "thornode",
            sets=[
                ("global.net", "mainnet"),
                ("type", "fullnode"),
                ("autoupdate.enabled", "true"),
                ("networkPolicy.enabled", "true"),
            ],
        )
        np = next(d for d in docs if d["kind"] == "NetworkPolicy" and d["metadata"]["name"] == "release-thornode")
        cron = next(d for d in docs if d["kind"] == "CronJob")
        pod_labels = cron["spec"]["jobTemplate"]["spec"]["template"]["metadata"]["labels"]
        api_rules = [
            r
            for r in np["spec"]["ingress"]
            if any(p.get("port") == 1317 for p in r.get("ports", []))
            and any(
                "namespaceSelector" not in t
                and t.get("podSelector", {}).get("matchLabels")
                and t["podSelector"]["matchLabels"].items() <= pod_labels.items()
                for t in r.get("from", [])
            )
        ]
        self.assertTrue(api_rules, f"no thornode ingress rule matches autoupdate pod labels {pod_labels}")
        # The Job pod must not be selected as a thornode pod itself.
        self.assertFalse(np["spec"]["podSelector"]["matchLabels"].items() <= pod_labels.items())

    def test_extra_egress_passthrough(self):
        docs = helm_template(
            "thornode-stack",
            values_files=["thornode-stack/mainnet.yaml"],
            sets=[
                ("global.net", "mainnet"),
                ("global.networkPolicy.enabled", "true"),
                ("thornode.bifrost.networkPolicy.extraEgress[0].to[0].ipBlock.cidr", "100.64.1.5/32"),
                ("thornode.bifrost.networkPolicy.extraEgress[0].ports[0].protocol", "TCP"),
                ("thornode.bifrost.networkPolicy.extraEgress[0].ports[0].port", "8899"),
            ],
        )
        bf = next(d for d in docs if d["kind"] == "NetworkPolicy" and d["metadata"]["name"] == "bifrost")
        self.assertEqual(bf["spec"]["egress"][-1]["to"][0]["ipBlock"]["cidr"], "100.64.1.5/32")
        self.assertEqual(bf["spec"]["egress"][-1]["ports"][0]["port"], 8899)

    def test_byop_nodeport_direct_exposure_rules(self):
        def direct_exposure_ports(np_doc):
            return {
                p["port"]
                for r in np_doc["spec"]["ingress"]
                if "from" not in r
                for p in r.get("ports", [])
                if p.get("protocol") == "TCP"
            }

        # Default stack (gateway enabled, ClusterIP services) must not emit direct-exposure rules.
        default_docs = helm_template(
            "thornode-stack",
            values_files=["thornode-stack/mainnet.yaml"],
            sets=[
                ("global.net", "mainnet"),
                ("global.networkPolicy.enabled", "true"),
            ],
        )
        default_nps = {d["metadata"]["name"]: d for d in default_docs if d["kind"] == "NetworkPolicy"}
        self.assertEqual(direct_exposure_ports(default_nps["thornode"]), set())
        self.assertEqual(direct_exposure_ports(default_nps["bifrost"]), set())

        # docs/Bring-Your-Own-Proxy.md §2.1 disables only the gateway subchart (leaving
        # global.gateway.enabled=true) and exposes thornode/bifrost via NodePort Services
        # with externalTrafficPolicy: Local. Both policies must still allow direct ingress
        # on their public ports while keeping internal-only ports restricted.
        byop_docs = helm_template(
            "thornode-stack",
            values_files=["thornode-stack/mainnet.yaml"],
            sets=[
                ("global.net", "mainnet"),
                ("global.externalIP", "203.0.113.10"),
                ("global.networkPolicy.enabled", "true"),
                ("gateway.enabled", "false"),
                ("thornode.service.type", "NodePort"),
                ("thornode.service.nodePort.p2p", "31146"),
                ("thornode.service.nodePort.rpc", "31147"),
                ("thornode.bifrost.service.type", "NodePort"),
                ("thornode.bifrost.service.nodePort.http", "30640"),
                ("thornode.bifrost.service.nodePort.p2p", "30540"),
            ],
        )
        byop_nps = {d["metadata"]["name"]: d for d in byop_docs if d["kind"] == "NetworkPolicy"}
        byop_svcs = {d["metadata"]["name"]: d for d in byop_docs if d["kind"] == "Service"}
        self.assertNotIn("gateway", byop_nps)
        self.assertEqual(byop_svcs["thornode"]["spec"]["type"], "NodePort")
        self.assertEqual(byop_svcs["thornode"]["spec"]["externalTrafficPolicy"], "Local")
        self.assertEqual(byop_svcs["bifrost"]["spec"]["type"], "NodePort")
        self.assertEqual(byop_svcs["bifrost"]["spec"]["externalTrafficPolicy"], "Local")
        self.assertEqual(direct_exposure_ports(byop_nps["thornode"]), {27146, 27147, 1317, 9090})
        self.assertEqual(direct_exposure_ports(byop_nps["bifrost"]), {5040, 6040})

        # Direct exposure applies per Service type independently (e.g. LoadBalancer on thornode only).
        lb_docs = helm_template(
            "thornode-stack",
            values_files=["thornode-stack/mainnet.yaml"],
            sets=[
                ("global.net", "mainnet"),
                ("global.networkPolicy.enabled", "true"),
                ("thornode.service.type", "LoadBalancer"),
            ],
        )
        lb_nps = {d["metadata"]["name"]: d for d in lb_docs if d["kind"] == "NetworkPolicy"}
        self.assertEqual(direct_exposure_ports(lb_nps["thornode"]), {27146, 27147, 1317, 9090})
        self.assertEqual(direct_exposure_ports(lb_nps["bifrost"]), set())

        # Explicit global.gateway.enabled=false still enables direct exposure on ClusterIP services.
        nogw_docs = helm_template(
            "thornode-stack",
            values_files=["thornode-stack/mainnet.yaml"],
            sets=[
                ("global.net", "mainnet"),
                ("global.networkPolicy.enabled", "true"),
                ("global.gateway.enabled", "false"),
            ],
        )
        nogw_nps = {d["metadata"]["name"]: d for d in nogw_docs if d["kind"] == "NetworkPolicy"}
        self.assertEqual(direct_exposure_ports(nogw_nps["thornode"]), {27146, 27147, 1317, 9090})
        self.assertEqual(direct_exposure_ports(nogw_nps["bifrost"]), {5040, 6040})

        # Empty service.type defaults to ClusterIP and must not open direct exposure.
        empty_docs = helm_template(
            "thornode-stack",
            values_files=["thornode-stack/mainnet.yaml"],
            sets=[
                ("global.net", "mainnet"),
                ("global.networkPolicy.enabled", "true"),
                ("thornode.service.type", ""),
                ("thornode.bifrost.service.type", ""),
            ],
        )
        empty_nps = {d["metadata"]["name"]: d for d in empty_docs if d["kind"] == "NetworkPolicy"}
        self.assertEqual(direct_exposure_ports(empty_nps["thornode"]), set())
        self.assertEqual(direct_exposure_ports(empty_nps["bifrost"]), set())

    def test_bifrost_oracle_websocket_egress_ports(self):
        docs = helm_template(
            "thornode-stack",
            values_files=["thornode-stack/mainnet.yaml"],
            sets=[
                ("global.net", "mainnet"),
                ("global.networkPolicy.enabled", "true"),
            ],
        )
        bf = next(d for d in docs if d["kind"] == "NetworkPolicy" and d["metadata"]["name"] == "bifrost")
        public_egress = [
            r
            for r in bf["spec"]["egress"]
            if any(
                t.get("ipBlock", {}).get("cidr") == "0.0.0.0/0"
                and "10.0.0.0/8" in t["ipBlock"].get("except", [])
                for t in r.get("to", [])
            )
        ]
        self.assertEqual(len(public_egress), 1)
        ports = {p["port"] for p in public_egress[0]["ports"] if p.get("protocol") == "TCP"}
        # Peer P2P (5040), peer bootstrap HTTP (6040), HTTPS (443), OKX WS (8443), Binance WS (9443).
        self.assertEqual(ports, {5040, 6040, 443, 8443, 9443})

    def test_thornode_statesync_auto_egress_port(self):
        def public_tcp_ports(docs):
            tn = next(d for d in docs if d["kind"] == "NetworkPolicy" and d["metadata"]["name"] == "thornode")
            rules = [
                r
                for r in tn["spec"]["egress"]
                if any(
                    t.get("ipBlock", {}).get("cidr") == "0.0.0.0/0"
                    and "10.0.0.0/8" in t["ipBlock"].get("except", [])
                    for t in r.get("to", [])
                )
            ]
            self.assertEqual(len(rules), 1)
            return {p["port"] for p in rules[0]["ports"] if p.get("protocol") == "TCP"}

        default_docs = helm_template(
            "thornode-stack",
            values_files=["thornode-stack/mainnet.yaml"],
            sets=[
                ("global.net", "mainnet"),
                ("global.networkPolicy.enabled", "true"),
            ],
        )
        self.assertNotIn(17146, public_tcp_ports(default_docs))

        statesync_docs = helm_template(
            "thornode-stack",
            values_files=["thornode-stack/mainnet.yaml"],
            sets=[
                ("global.net", "mainnet"),
                ("global.networkPolicy.enabled", "true"),
                ("thornode.statesync.auto", "true"),
            ],
        )
        self.assertIn(17146, public_tcp_ports(statesync_docs))

    def test_gaia_daemon_and_all_enabled_daemons_covered_by_ingress_policies(self):
        for net in ("mainnet", "stagenet", "chainnet"):
            with self.subTest(net=net):
                docs = helm_template(
                    "thornode-stack",
                    values_files=[f"thornode-stack/{net}.yaml"],
                    sets=[
                        ("global.net", net),
                        ("global.networkPolicy.enabled", "true"),
                    ],
                )
                nps = {d["metadata"]["name"]: d for d in docs if d["kind"] == "NetworkPolicy"}
                ingress_nps = [
                    np
                    for np in nps.values()
                    if "Ingress" in np["spec"].get("policyTypes", [])
                ]

                # Every enabled daemon workload (Deployments and non-thornode CosmosFullNodes)
                # must be matched by an Ingress NetworkPolicy.
                daemon_pods = []
                for d in docs:
                    if d["kind"] == "Deployment" and d["metadata"]["name"].endswith("-daemon"):
                        daemon_pods.append((d["metadata"]["name"], d["spec"]["template"]["metadata"]["labels"]))
                    elif d["kind"] == "CosmosFullNode" and d["metadata"]["name"] != "thornode":
                        daemon_pods.append((d["metadata"]["name"], d["spec"]["podTemplate"]["metadata"]["labels"]))
                self.assertTrue(daemon_pods, f"no enabled daemons rendered on {net}")
                for name, labels in daemon_pods:
                    matching = [
                        np["metadata"]["name"]
                        for np in ingress_nps
                        if np["spec"]["podSelector"].get("matchLabels", {}).items() <= labels.items()
                    ]
                    self.assertTrue(matching, f"{name} on {net} is not selected by any Ingress NetworkPolicy")

                # Gaia specifically must match gaia-daemon-ingress-restricted (not daemon-ingress-restricted)
                # and permit bifrost (26657/9090), cosmos-operator (26657/1251), prometheus (26660), and P2P (26656),
                # while keeping REST (1317) and gRPC-Web (9091) blocked.
                gaia = next(d for d in docs if d["kind"] == "CosmosFullNode" and d["metadata"]["name"] == "gaia-daemon")
                gaia_labels = gaia["spec"]["podTemplate"]["metadata"]["labels"]
                gaia_np = nps["gaia-daemon-ingress-restricted"]
                self.assertTrue(gaia_np["spec"]["podSelector"]["matchLabels"].items() <= gaia_labels.items())
                self.assertFalse(
                    nps["daemon-ingress-restricted"]["spec"]["podSelector"]["matchLabels"].items()
                    <= gaia_labels.items()
                )

                ingress = gaia_np["spec"]["ingress"]
                all_ports = {p["port"] for r in ingress for p in r.get("ports", [])}
                self.assertNotIn(1317, all_ports)
                self.assertNotIn(9091, all_ports)

                bifrost_rules = [
                    r
                    for r in ingress
                    if any(
                        t.get("podSelector", {}).get("matchLabels") == {"app-name": "bifrost"}
                        and t.get("namespaceSelector") == {}
                        for t in r.get("from", [])
                    )
                ]
                self.assertEqual(len(bifrost_rules), 1)
                self.assertEqual({p["port"] for p in bifrost_rules[0]["ports"]}, {26657, 9090})

                op_rules = [
                    r
                    for r in ingress
                    if any(
                        t.get("namespaceSelector", {}).get("matchLabels")
                        == {"kubernetes.io/metadata.name": "cosmos-operator-system"}
                        for t in r.get("from", [])
                    )
                ]
                self.assertEqual(len(op_rules), 1)
                self.assertEqual({p["port"] for p in op_rules[0]["ports"]}, {26657, 1251})

                prom_rules = [
                    r
                    for r in ingress
                    if any(
                        t.get("namespaceSelector", {}).get("matchLabels")
                        == {"kubernetes.io/metadata.name": "prometheus-system"}
                        for t in r.get("from", [])
                    )
                ]
                self.assertEqual(len(prom_rules), 1)
                self.assertEqual({p["port"] for p in prom_rules[0]["ports"]}, {26660})

                p2p_rules = [r for r in ingress if "from" not in r]
                self.assertEqual(len(p2p_rules), 1)
                self.assertEqual({p["port"] for p in p2p_rules[0]["ports"]}, {26656})


if __name__ == "__main__":
    unittest.main()
