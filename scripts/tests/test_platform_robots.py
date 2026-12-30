"""Shipped RobotTypes, Robots and DeviceApplicationSets in charts/device-controller/values.yaml:
capability name shape, hardware-class alignment, selector capability guards, and migration parity."""
import os
import re
import unittest

import yaml

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
VALUES = os.path.join(ROOT, "charts", "device-controller", "values.yaml")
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

    # TEMPORARY (P2 migration, plans/robot-types-fleets-channels/p2/contract.md): remove this test
    # together with demo-humanoid and demo-kitti in step 5.
    def test_migration_use_case_applications_equal_demo_fleets(self):
        sets_by_key = {(d["namespace"], d["name"]): d for d in self.das_list}
        for use_name, demo_name in (("use-humanoid", "demo-humanoid"), ("use-kitti", "demo-kitti")):
            demo_das = sets_by_key.get(("teknoir-demo", demo_name))
            use_das = sets_by_key.get(("teknoir-demo", use_name))
            if demo_das is None or use_das is None:
                continue
            self.assertEqual(
                use_das.get("applications"),
                demo_das.get("applications"),
                f"teknoir-demo/{use_name} applications must equal teknoir-demo/{demo_name} during migration",
            )


if __name__ == "__main__":
    unittest.main()
