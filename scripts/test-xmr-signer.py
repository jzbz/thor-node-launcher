#!/usr/bin/env python3
"""Render the actual chart; no cluster or secrets are required (PyYAML + Helm)."""

import os
import pathlib
import shlex
import subprocess
import tempfile
import unittest

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[1]
PIN = {
    "bifrost.xmrSigner.enabled": "true",
    "bifrost.xmrSigner.image.tag": "launch-test",
    "bifrost.xmrSigner.image.digest": "sha256:" + "a" * 64,
    "bifrost.xmrSigner.image.revision": "b" * 40,
    "bifrost.xmrSigner.authSecret": "xmr-signer-auth",
    "global.mnemonicSecret": "node-mnemonic",
    "signer.keyringInitImage": "registry.gitlab.com/thorchain/thornode:launch-test@sha256:"
    + "c" * 64,
}


def render(settings=None, enabled=True, stack=False):
    values = dict(PIN) if enabled else {}
    values.update(settings or {})
    args = [
        "helm",
        "template",
        "test",
        str(ROOT / ("thornode-stack" if stack else "thornode")),
    ]
    if stack:
        args.extend(["-f", str(ROOT / "thornode-stack/mainnet.yaml")])
    for key, value in values.items():
        option = "--set-string"
        if key == "bifrost.xmrSigner.enabled" or value is None:
            option = "--set"
        if value is None:
            value = "null"
        if stack and not key.startswith("global."):
            key = "thornode." + key
        args.extend(
            [
                option,
                f"{key}={value}",
            ]
        )
    return subprocess.run(args, capture_output=True, text=True, check=False)


class SignerChartTests(unittest.TestCase):
    def documents(self, settings=None, enabled=True):
        result = render(settings, enabled)
        self.assertEqual(result.returncode, 0, result.stderr)
        return list(yaml.safe_load_all(result.stdout))

    def pod(self, docs):
        node = next(
            doc
            for doc in docs
            if doc
            and doc["kind"] == "CosmosFullNode"
            and "additionalVersionedPods" in doc["spec"]
        )
        return node["spec"]["additionalVersionedPods"][0]

    def build_stack_dependencies(self):
        subprocess.run(
            [
                "helm",
                "dependency",
                "build",
                str(ROOT / "thornode-stack"),
                "--skip-refresh",
            ],
            check=True,
            capture_output=True,
        )

    def test_image_lookup_renders_with_signer_enabled(self):
        # make install's generate_mnemonic looks the image up before the
        # mnemonic Secret exists, rendering with only EXTRA_ARGS. Run the exact
        # helm command from get_thornode_image with the signer enabled.
        self.build_stack_dependencies()
        core = (ROOT / "scripts/core.sh").read_text()
        body = core.split("get_thornode_image() {", 1)[1].split("\n}\n", 1)[0]
        line = next(item for item in body.splitlines() if "helm template" in item)
        helm = line.split("|", 1)[0].strip()

        def image(extra_args):
            args = shlex.split(helm.replace("$EXTRA_ARGS", extra_args))
            result = subprocess.run(
                args, cwd=ROOT, capture_output=True, text=True, check=False
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            node = next(
                doc
                for doc in yaml.safe_load_all(result.stdout)
                if doc
                and doc["kind"] == "CosmosFullNode"
                and doc["metadata"]["name"] == "thornode"
            )
            return node["spec"]["chain"]["versions"][0]["image"]

        base = "-f ./thornode-stack/mainnet.yaml"
        enabled = base + " --set thornode.bifrost.xmrSigner.enabled=true"
        self.assertEqual(image(enabled), image(base))

    def test_mainnet_deploys_render(self):
        # thornode-stack/mainnet.yaml turns the signer on. Run the exact helm
        # commands of make install: a validator gets the signer, and a fullnode,
        # which runs no Bifrost, still renders.
        self.build_stack_dependencies()
        core = (ROOT / "scripts/core.sh").read_text()

        def deploy(function):
            body = core.split(f"{function}() {{", 1)[1].split("\n}\n", 1)[0]
            lines = body.splitlines()
            start = next(i for i, line in enumerate(lines) if "helm upgrade --install" in line)
            command = []
            for line in lines[start:]:
                command.append(line.strip().removesuffix("\\").strip())
                if not line.rstrip().endswith("\\"):
                    break
            helm = " ".join(command).split("||", 1)[0]
            helm = helm.replace('helm upgrade --install "$NAME"', "helm template node")
            helm = helm.replace('-n "$NAME"', "").replace("--create-namespace", "")
            helm = helm.replace("$args", "--set global.passwordSecret=thornode-password")
            helm = helm.replace("$EXTRA_ARGS", "-f ./thornode-stack/mainnet.yaml")
            helm = helm.replace('"$NET"', "mainnet")
            # A reformat of core.sh must not leave a half-parsed command.
            self.assertNotIn("$", helm)
            self.assertIn("--set global.mnemonicSecret=thornode-mnemonic", helm)
            self.assertIn("thornode.type=", helm)
            result = subprocess.run(
                shlex.split(helm), cwd=ROOT, capture_output=True, text=True, check=False
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            return result.stdout

        self.assertIn("xmr-frost-signer", deploy("deploy_validator"))
        self.assertNotIn("xmr-frost-signer", deploy("deploy_fullnode"))

    def test_mainnet_keeps_a_chart_level_mnemonic_secret(self):
        # mainnet.yaml names the identity Secret at thornode.signer, not global,
        # so a deploy that sets its own chart-level name keeps it. A set
        # global.mnemonicSecret (make install/update always set it) still wins.
        self.build_stack_dependencies()
        cases = (
            (None, None, "thornode-mnemonic"),
            ("custom-mnemonic", None, "custom-mnemonic"),
            ("custom-mnemonic", "thornode-mnemonic", "thornode-mnemonic"),
        )
        for name, global_name, expected in cases:
            args = ["helm", "template", "node", str(ROOT / "thornode-stack"),
                    "-f", str(ROOT / "thornode-stack/mainnet.yaml"), "--set", "global.net=mainnet"]
            if name:
                args += ["--set", f"thornode.signer.mnemonicSecret={name}"]
            if global_name:
                args += ["--set", f"global.mnemonicSecret={global_name}"]
            result = subprocess.run(args, capture_output=True, text=True, check=False)
            self.assertEqual(result.returncode, 0, result.stderr)
            names = set()

            def walk(node):
                if isinstance(node, dict):
                    secret = node.get("secretName")
                    if isinstance(secret, str) and "mnemonic" in secret:
                        names.add(secret)
                    for value in node.values():
                        walk(value)
                elif isinstance(node, list):
                    for value in node:
                        walk(value)

            for doc in yaml.safe_load_all(result.stdout):
                if doc and doc["kind"] == "CosmosFullNode":
                    walk(doc)
            self.assertEqual(names, {expected})

    def test_mainnet_parent_stack_preserves_signer(self):
        self.build_stack_dependencies()
        result = render(stack=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        pod = self.pod(list(yaml.safe_load_all(result.stdout)))
        signer = next(c for c in pod["containers"] if c["name"] == "xmr-frost-signer")
        self.assertTrue(signer["image"].endswith("@sha256:" + "a" * 64))
        self.assert_service_account_mount_is_unshadowed(pod)
        self.assertEqual(pod["containers"][0]["name"], "bifrost")
        benv = {e["name"]: e for e in pod["containers"][0]["env"]}
        self.assertEqual(benv["BIFROST_CHAINS_XMR_DISABLED"]["value"], "false")
        self.assertEqual(benv["BIFROST_CHAINS_XMR_CHAIN_NETWORK"]["value"], "mainnet")
        service = next(
            doc
            for doc in yaml.safe_load_all(result.stdout)
            if doc
            and doc["kind"] == "Service"
            and doc["spec"]["selector"].get("app-name") == "bifrost"
        )
        self.assertTrue(service["spec"].get("publishNotReadyAddresses"))

    def test_disabled_has_no_signer_resources(self):
        docs = self.documents(enabled=False)
        self.assertNotIn("xmr-frost-signer", str(docs))
        self.assertNotIn("xmr-signer-state", str(docs))

    def test_signer_readiness_does_not_withdraw_bifrost_service(self):
        for network in ("mainnet", "stagenet", "chainnet"):
            for service_type in ("ClusterIP", "LoadBalancer"):
                with self.subTest(network=network, service_type=service_type):
                    docs = self.documents(
                        {
                            "global.net": network,
                            "bifrost.service.type": service_type,
                        }
                    )
                    service = next(
                        doc
                        for doc in docs
                        if doc
                        and doc["kind"] == "Service"
                        and doc["spec"]["selector"].get("app-name") == "bifrost"
                    )
                    self.assertTrue(service["spec"].get("publishNotReadyAddresses"))
                    self.assertTrue(
                        any(
                            port["targetPort"] == "p2p"
                            for port in service["spec"]["ports"]
                        )
                    )

    def test_disabled_signer_preserves_service_readiness_filter(self):
        docs = self.documents(enabled=False)
        service = next(
            doc
            for doc in docs
            if doc
            and doc["kind"] == "Service"
            and doc["spec"]["selector"].get("app-name") == "bifrost"
        )
        self.assertFalse(service["spec"].get("publishNotReadyAddresses", False))

    def test_secret_daemon_override_rejected_only_with_signer(self):
        settings = {"bifrost.secretEnv[0]": "BIFROST_CHAINS_XMR_RPC_HOST"}
        result = render(settings)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("BIFROST_CHAINS_XMR_RPC_HOST", result.stderr)
        self.assertEqual(render(settings, enabled=False).returncode, 0)

    def test_bifrost_and_signer_share_chart_daemon_override(self):
        daemon_url = "http://custom-monero:18081"
        pod = self.pod(
            self.documents({"bifrost.env.BIFROST_CHAINS_XMR_RPC_HOST": daemon_url})
        )
        containers = {container["name"]: container for container in pod["containers"]}
        for container_name, variable_name in (
            ("bifrost", "BIFROST_CHAINS_XMR_RPC_HOST"),
            ("xmr-frost-signer", "XMR_FROST_DAEMON_URL"),
        ):
            env = {item["name"]: item for item in containers[container_name]["env"]}
            self.assertEqual(env[variable_name]["value"], daemon_url)

    def test_unrelated_secret_env_still_supported(self):
        name = "BIFROST_CHAINS_BASE_AUTHORIZATION_BEARER"
        pod = self.pod(self.documents({"bifrost.secretEnv[0]": name}))
        bifrost = next(c for c in pod["containers"] if c["name"] == "bifrost")
        env = {item["name"]: item for item in bifrost["env"]}
        self.assertEqual(
            env[name]["valueFrom"]["secretKeyRef"], {"name": "bifrost", "key": name}
        )

    def test_default_published_pin_is_used_when_enabled(self):
        values = yaml.safe_load((ROOT / "thornode/values.yaml").read_text())
        image = values["bifrost"]["xmrSigner"]["image"]
        self.assertRegex(image["digest"], r"^sha256:[a-f0-9]{64}$")
        self.assertRegex(image["revision"], r"^[a-f0-9]{40}$")
        docs = self.documents(
            {key: value for key, value in PIN.items() if ".image." not in key},
            enabled=False,
        )
        pod = self.pod(docs)
        signer = next(c for c in pod["containers"] if c["name"] == "xmr-frost-signer")
        self.assertEqual(
            signer["image"],
            f'{image["repository"]}:{image["tag"]}@{image["digest"]}',
        )
        bifrost = next(c for c in pod["containers"] if c["name"] == "bifrost")
        env = {item["name"]: item for item in bifrost["env"]}
        self.assertEqual(
            env["BIFROST_CHAINS_XMR_SIGNER_EXPECTED_COMMIT"]["value"], image["revision"]
        )

    def test_colocated_authenticated_loopback_and_network(self):
        for network in ("mainnet", "stagenet", "chainnet"):
            with self.subTest(network=network):
                pod = self.pod(self.documents({"global.net": network}))
                signer = next(
                    c for c in pod["containers"] if c["name"] == "xmr-frost-signer"
                )
                bifrost = next(c for c in pod["containers"] if c["name"] == "bifrost")
                env = {e["name"]: e for e in signer["env"]}
                benv = {e["name"]: e for e in bifrost["env"]}
                self.assertEqual(
                    env["XMR_FROST_LISTEN_ADDR"]["value"], "127.0.0.1:8283"
                )
                self.assertEqual(env["XMR_FROST_CHAIN_NETWORK"]["value"], network)
                self.assertEqual(
                    benv["BIFROST_CHAINS_XMR_SIGNER_EXPECTED_NETWORK"]["value"], network
                )
                self.assertEqual(
                    benv["BIFROST_CHAINS_XMR_SIGNER_EXPECTED_COMMIT"]["value"], "b" * 40
                )
                # Same Secret and key; only Bifrost's reference is optional.
                sref = env["XMR_FROST_AUTH_BEARER"]["valueFrom"]["secretKeyRef"]
                bref = benv["BIFROST_CHAINS_XMR_SIGNER_AUTHORIZATION_BEARER"]["valueFrom"][
                    "secretKeyRef"
                ]
                self.assertEqual(
                    (sref["name"], sref["key"]), (bref["name"], bref["key"])
                )
                self.assertEqual(benv["BIFROST_CHAINS_XMR_DISABLED"]["value"], "false")
                # Bifrost's XMR client won't load with an empty chain_network.
                self.assertEqual(benv["BIFROST_CHAINS_XMR_CHAIN_NETWORK"]["value"], "mainnet")
                self.assertEqual(len(benv), len(bifrost["env"]))
                self.assertTrue(signer["image"].endswith("@sha256:" + "a" * 64))
                self.assertEqual(signer["securityContext"]["runAsUser"], 10001)
                self.assertTrue(signer["securityContext"]["readOnlyRootFilesystem"])
                for name in ("startupProbe", "livenessProbe", "readinessProbe"):
                    command = signer[name]["exec"]["command"]
                    self.assertIn("http://127.0.0.1:8283/health", command)
                    self.assertNotIn("http://127.0.0.1:8283/ready", command)

    def test_state_and_seed_are_separate_and_durable(self):
        docs = self.documents()
        pod = self.pod(docs)
        volumes = {v["name"]: v for v in pod["volumes"]}
        claim = volumes["xmr-signer-state"]["persistentVolumeClaim"]["claimName"]
        pvc = next(
            d
            for d in docs
            if d
            and d["kind"] == "PersistentVolumeClaim"
            and d["metadata"]["name"] == claim
        )
        self.assertEqual(
            pvc["metadata"]["annotations"]["helm.sh/resource-policy"], "keep"
        )
        self.assertEqual(volumes["xmr-signer-seed"]["emptyDir"]["medium"], "Memory")
        signer = next(c for c in pod["containers"] if c["name"] == "xmr-frost-signer")
        self.assertNotIn("SIGNER_SEED_PHRASE", {e["name"] for e in signer["env"]})
        init = next(c for c in pod["initContainers"] if c["name"] == "init-xmr-signer")
        self.assertIn("chmod 0400", init["command"][-1])
        self.assertIn("10001:10001", init["command"][-1])

    def test_default_auth_secret_name(self):
        settings = {k: v for k, v in PIN.items() if k != "bifrost.xmrSigner.authSecret"}
        pod = self.pod(self.documents(settings, enabled=False))
        containers = {c["name"]: c for c in pod["containers"]}
        for container_name, variable_name in (
            ("bifrost", "BIFROST_CHAINS_XMR_SIGNER_AUTHORIZATION_BEARER"),
            ("xmr-frost-signer", "XMR_FROST_AUTH_BEARER"),
        ):
            env = {e["name"]: e for e in containers[container_name]["env"]}
            ref = env[variable_name]["valueFrom"]["secretKeyRef"]
            self.assertEqual(ref["name"], "xmr-signer-auth")
            self.assertEqual(ref["key"], "bearer")

    def test_bearer_optional_for_bifrost_required_for_signer(self):
        pod = self.pod(self.documents())
        containers = {c["name"]: c for c in pod["containers"]}
        bifrost = {e["name"]: e for e in containers["bifrost"]["env"]}
        signer = {e["name"]: e for e in containers["xmr-frost-signer"]["env"]}
        bref = bifrost["BIFROST_CHAINS_XMR_SIGNER_AUTHORIZATION_BEARER"]["valueFrom"]
        sref = signer["XMR_FROST_AUTH_BEARER"]["valueFrom"]
        self.assertIs(bref["secretKeyRef"].get("optional"), True)
        self.assertFalse(sref["secretKeyRef"].get("optional", False))

    def preflight(self):
        pod = self.pod(self.documents())
        signer = next(c for c in pod["containers"] if c["name"] == "xmr-frost-signer")
        self.assertEqual(signer["command"][:2], ["/bin/sh", "-ec"])
        script = signer["command"][2]
        self.assertTrue(script.rstrip().endswith("exec /usr/local/bin/xmr-frost-signer"))
        return script

    def run_preflight(self, mode, owner_offset=0):
        # Run the rendered check against a scratch dir owned by us, standing in
        # for uid 10001; owner_offset makes the expected owner someone else.
        with tempfile.TemporaryDirectory() as tmp:
            data = pathlib.Path(tmp) / "data"
            data.mkdir()
            data.chmod(mode)
            script = (
                self.preflight()
                .replace("/var/lib/xmr-frost", str(data))
                .replace("10001", str(os.getuid() + owner_offset))
                .replace("exec /usr/local/bin/xmr-frost-signer", "echo STARTED")
            )
            result = subprocess.run(
                ["sh", "-ec", script], capture_output=True, text=True, check=False
            )
            data.chmod(0o700)
            return result

    def test_signer_refuses_unsafe_data_dir(self):
        ok = self.run_preflight(0o700)
        self.assertEqual((ok.returncode, ok.stdout.strip()), (0, "STARTED"), ok.stderr)
        for mode, owner_offset in ((0o750, 0), (0o707, 0), (0o700, 1)):
            with self.subTest(mode=oct(mode), owner_offset=owner_offset):
                bad = self.run_preflight(mode, owner_offset)
                self.assertNotEqual(bad.returncode, 0)
                self.assertNotIn("STARTED", bad.stdout)
                self.assertIn("refusing to start", bad.stderr)
        if os.getuid() != 0:  # root passes the writability test regardless
            bad = self.run_preflight(0o500)
            self.assertNotEqual(bad.returncode, 0)
            self.assertIn("refusing to start", bad.stderr)

    def test_state_setup_cannot_block_bifrost(self):
        pod = self.pod(self.documents())
        init = next(c for c in pod["initContainers"] if c["name"] == "init-xmr-signer")
        script = init["command"][-1]
        # The state chown is skipped when already done, and its failure only warns.
        self.assertIn('stat -c %u:%g /state/signer', script)
        self.assertIn("if ! { mkdir -p /state/signer && chown 10001:10001 /state/signer; }", script)
        self.assertIn("cannot prepare /state/signer", script)
        self.assertIn("chmod 0700 /state/signer 2>/dev/null || true", script)
        # The seed copy stays fatal under sh -e.
        self.assertEqual(init["command"][:2], ["/bin/sh", "-ec"])
        self.assertIn("\ncp /source/signer-seed-phrase /seed/signer-seed-phrase\n", script)

    def assert_service_account_mount_is_unshadowed(self, pod):
        signer = next(c for c in pod["containers"] if c["name"] == "xmr-frost-signer")
        # Debian aliases /var/run to /run. A read-only parent mount prevents
        # the runtime from creating Kubernetes' injected service-account mount.
        reserved = {"/run", "/run/secrets", "/var/run", "/var/run/secrets"}
        for mount in signer["volumeMounts"]:
            self.assertNotIn(str(pathlib.PurePosixPath(mount["mountPath"])), reserved)
        # The pod gets no automatic token; init-external-ip mounts it explicitly.
        self.assertIs(pod.get("automountServiceAccountToken"), False)
        seed_mount = next(
            mount for mount in signer["volumeMounts"] if mount["name"] == "xmr-signer-seed"
        )
        env = {item["name"]: item for item in signer["env"]}
        self.assertEqual(
            env["SIGNER_SEED_PHRASE_FILE"]["value"],
            str(pathlib.PurePosixPath(seed_mount["mountPath"]) / "signer-seed-phrase"),
        )
        self.assertTrue(seed_mount["readOnly"])

    def test_seed_mount_does_not_shadow_service_account(self):
        for network in ("mainnet", "stagenet", "chainnet"):
            with self.subTest(network=network):
                self.assert_service_account_mount_is_unshadowed(
                    self.pod(self.documents({"global.net": network}))
                )

    def test_signer_gets_no_service_account_token(self):
        token_path = "/var/run/secrets/kubernetes.io/serviceaccount"
        for network in ("mainnet", "stagenet", "chainnet"):
            with self.subTest(network=network):
                pod = self.pod(self.documents({"global.net": network}))
                volumes = {v["name"]: v for v in pod["volumes"]}
                containers = pod["initContainers"] + pod["containers"]
                mounts = {
                    c["name"]: {m["mountPath"]: m for m in c.get("volumeMounts", [])}
                    for c in containers
                }
                # ServiceAccount admission skips a container that already has a
                # mount at the token path, so only the signer loses the token.
                for name in ("xmr-frost-signer", "init-xmr-signer"):
                    shadow = mounts[name][token_path]
                    self.assertTrue(shadow["readOnly"])
                    self.assertIn("emptyDir", volumes[shadow["name"]])
                self.assertNotIn(token_path, mounts["bifrost"])
                # Only init-external-ip calls the API; it mounts the projected token.
                api = mounts["init-external-ip"][token_path]
                self.assertTrue(api["readOnly"])
                self.assertIn("projected", volumes[api["name"]])
                self.assertIs(pod.get("automountServiceAccountToken"), False)

    def test_signer_pvc_inherits_bifrost_storage_class(self):
        for settings, expected in (
            ({}, None),
            ({"bifrost.persistence.storageClass": "fast"}, "fast"),
            ({"bifrost.persistence.storageClass": "-"}, ""),
            (
                {
                    "bifrost.persistence.storageClass": "fast",
                    "bifrost.xmrSigner.persistence.storageClass": "signer-sc",
                },
                "signer-sc",
            ),
        ):
            with self.subTest(settings=settings):
                pvc = next(
                    d
                    for d in self.documents(settings)
                    if d
                    and d["kind"] == "PersistentVolumeClaim"
                    and d["metadata"]["name"].endswith("-xmr-signer")
                )
                self.assertEqual(pvc["spec"].get("storageClassName"), expected)

    def test_missing_daemon_url_reports_required(self):
        result = render({"bifrost.env.BIFROST_CHAINS_XMR_RPC_HOST": None})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("BIFROST_CHAINS_XMR_RPC_HOST is required", result.stderr)

    def test_existing_claim_is_never_recreated(self):
        docs = self.documents(
            {"bifrost.xmrSigner.persistence.existingClaim": "restored-signer"}
        )
        self.assertFalse(
            any(
                d
                and d["kind"] == "PersistentVolumeClaim"
                and "xmr-signer" in d["metadata"]["name"]
                for d in docs
            )
        )
        self.assertIn("restored-signer", str(self.pod(docs)["volumes"]))

    def assert_rejected(self, settings, message):
        result = render(settings)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(message, result.stderr)

    def test_missing_pin_secret_or_seed_fails_closed(self):
        for key, message in (
            ("bifrost.xmrSigner.image.tag", "xmrSigner.image.tag is required"),
            ("bifrost.xmrSigner.image.digest", "must be an immutable sha256 digest"),
            ("bifrost.xmrSigner.image.revision", "must be the full source commit"),
            ("bifrost.xmrSigner.authSecret", "xmrSigner.authSecret is required"),
            ("global.mnemonicSecret", "xmrSigner requires signer.mnemonicSecret"),
        ):
            with self.subTest(key=key):
                self.assert_rejected({key: ""}, message)

    def test_malformed_digest_and_revision_rejected(self):
        for key, value, message in (
            ("bifrost.xmrSigner.image.digest", "latest", "immutable sha256 digest"),
            ("bifrost.xmrSigner.image.revision", "unknown", "full source commit"),
        ):
            with self.subTest(key=key):
                self.assert_rejected({key: value}, message)

    def test_conflicting_signer_endpoint_rejected(self):
        for name in (
            "BIFROST_CHAINS_XMR_SIGNER_ENDPOINT",
            "XMR_FROST_CHAIN_NETWORK",
            "XMR_FROST_AUTH_USERNAME",
            "SIGNER_SEED_PHRASE_FILE",
            "XMR_HOST",
        ):
            with self.subTest(name=name):
                self.assert_rejected(
                    {f"bifrost.env.{name}": "conflict"}, f"xmrSigner owns {name};"
                )

    def test_multiple_node_replicas_rejected(self):
        self.assert_rejected({"replicaCount": "2"}, "exactly one replica")

    def test_credentialed_daemon_url_rejected(self):
        self.assert_rejected(
            {"bifrost.env.BIFROST_CHAINS_XMR_RPC_HOST": "http://user:example@daemon:18081"},
            "anonymous in-cluster daemon URL",
        )


if __name__ == "__main__":
    unittest.main()
