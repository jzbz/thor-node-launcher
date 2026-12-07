#!/usr/bin/env python3
"""Run the rendered external-ip.sh init scripts against a mock kubectl.

Covers the gateway, thornode and bifrost copies: they must render identically,
never call `get nodes`, and never replace a stored externalIP with an empty one,
including when another writer changes the ConfigMap between the read and the
write. Needs only Helm, bash and PyYAML; no cluster.
"""

import json
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[1]
SCRIPT_CONFIGMAPS = ("gateway", "thornode-scripts", "bifrost-scripts")
STORED_IP = "198.51.100.7"
STATIC_IP = "203.0.113.10"
CM = "x-external-ip"

# Stateful kubectl stand-in. State is a JSON file ($MOCK_STATE):
#   svc_type   type reported for the Service (None: lookup fails)
#   cluster_ip spec.clusterIP
#   cm         {"rv": int, "data": {...}} or None (absent)
#   cm_error   reads of the ConfigMap fail
#   race_ip    the first create/patch loses to a concurrent writer that stores this IP
#   calls      every invocation, for assertions
MOCK_KUBECTL = r'''#!/usr/bin/env python3
import fcntl, json, os, sys
path = os.environ["MOCK_STATE"]
# `kubectl create --dry-run | kubectl apply` runs two mocks at once: serialize
# each call's read-modify-write of the state file.
STDIN = sys.stdin.read() if sys.argv[1:2] == ["apply"] else ""
lock = open(path + ".lock", "w")
fcntl.flock(lock, fcntl.LOCK_EX)
st = json.load(open(path))
args = sys.argv[1:]
st["calls"].append(args)

def save():
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(st, f)
    os.replace(tmp, path)

def store(data):
    cm = st["cm"]
    st["cm"] = {"rv": (cm["rv"] + 1) if cm else 1, "data": data}

def lose_race():
    if st.get("race_ip"):
        store({"externalIP": st.pop("race_ip")})
        return True
    return False

def opt(name):
    for a in args:
        if a.startswith(name + "="):
            return a.split("=", 1)[1]
    return args[args.index(name) + 1] if name in args else None

verb, kind = args[0], args[1] if len(args) > 1 else ""
if verb == "get" and kind == "nodes":
    save(); sys.exit("Error from server (Forbidden): nodes is forbidden")
if verb == "get" and kind == "svc":
    save()
    if st["svc_type"] is None:
        sys.exit("Unable to connect to the server: timeout")
    jp = opt("-o")
    print(st["svc_type"] if "spec.type" in jp else st["cluster_ip"], end="")
    sys.exit(0)
if verb == "annotate":
    save(); sys.exit(0)
if verb == "get" and kind == "configmap":
    save()
    if st.get("cm_error"):
        sys.exit("Error from server (Forbidden): configmaps is forbidden")
    cm = st["cm"]
    if cm is None:
        sys.exit(0)
    data = cm["data"]
    print("%d/%s/%s" % (cm["rv"], data.get("externalIP", ""), json.dumps(data, separators=(",", ":")) if data else ""), end="")
    sys.exit(0)
if verb == "create" and kind == "configmap":
    value = opt("--from-literal").split("=", 1)[1]
    if "--dry-run=client" in args:
        save()
        print("apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: %s\ndata:\n  externalIP: %s" % (args[2], json.dumps(value)))
        sys.exit(0)
    if lose_race() or st["cm"] is not None:
        save(); sys.exit('Error from server (AlreadyExists): configmaps "%s" already exists' % args[2])
    store({"externalIP": value}); save(); sys.exit(0)
if verb == "patch" and kind == "configmap":
    body = json.loads(opt("-p"))
    if lose_race() or str(st["cm"]["rv"]) != body["metadata"]["resourceVersion"]:
        save(); sys.exit('Error from server (Conflict): Operation cannot be fulfilled on configmaps "%s": the object has been modified' % args[2])
    store({**st["cm"]["data"], **body["data"]}); save(); sys.exit(0)
if verb == "apply":
    doc = STDIN
    value = json.loads(doc.split("externalIP: ", 1)[1].strip())
    store({**((st["cm"] or {}).get("data") or {}), "externalIP": value}); save(); sys.exit(0)
save(); sys.exit("mock kubectl: unexpected call %r" % args)
'''


def render(*sets):
    args = ["helm", "template", "t", str(ROOT / "thornode-stack"), "-f", str(ROOT / "thornode-stack/mainnet.yaml")]
    for s in ("global.net=mainnet",) + sets:
        args += ["--set", s]
    out = subprocess.run(args, check=True, capture_output=True, text=True).stdout
    scripts = {}
    for doc in yaml.safe_load_all(out):
        if doc and doc.get("kind") == "ConfigMap" and doc["metadata"]["name"] in SCRIPT_CONFIGMAPS:
            scripts[doc["metadata"]["name"]] = doc["data"]["external-ip.sh"]
    return scripts


class ExternalIpScriptTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        # thornode-stack/charts is gitignored: build it from this checkout's file:// charts.
        subprocess.run(
            ["helm", "dependency", "build", str(ROOT / "thornode-stack"), "--skip-refresh"],
            check=True,
            capture_output=True,
        )
        cls.tmp = tempfile.TemporaryDirectory()
        cls.bin = pathlib.Path(cls.tmp.name, "bin")
        cls.bin.mkdir()
        kubectl = cls.bin / "kubectl"
        kubectl.write_text(MOCK_KUBECTL.replace("#!/usr/bin/env python3", "#!" + sys.executable, 1))
        kubectl.chmod(0o755)
        cls.detect = render()
        cls.static = render("global.externalIP=" + STATIC_IP)

    @classmethod
    def tearDownClass(cls):
        cls.tmp.cleanup()

    def run_script(self, script, svc_type="NodePort", cm=None, **state):
        st = {"svc_type": svc_type, "cluster_ip": "10.43.0.9", "cm": cm, "calls": [], **state}
        state_file = pathlib.Path(self.tmp.name, "state.json")
        state_file.write_text(json.dumps(st))
        script_file = pathlib.Path(self.tmp.name, "external-ip.sh")
        script_file.write_text(script)
        env = dict(os.environ, PATH="%s:%s" % (self.bin, os.environ["PATH"]), MOCK_STATE=str(state_file))
        proc = subprocess.run(["bash", str(script_file), "false", "svc-x", CM], env=env, capture_output=True, text=True, timeout=30)
        st = json.loads(state_file.read_text())
        self.assertFalse([c for c in st["calls"] if c[:2] == ["get", "nodes"]], "get nodes was called")
        self.assertNotIn("mock kubectl: unexpected call", proc.stderr)
        return proc.returncode, st["cm"], st["calls"], proc.stderr

    def writes(self, calls):
        return [c for c in calls if c[0] in ("patch", "apply") or (c[0] == "create" and "--dry-run=client" not in c)]

    def test_scripts_render_identically(self):
        self.assertEqual(set(self.detect), set(SCRIPT_CONFIGMAPS))
        self.assertEqual(len(set(self.detect.values())), 1, "gateway/thornode/bifrost external-ip.sh differ")
        self.assertEqual(len(set(self.static.values())), 1, "static external-ip.sh copies differ")

    def test_nodeport_absent_configmap_is_created_empty(self):
        for name in SCRIPT_CONFIGMAPS:
            with self.subTest(script=name):
                script = self.detect[name]
                rc, cm, _, err = self.run_script(script)
                self.assertEqual(rc, 0, err)
                self.assertEqual(cm["data"], {"externalIP": ""})

    def test_nodeport_empty_configmap_is_left_alone(self):
        for name in SCRIPT_CONFIGMAPS:
            with self.subTest(script=name):
                script = self.detect[name]
                rc, cm, calls, err = self.run_script(script, cm={"rv": 4, "data": {"externalIP": ""}})
                self.assertEqual(rc, 0, err)
                self.assertEqual(self.writes(calls), [])
                self.assertEqual(cm, {"rv": 4, "data": {"externalIP": ""}})

    def test_nodeport_never_blanks_a_stored_ip(self):
        for name in SCRIPT_CONFIGMAPS:
            with self.subTest(script=name):
                script = self.detect[name]
                rc, cm, calls, err = self.run_script(script, cm={"rv": 4, "data": {"externalIP": STORED_IP}})
                self.assertEqual(rc, 1)
                self.assertIn("refusing to replace", err)
                self.assertEqual(self.writes(calls), [])
                self.assertEqual(cm["data"]["externalIP"], STORED_IP)

    def test_nodeport_unreadable_configmap_fails_without_writing(self):
        for name in SCRIPT_CONFIGMAPS:
            with self.subTest(script=name):
                script = self.detect[name]
                rc, _, calls, _ = self.run_script(script, cm={"rv": 4, "data": {"externalIP": STORED_IP}}, cm_error=True)
                self.assertEqual(rc, 1)
                self.assertEqual(self.writes(calls), [])

    def test_nodeport_missing_key_is_added_with_precondition(self):
        for name in SCRIPT_CONFIGMAPS:
            with self.subTest(script=name):
                script = self.detect[name]
                rc, cm, calls, err = self.run_script(script, cm={"rv": 4, "data": {"other": "x"}})
                self.assertEqual(rc, 0, err)
                self.assertEqual(cm["data"], {"other": "x", "externalIP": ""})
                patch = [c for c in calls if c[0] == "patch"][0]
                self.assertIn('"resourceVersion":"4"', patch[-1])

    def test_concurrent_create_is_not_blanked(self):
        # Absent at the read; another revision's init container stores an IP before our create.
        for name in SCRIPT_CONFIGMAPS:
            with self.subTest(script=name):
                script = self.detect[name]
                rc, cm, _, err = self.run_script(script, race_ip=STATIC_IP)
                self.assertEqual(rc, 1, err)
                self.assertEqual(cm["data"]["externalIP"], STATIC_IP)

    def test_concurrent_write_before_key_patch_is_not_blanked(self):
        for name in SCRIPT_CONFIGMAPS:
            with self.subTest(script=name):
                script = self.detect[name]
                rc, cm, _, err = self.run_script(script, cm={"rv": 4, "data": {"other": "x"}}, race_ip=STATIC_IP)
                self.assertEqual(rc, 1, err)
                self.assertEqual(cm["data"]["externalIP"], STATIC_IP)

    def test_failed_service_lookup_fails_without_writing(self):
        for name in SCRIPT_CONFIGMAPS:
            with self.subTest(script=name):
                script = self.detect[name]
                rc, cm, calls, err = self.run_script(script, svc_type=None, cm={"rv": 4, "data": {"externalIP": STORED_IP}})
                self.assertEqual(rc, 1)
                self.assertIn("could not read the type of service", err)
                self.assertEqual(self.writes(calls), [])
                self.assertEqual(cm["data"]["externalIP"], STORED_IP)

    def test_clusterip_is_applied(self):
        for name in SCRIPT_CONFIGMAPS:
            with self.subTest(script=name):
                script = self.detect[name]
                rc, cm, _, err = self.run_script(script, svc_type="ClusterIP", cm={"rv": 4, "data": {"externalIP": ""}})
                self.assertEqual(rc, 0, err)
                self.assertEqual(cm["data"]["externalIP"], "10.43.0.9")

    def test_static_external_ip_skips_service_lookup(self):
        for name in SCRIPT_CONFIGMAPS:
            with self.subTest(script=name):
                rc, cm, calls, err = self.run_script(self.static[name], cm={"rv": 4, "data": {"externalIP": STORED_IP}})
                self.assertEqual(rc, 0, err)
                self.assertEqual(cm["data"]["externalIP"], STATIC_IP)
                self.assertFalse([c for c in calls if c[:2] == ["get", "svc"]])


if __name__ == "__main__":
    unittest.main()
