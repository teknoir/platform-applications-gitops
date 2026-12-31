#!/usr/bin/env bash
# helm-unittest does not render crds/, so this guards them separately.
# Every CRD in crds/ must carry Prune=false,Delete=false: the Application has prune: true,
# and pruning a CRD deletes all its objects (Robots carry a finalizer only the nextgen
# reconciler removes). Run: charts/device-controller/tests/crd_guard_test.sh
set -euo pipefail
dir="${1:-$(cd "$(dirname "$0")/../crds" && pwd)}"
fail=0
for f in "$dir"/*.yaml; do
  if ! awk '/^kind: CustomResourceDefinition/{k=1} /argocd.argoproj.io\/sync-options: *Prune=false,Delete=false/{a=1} END{exit !(k&&a)}' "$f"; then
    echo "FAIL: $f lacks argocd.argoproj.io/sync-options: Prune=false,Delete=false" >&2; fail=1
  fi
done
chart="$(cd "$(dirname "$0")/.." && pwd)"
if python3 -I -c 'import sys,yaml; sys.exit(0 if ((yaml.safe_load(open(sys.argv[1])) or {}).get("desktop") or {}).get("enabled") else 1)' "$chart/values.yaml"; then
  python3 -I -c 'import sys,yaml; d=yaml.safe_load(open(sys.argv[1])); sys.exit(0 if all("desktop" in v["schema"]["openAPIV3Schema"]["properties"]["spec"]["properties"] for v in d["spec"]["versions"]) else 1)' "$dir/devices.yaml" \
    || { echo "FAIL: desktop.enabled is true but crds/devices.yaml has no spec.desktop (copy the Device CRD of a desktop-capable device-controller)" >&2; fail=1; }
fi
for name in deviceapplicationsets.yaml devices.yaml robots.yaml robottypes.yaml; do
  f="$dir/$name"
  if [ ! -f "$f" ]; then
    echo "FAIL: $f is missing" >&2; fail=1
    continue
  fi
  python3 -I -c '
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
versions = (d or {}).get("spec", {}).get("versions") or []
ok = bool(versions) and all(
    "early" in (
        ((((v.get("schema") or {}).get("openAPIV3Schema") or {})
          .get("properties") or {}).get("spec") or {})
        .get("properties", {}).get("applications", {})
        .get("items", {}).get("properties", {})
        .get("channels", {}).get("properties", {})
    )
    for v in versions
)
sys.exit(0 if ok else 1)
' "$f" || { echo "FAIL: $f lacks spec.applications[].channels.early (copy regenerated CRDs from device-controller)" >&2; fail=1; }
done
[ "$fail" = 0 ] && echo "ok: all $(ls "$dir"/*.yaml | wc -l) CRDs are protected from prune/delete and define spec.applications[].channels.early"
exit "$fail"
