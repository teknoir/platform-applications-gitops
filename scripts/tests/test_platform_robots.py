"""Shipped RobotTypes, Robots and DeviceApplicationSets in charts/device-controller/values.yaml:
capability name shape, hardware-class alignment, and selector capability guards."""
import os
import re
import shutil
import subprocess
import sys
import unittest

import yaml

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import helpers as H  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
CHART_DIR = os.path.join(ROOT, "charts", "device-controller")
VALUES = os.path.join(CHART_DIR, "values.yaml")
CRD_GUARD = os.path.join(CHART_DIR, "tests", "crd_guard_test.sh")
CRDS_DIR = os.path.join(CHART_DIR, "crds")
PIN_FILES = [
    os.path.join(ROOT, "pins", "device-controller.yaml"),
    os.path.join(ROOT, "pins", "teknoir-desktop.yaml"),
    os.path.join(ROOT, "pins", "web-terminal.yaml"),
    os.path.join(ROOT, "pins", "wg-tunnel.yaml"),
]
PLATFORM_CR_TEMPLATES = [
    "templates/platform-device-application-sets.yaml",
    "templates/platform-robot-types.yaml",
    "templates/platform-robots.yaml",
]
EXPECTED_MOCKS = {
    ("DeviceApplicationSet", "mock-io", "apps/mock-io"),
    ("DeviceApplicationSet", "mock-telemetry", "apps/mock-robot-telemetry"),
}
CAPABILITY_RE = re.compile(r"^[a-z0-9]([-a-z0-9]*[a-z0-9])?$")
CAPABILITY_PREFIX = "capability.teknoir.org/"


def load_values():
    with open(VALUES) as fh:
        return yaml.safe_load(fh)


def _selector_capabilities(selector):
    caps = set()
    if not isinstance(selector, dict):
        return caps
    match_labels = selector.get("matchLabels")
    if isinstance(match_labels, dict):
        for k in match_labels:
            if isinstance(k, str) and k.startswith(CAPABILITY_PREFIX):
                caps.add(k[len(CAPABILITY_PREFIX):])
    match_exprs = selector.get("matchExpressions")
    if isinstance(match_exprs, list):
        for expr in match_exprs:
            if not isinstance(expr, dict):
                continue
            k = expr.get("key")
            op = expr.get("operator")
            if isinstance(k, str) and k.startswith(CAPABILITY_PREFIX) and op not in ("DoesNotExist", "NotIn"):
                caps.add(k[len(CAPABILITY_PREFIX):])
    return caps


class PlatformRobotsValues(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.values = load_values()
        cls.robot_types = cls.values.get("platformRobotTypes") or []
        cls.robots = cls.values.get("platformRobots") or []
        cls.das_list = cls.values.get("platformDeviceApplicationSets") or []

    def test_every_capability_matches_dns_label_and_length_limit(self):
        self.assertTrue(self.robot_types, "platformRobotTypes must not be empty")
        for rt in self.robot_types:
            name = f"{rt['namespace']}/{rt['name']}"
            caps = (rt.get("spec") or {}).get("capabilities") or []
            for cap in caps:
                self.assertIsInstance(cap, str, f"{name}: capability {cap!r} must be a string")
                self.assertLessEqual(len(cap), 63, f"{name}: capability {cap!r} exceeds 63 characters")
                self.assertRegex(cap, CAPABILITY_RE, f"{name}: capability {cap!r} is not a valid DNS label")

    def test_every_robot_hw_class_is_a_capability_of_its_type(self):
        self.assertTrue(self.robots, "platformRobots must not be empty")
        types_by_key = {(rt["namespace"], rt["name"]): rt for rt in self.robot_types}
        for robot in self.robots:
            ns = robot["namespace"]
            rname = robot["name"]
            rtype = (robot.get("spec") or {}).get("type")
            key = (ns, rtype)
            self.assertIn(key, types_by_key, f"{ns}/{rname}: spec.type {rtype!r} not in platformRobotTypes")
            hw_class = (robot.get("labels") or {}).get("teknoir.org/hw-class")
            self.assertIsNotNone(hw_class, f"{ns}/{rname}: missing teknoir.org/hw-class label")
            caps = (types_by_key[key].get("spec") or {}).get("capabilities") or []
            self.assertIn(
                hw_class,
                caps,
                f"{ns}/{rname}: teknoir.org/hw-class {hw_class!r} is not in capabilities of {ns}/{rtype} ({caps})",
            )

    def test_every_selector_capability_is_listed_by_a_robot_type_in_same_namespace(self):
        # Guard for the live demo (plans/robot-types-fleets-channels/p2/contract.md): removing a required
        # capability (e.g. ros or nvidia-rtx from vision-station) must fail before it can stop a running fleet.
        self.assertTrue(self.das_list, "platformDeviceApplicationSets must not be empty")
        types_by_ns = {}
        for rt in self.robot_types:
            ns = rt["namespace"]
            caps = set((rt.get("spec") or {}).get("capabilities") or [])
            types_by_ns.setdefault(ns, []).append((rt["name"], caps))

        for das in self.das_list:
            ns = das["namespace"]
            name = das["name"]
            required = _selector_capabilities(das.get("selector"))
            if not required:
                continue
            ns_types = types_by_ns.get(ns) or []
            ns_caps = set().union(*(caps for _, caps in ns_types)) if ns_types else set()
            for cap in sorted(required):
                self.assertIn(
                    cap,
                    ns_caps,
                    f"{ns}/{name}: selector asks for capability {cap!r}, "
                    f"which is not listed by any RobotType in namespace {ns!r}",
                )
            if len(required) > 1:
                self.assertTrue(
                    any(required <= caps for _, caps in ns_types),
                    f"{ns}/{name}: selector asks for capabilities {sorted(required)}, "
                    f"which no single RobotType in namespace {ns!r} lists together",
                )

    def test_every_demo_repo_entry_has_no_literal_revision_except_the_two_mocks(self):
        # Guard: a new teknoir-demo-gitops entry with its own literal revision would silently stay behind when
        # demoGitops moves. Only the two mock DAS entries keep their own pinned revision.
        demo_gitops = self.values.get("demoGitops") or {}
        demo_repo = demo_gitops.get("repo_url")
        self.assertTrue(demo_repo, "demoGitops.repo_url must be set")
        self.assertNotIn("fleets", self.values, "fleets: {} was retired in favour of demoGitops")

        expected_mocks = EXPECTED_MOCKS
        found_mocks = set()
        found_from_pair = 0

        entries = (
            [("DeviceApplicationSet", d["name"], d.get("applications") or []) for d in self.das_list]
            + [("RobotType", rt["name"], (rt.get("spec") or {}).get("applications") or []) for rt in self.robot_types]
            + [("Robot", r["name"], (r.get("spec") or {}).get("applications") or []) for r in self.robots]
        )
        for kind, name, apps in entries:
            for app in apps:
                if app.get("repo_url") != demo_repo:
                    continue
                key = (kind, name, app.get("path"))
                if "revision" in app:
                    self.assertIn(
                        key,
                        expected_mocks,
                        f"{kind}/{name} ({app.get('path')}) sets literal revision {app['revision']!r}; "
                        f"omit revision so it follows demoGitops (only mock-io and mock-telemetry keep their own pin)",
                    )
                    found_mocks.add(key)
                else:
                    found_from_pair += 1

        self.assertEqual(found_mocks, expected_mocks, "expected both mock-io and mock-telemetry to keep their own revision")
        self.assertGreater(found_from_pair, 0, "expected demo-repo entries using demoGitops")

    def _render_platform_crs(self, extra_sets=()):
        cmd = ["helm", "template", "device-controller", CHART_DIR]
        for pf in PIN_FILES:
            cmd.extend(["-f", pf])
        for tmpl in PLATFORM_CR_TEMPLATES:
            cmd.extend(["-s", tmpl])
        for s in extra_sets:
            cmd.extend(["--set", s])
        out = subprocess.run(cmd, check=True, capture_output=True, text=True).stdout
        return [d for d in yaml.safe_load_all(out) if isinstance(d, dict)]

    def _assert_rendered_channels(self, docs, demo_repo, expected_stable, expected_early):
        found_mocks = set()
        pair_entries = 0
        for doc in docs:
            kind = doc.get("kind")
            if kind not in ("DeviceApplicationSet", "RobotType", "Robot"):
                continue
            name = (doc.get("metadata") or {}).get("name")
            for app in (doc.get("spec") or {}).get("applications") or []:
                if app.get("repo_url") != demo_repo:
                    continue
                key = (kind, name, app.get("path"))
                if key in EXPECTED_MOCKS:
                    self.assertNotIn(
                        "channels",
                        app,
                        f"{kind}/{name} ({app.get('path')}): mocks must never render channels",
                    )
                    found_mocks.add(key)
                else:
                    self.assertEqual(
                        app.get("revision"),
                        expected_stable,
                        f"{kind}/{name} ({app.get('path')}): revision must match demoGitops.stable",
                    )
                    if expected_early != expected_stable:
                        self.assertEqual(
                            app.get("channels"),
                            {"early": expected_early},
                            f"{kind}/{name} ({app.get('path')}): must render channels.early when commits differ",
                        )
                    else:
                        self.assertNotIn(
                            "channels",
                            app,
                            f"{kind}/{name} ({app.get('path')}): must omit channels when commits are equal",
                        )
                    pair_entries += 1
        self.assertEqual(found_mocks, EXPECTED_MOCKS)
        self.assertGreater(pair_entries, 0)

    def test_shipped_demo_repo_entries_render_channels_early_while_commits_differ_and_mocks_never_do(self):
        if not shutil.which("helm"):
            raise unittest.SkipTest("helm is not on PATH")
        dg = self.values.get("demoGitops") or {}
        demo_repo = dg["repo_url"]
        stable = dg["stable"]
        early = dg["early"]

        # 1. Shipped values as-is (works both while early != stable and after promote when early == stable).
        self._assert_rendered_channels(self._render_platform_crs(), demo_repo, stable, early)

        # 2. Differing commits against the shipped entries (still exercises channels.early after promote).
        diff_early = "0" * 40 if stable != "0" * 40 else "1" * 40
        self._assert_rendered_channels(
            self._render_platform_crs([f"demoGitops.early={diff_early}"]),
            demo_repo,
            stable,
            diff_early,
        )

        # 3. Equal commits against the shipped entries (exercises omission of channels while early != stable).
        self._assert_rendered_channels(
            self._render_platform_crs([f"demoGitops.early={stable}"]),
            demo_repo,
            stable,
            stable,
        )


class CrdGuardTest(unittest.TestCase):
    """crd_guard_test.sh passes on the shipped CRDs and fails when any of the four lacks channels.early."""

    def test_shipped_crds_pass(self):
        r = subprocess.run(["bash", CRD_GUARD], capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_fails_when_any_crd_lacks_channels(self):
        for fname in ("deviceapplicationsets.yaml", "devices.yaml", "robots.yaml", "robottypes.yaml"):
            tmp = os.path.join(H.tmpdir(), "crds")
            shutil.copytree(CRDS_DIR, tmp)
            target = os.path.join(tmp, fname)
            with open(target) as fh:
                doc = yaml.safe_load(fh)
            for v in doc["spec"]["versions"]:
                props = (
                    v["schema"]["openAPIV3Schema"]["properties"]["spec"]["properties"]
                    ["applications"]["items"]["properties"]
                )
                props.pop("channels", None)
            with open(target, "w") as fh:
                yaml.safe_dump(doc, fh)
            r = subprocess.run(["bash", CRD_GUARD, tmp], capture_output=True, text=True)
            self.assertNotEqual(r.returncode, 0, f"expected {fname} without channels to fail crd_guard_test.sh")
            self.assertIn("channels.early", r.stderr, fname)


if __name__ == "__main__":
    unittest.main()
