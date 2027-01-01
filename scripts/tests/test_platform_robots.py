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
USE_CASE_KEY = "fleet.teknoir.org/use-case"
CAMERA_USE_CASE_FOLDERS = frozenset({
    "fleets/demo-humanoid",
    "fleets/demo-kitti",
    "fleets/surveillance",
    "fleets/lab-arm",
})
# Live video only: the relay base, never apps/vision (which would bring Triton, mediamtx and the pipeline).
RELAY_USE_CASE_FOLDER = "fleets/camera-comparison"
RELAY_APP = "apps/camera-relay"
HW_FOLDER_PREFIX = "types/hw-"
GPU_METRICS_FOLDER = "types/gpu-metrics/"
GPU_PROMETHEUS = GPU_METRICS_FOLDER + "prometheus.yaml"
HARDWARE_TYPES = frozenset({"vision-station-jetson", "mobile-robot", "vision-station"})


def load_values():
    with open(VALUES) as fh:
        return yaml.safe_load(fh)


def _selector_has_key(selector, key):
    if not isinstance(selector, dict):
        return False
    match_labels = selector.get("matchLabels")
    if isinstance(match_labels, dict) and key in match_labels:
        return True
    match_exprs = selector.get("matchExpressions")
    if isinstance(match_exprs, list):
        for expr in match_exprs:
            if isinstance(expr, dict) and expr.get("key") == key:
                return True
    return False


def _use_case_fleet_errors(das_list):
    """Validate application ordering and apps/vision presence on fleets selecting fleet.teknoir.org/use-case."""
    errors = []
    for das in das_list:
        if not _selector_has_key(das.get("selector"), USE_CASE_KEY):
            continue
        ns = das.get("namespace", "")
        name = das.get("name", "?")
        paths = [str(app.get("path") or "").strip("/") for app in (das.get("applications") or [])]

        seen_non_app = False
        for path in paths:
            if path.startswith("apps/"):
                if seen_non_app:
                    errors.append(
                        f"{ns}/{name}: {path!r} must come before non-apps/* entries "
                        f"(apps/* bases set empty defaults such as instances: [] and would wipe overlays); got {paths}"
                    )
            else:
                seen_non_app = True

        camera_folders = [p for p in paths if p in CAMERA_USE_CASE_FOLDERS]
        if camera_folders and "apps/vision" not in paths:
            errors.append(
                f"{ns}/{name}: lists camera folder(s) {camera_folders} without 'apps/vision'; got {paths}"
            )

        if RELAY_USE_CASE_FOLDER in paths:
            if RELAY_APP not in paths:
                errors.append(f"{ns}/{name}: lists {RELAY_USE_CASE_FOLDER!r} without {RELAY_APP!r}; got {paths}")
            if "apps/vision" in paths:
                errors.append(f"{ns}/{name}: lists {RELAY_USE_CASE_FOLDER!r} with 'apps/vision'; got {paths}")
    return errors


def _type_paths(robot_type):
    apps = (robot_type.get("spec") or {}).get("applications") or []
    return [str(app.get("path") or "").strip("/") for app in apps]


def _hardware_folder_errors(robot_types, robots):
    """Validate the types/hw-* folder of each RobotType that lists one."""
    errors = []
    for rt in robot_types:
        ns = rt.get("namespace", "")
        name = rt.get("name", "?")
        paths = _type_paths(rt)
        hw = [p for p in paths if p.startswith(HW_FOLDER_PREFIX)]
        if not hw:
            continue
        if len(hw) != 1:
            errors.append(f"{ns}/{name}: lists more than one hardware folder: {hw}")
            continue
        hw_class = hw[0][len(HW_FOLDER_PREFIX):]
        if hw_class not in ((rt.get("spec") or {}).get("capabilities") or []):
            errors.append(f"{ns}/{name}: lists {hw[0]!r} without the capability {hw_class!r}")
        for robot in robots:
            if robot.get("namespace") != ns or (robot.get("spec") or {}).get("type") != name:
                continue
            robot_class = (robot.get("labels") or {}).get("teknoir.org/hw-class")
            if robot_class != hw_class:
                errors.append(f"{ns}/{name}: lists {hw[0]!r}, but robot {robot.get('name')!r} is {robot_class!r}")
        if GPU_PROMETHEUS not in paths:
            errors.append(f"{ns}/{name}: lists {hw[0]!r} without {GPU_PROMETHEUS!r}")
        earlier = [p for p in paths[:paths.index(hw[0])] if not p.startswith(GPU_METRICS_FOLDER)]
        if earlier:
            errors.append(f"{ns}/{name}: {hw[0]!r} must come before the type's own folder(s) {earlier}")
    return errors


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

    def test_use_case_fleets_list_apps_first_and_camera_fleets_include_apps_vision(self):
        # Guard: apps/vision sets instances: [] and base streams, so listing it after a use-case
        # overlay folder would wipe cameras; every camera use-case fleet must list apps/vision first.
        use_case_fleets = [
            d for d in self.das_list if _selector_has_key(d.get("selector"), USE_CASE_KEY)
        ]
        self.assertTrue(use_case_fleets, "expected at least one fleet selecting fleet.teknoir.org/use-case")
        self.assertEqual(_use_case_fleet_errors(self.das_list), [])
        shipped_paths = {
            str(app.get("path") or "").strip("/")
            for d in use_case_fleets
            for app in (d.get("applications") or [])
        }
        self.assertTrue(
            CAMERA_USE_CASE_FOLDERS <= shipped_paths,
            f"expected shipped use-case fleets to cover {sorted(CAMERA_USE_CASE_FOLDERS)}, got {sorted(shipped_paths)}",
        )
        self.assertIn(RELAY_USE_CASE_FOLDER, shipped_paths)

    def test_use_case_fleet_guard_rejects_bad_order_and_missing_apps_vision(self):
        bad_order = [{
            "name": "use-bad-order",
            "namespace": "teknoir-demo",
            "selector": {"matchLabels": {USE_CASE_KEY: "kitti"}},
            "applications": [
                {"path": "fleets/demo-kitti"},
                {"path": "apps/vision"},
            ],
        }]
        errs = _use_case_fleet_errors(bad_order)
        self.assertEqual(len(errs), 1)
        self.assertIn("must come before", errs[0])

        missing_vision = [{
            "name": "use-no-vision",
            "namespace": "teknoir-demo",
            "selector": {"matchExpressions": [{"key": USE_CASE_KEY, "operator": "In", "values": ["lab-arm"]}]},
            "applications": [{"path": "fleets/lab-arm"}],
        }]
        errs = _use_case_fleet_errors(missing_vision)
        self.assertEqual(len(errs), 1)
        self.assertIn("without 'apps/vision'", errs[0])

        def relay_errors(*paths):
            return _use_case_fleet_errors([{
                "name": "use-relay",
                "namespace": "teknoir-demo",
                "selector": {"matchLabels": {USE_CASE_KEY: "camera-comparison"}},
                "applications": [{"path": p} for p in paths],
            }])

        self.assertEqual(relay_errors("apps/camera-relay", "fleets/camera-comparison"), [])
        errs = relay_errors("fleets/camera-comparison")
        self.assertEqual(len(errs), 1)
        self.assertIn("without 'apps/camera-relay'", errs[0])
        errs = relay_errors("apps/vision", "apps/camera-relay", "fleets/camera-comparison")
        self.assertEqual(len(errs), 1)
        self.assertIn("with 'apps/vision'", errs[0])

        ok = [
            {
                "name": "use-other",
                "namespace": "teknoir-demo",
                "selector": {"matchLabels": {USE_CASE_KEY: "other"}},
                "applications": [{"path": "apps/other"}, {"path": "fleets/other"}],
            },
            {
                "name": "not-use-case",
                "namespace": "teknoir-demo",
                "selector": {"matchLabels": {"ring": "dev"}},
                "applications": [{"path": "fleets/demo-kitti"}, {"path": "apps/vision"}],
            },
        ]
        self.assertEqual(_use_case_fleet_errors(ok), [])

    def test_robot_types_with_a_hardware_folder_match_their_hardware(self):
        self.assertEqual(_hardware_folder_errors(self.robot_types, self.robots), [])
        listing = {
            rt["name"] for rt in self.robot_types if any(p.startswith(HW_FOLDER_PREFIX) for p in _type_paths(rt))
        }
        self.assertEqual(listing, HARDWARE_TYPES)

    def test_hardware_folder_guard_rejects_wrong_class_missing_prometheus_and_bad_order(self):
        def errors(paths, capabilities=("jetson-orin",), robot_class="jetson-orin"):
            rt = {
                "name": "t",
                "namespace": "ns",
                "spec": {"capabilities": list(capabilities), "applications": [{"path": p} for p in paths]},
            }
            robot = {"name": "r", "namespace": "ns", "labels": {"teknoir.org/hw-class": robot_class}, "spec": {"type": "t"}}
            return _hardware_folder_errors([rt], [robot])

        good = [GPU_PROMETHEUS, "types/hw-jetson-orin", "types/own"]
        self.assertEqual(errors(good), [])
        self.assertIn("without the capability", errors(good, capabilities=())[0])
        self.assertIn("but robot 'r'", errors(good, robot_class="nvidia-rtx")[0])
        self.assertIn("more than one", errors(good + ["types/hw-nvidia-rtx"])[0])
        self.assertIn("without 'types/gpu-metrics/prometheus.yaml'", errors(good[1:])[0])
        self.assertIn("must come before", errors([GPU_PROMETHEUS, "types/own", "types/hw-jetson-orin"])[0])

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
