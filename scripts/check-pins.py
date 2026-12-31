#!/usr/bin/env python3
"""Release lint for the gitops render (plans/cicd/proposal-v4.md).

Checks the rendered manifests of a release (scripts/staging-render.sh output, or any YAML files):

  errors, from day 1
    revision-not-release   a gitops Application whose targetRevision is not the release SHA (release given only)
    plugin-revision-not-release  a <name>-plugin-revision ConfigMap whose data.revision is not the release SHA
                           (release given only; CI v4 P9.1 plugin git mode)
    release-invalid        the release given is not a 40-hex commit SHA
    chart-dependency-range a chart dependency that is a range, not an exact version (charts/, plugins/charts/)
    fleet-pointer          a fleet/<class>.yaml that is not one class named after its file with a 40-hex revision
    exception-expired      an exception of release-policy.yaml past its date
    app-not-roundtrip-stable  a rendered Application with a field that ArgoCD's Go types drop when they write the
                           object back (an empty `sources: []`, an empty-string/null/empty-list omitempty field)
    das-channel-selector   a DeviceApplicationSet whose selector names release.teknoir.org/channel
    das-priority-band      a DeviceApplicationSet selecting on fleet.teknoir.org/use-case without priority 200,
                           or on fleet.teknoir.org/station without priority 300
    das-assignment-keys    a DeviceApplicationSet whose selector names both fleet.teknoir.org/use-case and
                           fleet.teknoir.org/station
  errors once release-policy.yaml has `images: deny`, otherwise warnings
    first-party-unpinned   a first-party image that is not repo:<tag>@sha256:<digest>
    first-party-latest     the same, with :latest or no tag
  warnings
    third-party-no-digest  a third-party image without a digest (exact version tags are fine)
    cr-revision            a teknoir.org DeviceApplicationSet/Device/Robot/RobotType with a revision that is not 40-hex
    profile-version        a Profile with spec.plugins[].spec.version or *Version/image* values
    floating               images that restarts or hook reruns re-pull (pullPolicy Always or no digest)
  info
    excepted               a first-party image covered by an unexpired exception

Usage: check-pins.py [--policy FILE] [--release SHA] [--project teknoir-cloud] [--repo-root DIR]
                     [--today YYYY-MM-DD] [--json] [--quiet] PATH...
Exit status 1 when there is any error. Python 3 stdlib + PyYAML.
"""
from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import re
import sys
from dataclasses import dataclass, field, asdict

import yaml

SHA40 = re.compile(r"^[0-9a-f]{40}$")
# repo:<tag>@sha256:<digest>, or repo@sha256:<digest> (charts with a separate digest value render no tag)
PINNED = re.compile(r"(:[A-Za-z0-9._-]+)?@sha256:[0-9a-f]{64}$")
DIGEST = re.compile(r"@sha256:[0-9a-f]{64}$")
GITOPS_SUFFIX = "platform-applications-gitops"
CR_KINDS = {"DeviceApplicationSet", "Device", "Robot", "RobotType"}
CHANNEL_SELECTOR_KEY = "release.teknoir.org/channel"
USE_CASE_SELECTOR_KEY = "fleet.teknoir.org/use-case"
STATION_SELECTOR_KEY = "fleet.teknoir.org/station"
USE_CASE_PRIORITY = 200
STATION_PRIORITY = 300
POD_PATHS = {  # kind -> path to the PodSpec
    "Pod": ("spec",),
    "Deployment": ("spec", "template", "spec"),
    "StatefulSet": ("spec", "template", "spec"),
    "DaemonSet": ("spec", "template", "spec"),
    "ReplicaSet": ("spec", "template", "spec"),
    "Job": ("spec", "template", "spec"),
    "CronJob": ("spec", "jobTemplate", "spec", "template", "spec"),
}
DEFAULT_PREFIXES = ["ghcr.io/teknoir/", "harbor.teknoir.cloud/", "docker.io/tekn0ir/"]


@dataclass
class Finding:
    level: str            # error | warn | info
    code: str
    message: str
    where: str = ""

    def line(self) -> str:
        w = f" [{self.where}]" if self.where else ""
        return f"{self.level.upper():5} {self.code}: {self.message}{w}"


@dataclass
class ImageRef:
    image: str
    pull_policy: str
    where: str            # Kind/name container

    @property
    def digest_pinned(self) -> bool:
        return bool(DIGEST.search(self.image))


# ---------------------------------------------------------------------------------------------
# Loading
# ---------------------------------------------------------------------------------------------
class _Loader(yaml.SafeLoader):
    """SafeLoader that accepts a bare '=' (YAML 1.1 'value' tag), which the prometheus CRDs contain."""


_Loader.add_constructor("tag:yaml.org,2002:value", lambda loader, node: "=")


def load_docs(paths: list[str]) -> list[tuple[str, dict]]:
    """(file, document) for every YAML document under the paths (files or directories)."""
    files: list[str] = []
    for p in paths:
        if os.path.isdir(p):
            for root, _, names in os.walk(p):
                files += [os.path.join(root, n) for n in sorted(names) if n.endswith((".yaml", ".yml"))]
        else:
            files.append(p)
    docs = []
    for f in sorted(files):
        with open(f) as fh:
            try:
                for d in yaml.load_all(fh, Loader=_Loader):
                    if isinstance(d, dict):
                        docs.append((f, d))
            except yaml.YAMLError as e:
                raise SystemExit(f"{f}: not valid YAML: {e}")
    return docs


def load_policy(path: str | None) -> dict:
    # Unknown keys (e.g. the removed audience_hub_tags/portal_profile_controller_tags of an older checkout) are
    # ignored: images are built from main only since CI v4, so every new wg-hub and profile-controller tag contains
    # the audience check and the portal code, and the old allowlists would fail closed on every machine-written pin.
    pol = {"images": "warn", "cr_revisions": "warn", "first_party_prefixes": DEFAULT_PREFIXES, "exceptions": []}
    known = set(pol)
    if path:
        with open(path) as fh:
            pol.update({k: v for k, v in (yaml.safe_load(fh) or {}).items() if k in known})
    if pol["images"] not in ("warn", "deny"):
        raise SystemExit(f"release-policy: images must be warn or deny, got {pol['images']!r}")
    if pol["cr_revisions"] not in ("warn", "deny"):
        raise SystemExit(f"release-policy: cr_revisions must be warn or deny, got {pol['cr_revisions']!r}")
    return pol


# ---------------------------------------------------------------------------------------------
# Image collection
# ---------------------------------------------------------------------------------------------
def _dig(d: dict, path: tuple[str, ...]):
    for k in path:
        if not isinstance(d, dict):
            return None
        d = d.get(k)
    return d


def collect_images(docs: list[tuple[str, dict]]) -> list[ImageRef]:
    out: list[ImageRef] = []
    for _, d in docs:
        kind = d.get("kind")
        path = POD_PATHS.get(kind)
        if not path:
            continue
        spec = _dig(d, path)
        if not isinstance(spec, dict):
            continue
        name = (d.get("metadata") or {}).get("name", "?")
        ns = (d.get("metadata") or {}).get("namespace", "")
        for key in ("initContainers", "containers", "ephemeralContainers"):
            for c in spec.get(key) or []:
                img = c.get("image")
                if img:
                    out.append(ImageRef(str(img), str(c.get("imagePullPolicy", "")),
                                        f"{kind}/{ns + '/' if ns else ''}{name} {c.get('name', '')}"))
    return out


def is_first_party(image: str, prefixes: list[str]) -> bool:
    return any(image.startswith(p) for p in prefixes)


def image_tag(image: str) -> str | None:
    """The tag of repo:tag[@digest] ('' when there is none)."""
    ref = image.split("@", 1)[0]
    last = ref.rsplit("/", 1)[-1]
    return last.split(":", 1)[1] if ":" in last else ""


def image_without_digest(image: str) -> str:
    return image.split("@", 1)[0]


# ---------------------------------------------------------------------------------------------
# Exceptions
# ---------------------------------------------------------------------------------------------
def _date(v) -> dt.date:
    if isinstance(v, dt.datetime):
        return v.date()
    if isinstance(v, dt.date):
        return v
    return dt.date.fromisoformat(str(v))


def exception_matches(exc: dict, image: str) -> bool:
    pat = str(exc.get("image", ""))
    ref = image_without_digest(image)
    return ref.startswith(pat[:-1]) if pat.endswith("*") else ref == pat


def check_exceptions(policy: dict, today: dt.date) -> list[Finding]:
    out = []
    for exc in policy.get("exceptions") or []:
        missing = [k for k in ("image", "reason", "owner", "expires") if not exc.get(k)]
        if missing:
            out.append(Finding("error", "exception-invalid", f"exception {exc.get('image')!r} lacks {missing}"))
            continue
        exp = _date(exc["expires"])
        if exp < today:
            out.append(Finding("error", "exception-expired",
                               f"exception for {exc['image']} expired {exp} (owner {exc['owner']}): "
                               f"{exc['reason']}. Pin the image or extend the date in a reviewed PR"))
    return out


# ---------------------------------------------------------------------------------------------
# Checks
# ---------------------------------------------------------------------------------------------
def check_images(images: list[ImageRef], policy: dict, today: dt.date, verbose: bool = False) -> list[Finding]:
    prefixes = policy.get("first_party_prefixes") or DEFAULT_PREFIXES
    level = "error" if policy.get("images") == "deny" else "warn"
    excs = [e for e in (policy.get("exceptions") or []) if e.get("expires") and _date(e["expires"]) >= today and e.get("image")]
    out: list[Finding] = []
    floating: dict[str, list[str]] = {}
    seen_third: dict[str, list[str]] = {}
    for im in images:
        if im.image == "auto":      # istio's injection placeholder
            continue
        if is_first_party(im.image, prefixes):
            if PINNED.search(im.image):
                continue
            exc = next((e for e in excs if exception_matches(e, im.image)), None)
            tag = image_tag(im.image)
            if exc:
                out.append(Finding("info", "excepted", f"{im.image} floats by exception until {_date(exc['expires'])} "
                                   f"(owner {exc['owner']}: {exc['reason']})", im.where))
                floating.setdefault(im.image, []).append(im.where)
                continue
            code = "first-party-latest" if tag in ("", "latest") else "first-party-unpinned"
            out.append(Finding(level, code, f"{im.image} is not <tag>@sha256:<digest>", im.where))
            floating.setdefault(im.image, []).append(im.where)
        else:
            if not im.digest_pinned:
                seen_third.setdefault(im.image, []).append(im.where)
                if image_tag(im.image) in ("", "latest") or im.pull_policy == "Always":
                    floating.setdefault(im.image, []).append(im.where)
    exact = []
    for img, wheres in sorted(seen_third.items()):
        tag = image_tag(img)
        if tag in ("", "latest"):
            out.append(Finding("warn", "third-party-no-digest", f"{img} (floating tag)", ", ".join(sorted(set(wheres)))))
        elif verbose:
            out.append(Finding("warn", "third-party-no-digest", img, ", ".join(sorted(set(wheres)))))
        else:
            exact.append(img)
    if exact:
        out.append(Finding("warn", "third-party-no-digest",
                           f"{len(exact)} third-party image(s) with an exact version tag but no digest (-v lists them)"))
    if floating:
        out.append(Finding("warn", "floating",
                           f"{len(floating)} image(s) will be re-pulled by restarts or hook reruns: "
                           + ", ".join(sorted(floating))))
    return out


def is_gitops_source(src: dict) -> bool:
    return str(src.get("repoURL", "")).rstrip("/").endswith(GITOPS_SUFFIX)


def gitops_sources(app: dict) -> list[tuple[int | None, dict]]:
    """(index, source) of an Application whose repoURL is this repository: its single `source`, or each entry of
    a multi-source `sources` list (the kargo Application's `ref: values` source, for one)."""
    spec = app.get("spec") or {}
    pairs: list[tuple[int | None, dict]] = []
    if isinstance(spec.get("source"), dict) and is_gitops_source(spec["source"]):
        pairs.append((None, spec["source"]))
    for i, src in enumerate(spec.get("sources") or []):
        if isinstance(src, dict) and is_gitops_source(src):
            pairs.append((i, src))
    return pairs


def gitops_apps(docs: list[tuple[str, dict]]) -> list[dict]:
    return [d for _, d in docs if d.get("kind") == "Application" and gitops_sources(d)]


def check_applications(docs: list[tuple[str, dict]], release: str | None, project: str) -> list[Finding]:
    """Every gitops Application of staging must follow the release. Only teknoir-cloud follows a release: the other
    environment branches follow their branch name (app-of-apps.revision), so their Applications are not checked.
    A missing release (a pull request) is not an error either. Every source of this repository is checked: the
    single `source`, and every entry of a multi-source `sources` list (an OCI chart's own targetRevision is not
    this repository's)."""
    out = []
    if project != "teknoir-cloud":
        return out                     # teknoir-online, teknoir-local, ... follow their branch name
    apps = gitops_apps(docs)
    if not release:
        return out                     # a PR (Kargo pin, a hand change): the Applications are not on a release yet
    if not SHA40.match(release):
        out.append(Finding("error", "release-invalid", f"release '{release}' is not a 40-hex commit SHA"))
        return out
    for a in apps:
        name = a["metadata"]["name"]
        for i, src in gitops_sources(a):
            tr = src.get("targetRevision", "")
            if tr != release:
                where = f"Application/{name}" if i is None else f"Application/{name} sources[{i}]"
                out.append(Finding("error", "revision-not-release",
                                   f"targetRevision is '{tr}', want the release {release[:12]}", where))
    return out


def check_plugin_revisions(docs: list[tuple[str, dict]], release: str | None) -> list[Finding]:
    """A rendered <profile-controller>-plugin-revision ConfigMap carries the revision profile-controller renders the
    profile-plugin Applications at in git mode (CI v4 P9.1, charts/profile-controller templates/
    plugin-revision-configmap.yaml). Every release overwrites it with the root's verified commit, so any other value
    means plugins would be rendered at a commit this release does not hold. Only checked when a release is given (a
    pull request is not on one); a staging render without git mode has no such ConfigMap and nothing is reported."""
    out: list[Finding] = []
    if not release:
        return out
    for _, d in docs:
        if d.get("kind") != "ConfigMap":
            continue
        name = str((d.get("metadata") or {}).get("name", ""))
        if not name.endswith("-plugin-revision"):
            continue
        rev = (d.get("data") or {}).get("revision")
        if rev != release:
            out.append(Finding("error", "plugin-revision-not-release",
                               f"data.revision is {rev!r}, want the release {release[:12]}", f"ConfigMap/{name}"))
    return out


# Application fields that ArgoCD's Go types (v3.5.1, pkg/apis/application/v1alpha1) serialize even when empty
# (no `omitempty`); an empty value there survives a round trip. Everything else empty is dropped.
_KEEP_EMPTY_STRING = {"project", "repoURL", "kind"}
# free-form content that is kept as written (map values, raw JSON)
_OPAQUE = {"annotations", "labels", "valuesObject", "info"}


def _roundtrip_unstable(node, path: str, key: str = "") -> list[str]:
    """Paths in an Application whose value ArgoCD would drop when it writes the object back: null, an empty list,
    an empty string (except the few non-omitempty keys), an empty labels/annotations map."""
    bad: list[str] = []
    if isinstance(node, dict):
        for k, v in node.items():
            p = f"{path}.{k}" if path else str(k)
            if k == "creationTimestamp":
                continue
            if v is None or v == [] or (isinstance(v, str) and v == "" and k not in _KEEP_EMPTY_STRING) \
                    or (v == {} and k in ("labels", "annotations")):
                bad.append(p)
            elif k not in _OPAQUE:
                bad += _roundtrip_unstable(v, p, str(k))
    elif isinstance(node, list):
        for i, v in enumerate(node):
            p = f"{path}[{i}]"
            if v is None or (isinstance(v, str) and v == "" and key not in _KEEP_EMPTY_STRING):
                bad.append(p)
            else:
                bad += _roundtrip_unstable(v, p, key)
    return bad


def check_roundtrip(docs: list[tuple[str, dict]]) -> list[Finding]:
    """argocd-server writes Sync and Terminate as a full Update of the Application through its Go types, so every
    omitempty field that is stored empty is dropped by the first UI/CLI sync. That changes spec on the wire, and
    so such an Application changes spec on its first UI sync. Hence the rendered Applications must already
    be what ArgoCD would write back."""
    out = []
    for _, d in docs:
        if d.get("kind") != "Application":
            continue
        meta = d.get("metadata") or {}
        for p in _roundtrip_unstable({k: v for k, v in d.items() if k in ("metadata", "spec")}, ""):
            out.append(Finding("error", "app-not-roundtrip-stable",
                               f"{p} is empty; ArgoCD drops it when it writes the Application back, so remove it from the template",
                               f"Application/{meta.get('name', '?')}"))
    return out


_RANGE = re.compile(r"[\^~<>*|,]|\bx\b|\bX\b|\s-\s|^$|^v?\d+(\.\d+)?$")


def check_chart_deps(repo_root: str) -> list[Finding]:
    """Chart dependencies must be exact versions (a range lets a republished chart change a release). Also the
    imported profile plugin charts under plugins/charts/ (CI v4 P9.1): whichever of them ships first, its dependency
    must be exact before a render pulls it in."""
    out = []
    for sub in ("charts", "plugins/charts"):
        charts = os.path.join(repo_root, *sub.split("/"))
        if not os.path.isdir(charts):
            continue
        for name in sorted(os.listdir(charts)):
            cy = os.path.join(charts, name, "Chart.yaml")
            if not os.path.isfile(cy):
                continue
            with open(cy) as fh:
                try:
                    chart = yaml.safe_load(fh) or {}
                except yaml.YAMLError:
                    continue
            for dep in chart.get("dependencies") or []:
                v = str(dep.get("version", ""))
                if not v or _RANGE.search(v):
                    out.append(Finding("error", "chart-dependency-range",
                                       f"dependency {dep.get('name')} has version '{v}', not an exact version",
                                       f"{sub}/{name}/Chart.yaml"))
    return out


def check_fleet_pointers(repo_root: str) -> list[Finding]:
    """Every fleet/<class>.yaml (fleet/README.md, CI v4 P8.5 flow 3.5) is one class named after its file, with a
    40-hex commit: the device-controller templates fail a render otherwise, and a wrong pointer would reach
    devices only after a promotion."""
    out = []
    d = os.path.join(repo_root, "fleet")
    if not os.path.isdir(d):
        return out
    for name in sorted(os.listdir(d)):
        if not name.endswith((".yaml", ".yml")):
            continue
        path = os.path.join(d, name)
        cls = name.rsplit(".", 1)[0]
        where = f"fleet/{name}"
        try:
            with open(path) as fh:
                doc = yaml.safe_load(fh) or {}
        except yaml.YAMLError as e:
            out.append(Finding("error", "fleet-pointer", f"not valid YAML: {e}", where))
            continue
        fleets = doc.get("fleets") if isinstance(doc, dict) else None
        if not isinstance(fleets, dict) or len(fleets) != 1:
            out.append(Finding("error", "fleet-pointer",
                               f"must hold exactly one class under fleets, not {list(fleets) if isinstance(fleets, dict) else fleets!r}",
                               where))
            continue
        (found, entry), = fleets.items()
        if found != cls:
            out.append(Finding("error", "fleet-pointer",
                               f"holds class '{found}', but the file is named {cls}.yaml", where))
            continue
        rev = (entry or {}).get("revision") if isinstance(entry, dict) else None
        if not isinstance(rev, str) or not SHA40.match(rev):
            out.append(Finding("error", "fleet-pointer",
                               f"fleets.{found}.revision is {rev!r}, not a 40-hex commit", where))
    return out


def _walk_revisions(obj, path=""):
    if isinstance(obj, dict):
        for k, v in obj.items():
            if k == "revision" and isinstance(v, str):
                yield path + "/revision", v
            else:
                yield from _walk_revisions(v, f"{path}/{k}")
    elif isinstance(obj, list):
        for i, v in enumerate(obj):
            yield from _walk_revisions(v, f"{path}[{i}]")


def check_crs(docs: list[tuple[str, dict]], level: str = "warn") -> list[Finding]:
    """Rendered teknoir.org CRs (DeviceApplicationSet, Device, Robot, RobotType) must name a 40-hex commit.
    For DeviceApplicationSet, Robot and RobotType (not Device, which follows its own applications) every
    spec.applications item must also carry a revision: a missing or non-string one follows the repository's
    default branch, so a push there changes devices without a gitops PR (an empty string is left to the
    walker above, which reports it as not 40-hex). level is "warn" or "error" (policy cr_revisions: deny).
    Hand-applied CRs are not in the render."""
    out = []
    for _, d in docs:
        kind = d.get("kind")
        if kind in CR_KINDS and str(d.get("apiVersion", "")).startswith("teknoir.org/"):
            for p, rev in _walk_revisions(d.get("spec") or {}):
                if not SHA40.match(rev):
                    out.append(Finding(level, "cr-revision", f"revision '{rev}' at spec{p} is not a 40-hex commit",
                                       f"{d['kind']}/{d['metadata'].get('name')}"))
            if kind in ("DeviceApplicationSet", "Robot", "RobotType"):
                apps = (d.get("spec") or {}).get("applications")
                for i, item in enumerate(apps if isinstance(apps, list) else []):
                    if isinstance(item, dict) and isinstance(item.get("revision"), str):
                        continue  # "" is still reported as not 40-hex by the walker above
                    item = item if isinstance(item, dict) else {}
                    what = item.get("path") or item.get("repo_url")
                    out.append(Finding(level, "cr-revision",
                                       f"application {i} ({what}) at spec.applications[{i}] has no revision: "
                                       f"it follows the repository's default branch",
                                       f"{kind}/{d['metadata'].get('name')}"))
    return out


def _selector_keys(selector) -> set[str]:
    """Label keys referenced by a Kubernetes LabelSelector (matchLabels and matchExpressions)."""
    keys: set[str] = set()
    if not isinstance(selector, dict):
        return keys
    ml = selector.get("matchLabels")
    if isinstance(ml, dict):
        keys.update(str(k) for k in ml.keys())
    me = selector.get("matchExpressions")
    if isinstance(me, list):
        for expr in me:
            if isinstance(expr, dict) and expr.get("key") is not None:
                keys.add(str(expr["key"]))
    return keys


def check_das_bands(docs: list[tuple[str, dict]]) -> list[Finding]:
    """Enforce DeviceApplicationSet selector and priority-band rules on rendered teknoir.org CRs:
    - release.teknoir.org/channel is never allowed in a DAS selector;
    - fleet.teknoir.org/use-case and fleet.teknoir.org/station may not appear together in one selector;
    - fleet.teknoir.org/use-case selectors must sit at priority 200;
    - fleet.teknoir.org/station selectors must sit at priority 300."""
    out: list[Finding] = []
    for _, d in docs:
        if d.get("kind") != "DeviceApplicationSet" or not str(d.get("apiVersion", "")).startswith("teknoir.org/"):
            continue
        meta = d.get("metadata") or {}
        name = meta.get("name", "?")
        ns = meta.get("namespace", "")
        where = f"DeviceApplicationSet/{ns}/{name}" if ns else f"DeviceApplicationSet/{name}"
        spec = d.get("spec") or {}
        keys = _selector_keys(spec.get("selector"))
        if CHANNEL_SELECTOR_KEY in keys:
            out.append(Finding("error", "das-channel-selector",
                               f"selector must not reference {CHANNEL_SELECTOR_KEY}", where))
        has_use_case = USE_CASE_SELECTOR_KEY in keys
        has_station = STATION_SELECTOR_KEY in keys
        prio = spec.get("priority")
        if has_use_case and has_station:
            out.append(Finding("error", "das-assignment-keys",
                               f"selector names both {USE_CASE_SELECTOR_KEY} and {STATION_SELECTOR_KEY}", where))
        elif has_use_case:
            if isinstance(prio, bool) or prio != USE_CASE_PRIORITY:
                got = "unset (default 0)" if prio is None else repr(prio)
                out.append(Finding("error", "das-priority-band",
                                   f"selector names {USE_CASE_SELECTOR_KEY} with priority {got}, want {USE_CASE_PRIORITY}",
                                   where))
        elif has_station:
            if isinstance(prio, bool) or prio != STATION_PRIORITY:
                got = "unset (default 0)" if prio is None else repr(prio)
                out.append(Finding("error", "das-priority-band",
                                   f"selector names {STATION_SELECTOR_KEY} with priority {got}, want {STATION_PRIORITY}",
                                   where))
    return out


def check_profiles(docs: list[tuple[str, dict]]) -> list[Finding]:
    out = []
    for _, d in docs:
        if d.get("kind") != "Profile" or not str(d.get("apiVersion", "")).startswith("teknoir.org/"):
            continue
        name = d["metadata"].get("name")
        for i, pl in enumerate((d.get("spec") or {}).get("plugins") or []):
            spec = (pl or {}).get("spec") or {}
            if spec.get("version"):
                out.append(Finding("warn", "profile-version", f"plugin {pl.get('name', i)} sets spec.version={spec['version']}", f"Profile/{name}"))
            vals = (pl or {}).get("values") or (pl or {}).get("helm", {}).get("values") or {}
            if isinstance(vals, str):
                try:
                    vals = yaml.safe_load(vals) or {}
                except yaml.YAMLError:
                    vals = {}
            for k in (vals if isinstance(vals, dict) else {}):
                if re.search(r"Version$", k) or k.startswith("image"):
                    out.append(Finding("warn", "profile-version", f"plugin {pl.get('name', i)} values key '{k}' pins an image or version", f"Profile/{name}"))
    return out


def app_set_changes(live: set[str], candidate: set[str]) -> tuple[list[str], list[str]]:
    """(added, removed) Application names; a removal prunes the app and its PVCs, hence --allow-remove."""
    return sorted(candidate - live), sorted(live - candidate)


def lint(docs, *, policy: dict, release: str | None, project: str, repo_root: str | None, today: dt.date,
         verbose: bool = False) -> list[Finding]:
    out: list[Finding] = []
    out += check_applications(docs, release, project)
    out += check_plugin_revisions(docs, release)
    out += check_roundtrip(docs)
    out += check_exceptions(policy, today)
    if repo_root:
        out += check_chart_deps(repo_root)
        out += check_fleet_pointers(repo_root)
    out += check_images(collect_images(docs), policy, today, verbose)
    out += check_crs(docs, "error" if policy.get("cr_revisions") == "deny" else "warn")
    out += check_das_bands(docs)
    out += check_profiles(docs)
    return out


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0], formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("paths", nargs="+", help="rendered YAML files or directories")
    ap.add_argument("--policy", default=os.path.join(os.path.dirname(os.path.abspath(__file__)), "release-policy.yaml"))
    ap.add_argument("--release", help="the release commit SHA every gitops Application must follow")
    ap.add_argument("--project", default="teknoir-cloud")
    ap.add_argument("--repo-root", help="checkout whose charts/*/Chart.yaml and plugins/charts/*/Chart.yaml dependencies "
                                        "and fleet/*.yaml pointers are checked")
    ap.add_argument("--today", help="YYYY-MM-DD (default: today, for the exception expiry)")
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--quiet", action="store_true", help="only errors")
    ap.add_argument("--only", help="comma list of finding codes: report (and fail on) only those, e.g. first-party-unpinned")
    ap.add_argument("-v", "--verbose", action="store_true", help="list every third-party image without a digest")
    a = ap.parse_args(argv)
    today = dt.date.fromisoformat(a.today) if a.today else dt.date.today()
    findings = lint(load_docs(a.paths), policy=load_policy(a.policy), release=a.release, project=a.project,
                    repo_root=a.repo_root, today=today, verbose=a.verbose)
    if a.only:
        only = {c.strip() for c in a.only.split(",") if c.strip()}
        findings = [f for f in findings if f.code in only]
    errors = [f for f in findings if f.level == "error"]
    if a.json:
        print(json.dumps([asdict(f) for f in findings], indent=2))
    else:
        for f in findings:
            if not a.quiet or f.level == "error":
                print(f.line())
        print(f"check-pins: {len(errors)} error(s), {sum(f.level == 'warn' for f in findings)} warning(s), "
              f"{sum(f.level == 'info' for f in findings)} excepted")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
