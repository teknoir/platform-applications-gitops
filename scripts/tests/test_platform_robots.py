"""Shipped RobotTypes and Robots in charts/device-controller/values.yaml: capability name shape and
hardware-class alignment (each Robot's teknoir.org/hw-class is one of its RobotType's capabilities)."""
import os
import re
import unittest

import yaml

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
VALUES = os.path.join(ROOT, "charts", "device-controller", "values.yaml")
CAPABILITY_RE = re.compile(r"^[a-z0-9]([-a-z0-9]*[a-z0-9])?$")


def load_values():
    with open(VALUES) as fh:
        return yaml.safe_load(fh)


class PlatformRobotsValues(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.values = load_values()
        cls.robot_types = cls.values.get("platformRobotTypes") or []
        cls.robots = cls.values.get("platformRobots") or []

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


if __name__ == "__main__":
    unittest.main()
