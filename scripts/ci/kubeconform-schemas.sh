#!/usr/bin/env bash
# Put the schemas scripts/ci/kubeconform.sh validates against into a directory: the Kubernetes API of staging's version
# and the datreeio CRDs catalog, each at a pinned commit. Does nothing when the directory already holds them.
#
#   kubeconform-schemas.sh DIR      ->  DIR/kubernetes/<kind>-<group>-<version>.json, DIR/crds/<group>/<kind>_<version>.json
#
# kubeconform can download each schema by itself, from raw.githubusercontent.com. That was about 150 requests per run, and
# GitHub refused some of them when several pull requests ran at once ("failed downloading schema"): the required check went
# red and Kargo's pin pull requests stood still. Here two git fetches bring all of them (about 10 s), and
# .github/workflows/ci.yml keeps the directory in the Actions cache, keyed on this file.
#
# To bump: change a commit or the version here, nothing else. Needs git.
set -euo pipefail

# Staging's Kubernetes minor (kubectl --context r415 version).
KUBERNETES_VERSION=1.34.0
KUBERNETES_REPO=https://github.com/yannh/kubernetes-json-schema
KUBERNETES_REF=d1c4696e4196b30341bd6831f1eaead0585ce936
# The catalog. Take a new commit of its main when a needed CRD appears there.
CRDS_REPO=https://github.com/datreeio/CRDs-catalog
CRDS_REF=04af58d740718c4dc719441bf39fb284c784f4a8

usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; }

[[ $# -eq 1 && -n $1 ]] || { usage >&2; exit 2; }
DIR=$1
WANT="kubernetes $KUBERNETES_VERSION $KUBERNETES_REF crds $CRDS_REF"
[[ "$(cat "$DIR/.refs" 2>/dev/null || true)" != "$WANT" ]] || exit 0
if [[ -e "$DIR" && ! -f "$DIR/.refs" ]]; then
  echo "kubeconform-schemas: $DIR exists and is not a schema directory; not replacing it" >&2
  exit 2
fi

mkdir -p "$(dirname "$DIR")"
tmp=$(mktemp -d "$(dirname "$DIR")/.kubeconform-schemas.XXXXXX")
trap 'rm -rf "$tmp"' EXIT

fetch() { # <name> <repo> <commit> [folder]: the files of one commit, of one folder only when given
  local git=(git -C "$tmp/$1") try
  git init -q "$tmp/$1"
  "${git[@]}" remote add origin "$2"
  [[ -z ${4:-} ]] || "${git[@]}" sparse-checkout set "$4"
  for try in 1 2 3; do
    if "${git[@]}" fetch -q --depth 1 --filter=blob:none origin "$3" && "${git[@]}" checkout -q FETCH_HEAD; then return 0; fi
    echo "kubeconform-schemas: fetching $2 failed (attempt $try of 3)" >&2
    sleep $((try * 5))
  done
  return 1
}
fetch kubernetes "$KUBERNETES_REPO" "$KUBERNETES_REF" "v$KUBERNETES_VERSION-standalone-strict"
fetch crds "$CRDS_REPO" "$CRDS_REF"

mkdir "$tmp/out"
mv "$tmp/kubernetes/v$KUBERNETES_VERSION-standalone-strict" "$tmp/out/kubernetes"
rm -rf "$tmp/crds/.git"
mv "$tmp/crds" "$tmp/out/crds"
# The stamp comes last, so a directory that was cut short is fetched again.
echo "$WANT" >"$tmp/out/.refs"
rm -rf "$DIR"
mv "$tmp/out" "$DIR"
echo "kubeconform-schemas: fetched into $DIR"
