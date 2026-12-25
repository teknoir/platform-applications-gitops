"""scripts/ci/kubeconform.sh over tiny render dirs (the kubeconform job of .github/workflows/ci.yml). Needs
kubeconform on PATH, and network the first time (scripts/ci/kubeconform-schemas.sh keeps the schemas); skipped without."""
import os
import shutil
import subprocess
import sys
import unittest

import yaml

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import helpers as H  # noqa: E402

SCRIPT = os.path.join(H.SCRIPTS, "ci", "kubeconform.sh")
SCHEMAS_SCRIPT = os.path.join(H.SCRIPTS, "ci", "kubeconform-schemas.sh")

DEPLOYMENT = """\
apiVersion: apps/v1
kind: Deployment
metadata: {name: web, namespace: ns}
spec:
  replicas: 1
  selector: {matchLabels: {app: web}}
  template:
    metadata: {labels: {app: web}}
    spec:
      containers:
        - {name: web, image: "ghcr.io/teknoir/x:sha-1234abcd@sha256:%s"}
""" % ("a" * 64)

APPLICATION = """\
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata: {name: a, namespace: teknoir-system}
spec:
  project: default
  destination: {namespace: ns, server: "https://kubernetes.default.svc"}
  source: {repoURL: "https://github.com/teknoir/platform-applications-gitops", path: charts/x, targetRevision: main}
"""

INVALID = DEPLOYMENT.replace("replicas: 1", 'replicas: "two"')

# pass 2 validates the argoproj.io group without -ignore-missing-schemas: an unknown kind of that group has no schema
NOKIND = """\
apiVersion: argoproj.io/v1alpha1
kind: NoSuchKind
metadata: {name: x, namespace: ns}
"""

# the same, hidden in the items of a v1 List
NOKIND_LIST = """\
apiVersion: v1
kind: List
items:
  - apiVersion: argoproj.io/v1alpha1
    kind: NoSuchKind
    metadata: {name: x, namespace: ns}
"""


@unittest.skipUnless(shutil.which("kubeconform"), "kubeconform not installed")
@unittest.skipIf(os.environ.get("CI_OFFLINE") == "1", "needs network for the schemas")
class Kubeconform(unittest.TestCase):
    def render(self, *docs):
        d = H.tmpdir()
        os.makedirs(os.path.join(d, "apps"))
        for i, text in enumerate(docs):
            with open(os.path.join(d, "apps", f"{i}.yaml"), "w") as fh:
                fh.write(text)
        return d

    def run_script(self, render, **env):
        return subprocess.run(["bash", SCRIPT, render], capture_output=True, text=True, env={**os.environ, **env})

    def test_a_valid_render_passes(self):
        r = self.run_script(self.render(DEPLOYMENT, APPLICATION))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_an_invalid_resource_fails(self):
        r = self.run_script(self.render(INVALID, APPLICATION))
        self.assertNotEqual(r.returncode, 0, r.stdout)
        self.assertIn("pass 1 FAILED", r.stderr)

    def test_an_unknown_kind_of_a_checked_group_fails_pass_2(self):
        r = self.run_script(self.render(DEPLOYMENT, NOKIND))
        self.assertNotEqual(r.returncode, 0, r.stdout)
        self.assertIn("pass 2 FAILED", r.stderr)

    def test_an_unknown_kind_in_a_list_fails_pass_2(self):
        r = self.run_script(self.render(DEPLOYMENT, NOKIND_LIST))
        self.assertNotEqual(r.returncode, 0, r.stdout)
        self.assertIn("pass 2 FAILED", r.stderr)

    def test_a_later_run_needs_no_network(self):
        render = self.render(DEPLOYMENT, APPLICATION)
        self.assertEqual(self.run_script(render).returncode, 0)  # fetches the schemas if they are not there yet
        r = self.run_script(render, https_proxy="http://127.0.0.1:9", GIT_ALLOW_PROTOCOL="none")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertNotIn("failed downloading schema", r.stdout + r.stderr)

    def test_an_unusable_argument_is_a_usage_error(self):
        r = subprocess.run(["bash", SCRIPT], capture_output=True, text=True)
        self.assertEqual(r.returncode, 2)
        r = subprocess.run(["bash", SCRIPT, os.path.join(H.tmpdir(), "nope")], capture_output=True, text=True)
        self.assertEqual(r.returncode, 2)


class Schemas(unittest.TestCase):
    def test_a_directory_of_somebody_else_is_never_replaced(self):
        d = H.tmpdir()
        mine = os.path.join(d, "mine.txt")
        with open(mine, "w") as fh:
            fh.write("keep")
        r = subprocess.run(["bash", SCHEMAS_SCRIPT, d], capture_output=True, text=True)
        self.assertEqual(r.returncode, 2, r.stdout + r.stderr)
        self.assertTrue(os.path.isfile(mine))

    def test_every_job_with_kubeconform_restores_the_schemas(self):
        with open(os.path.join(os.path.dirname(H.SCRIPTS), ".github", "workflows", "ci.yml")) as fh:
            jobs = yaml.safe_load(fh)["jobs"]
        checked = []
        for name, job in jobs.items():
            steps = job.get("steps") or []
            if not any("install-kubeconform.sh" in str(s.get("run")) for s in steps):
                continue
            checked.append(name)
            cache = [s["with"] for s in steps if str(s.get("uses", "")).startswith("actions/cache@")]
            self.assertEqual([c["path"] for c in cache], ["~/.cache/teknoir-gitops/kubeconform-schemas"], name)
            self.assertIn("hashFiles('scripts/ci/kubeconform-schemas.sh')", cache[0]["key"], name)
        self.assertEqual(sorted(checked), ["kubeconform", "scripts-tests"])


if __name__ == "__main__":
    unittest.main()
