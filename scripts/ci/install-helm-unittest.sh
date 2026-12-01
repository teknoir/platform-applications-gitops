#!/usr/bin/env bash
# Install the helm-unittest plugin (pinned version and sha256) for the helm-unittest and scripts-tests jobs.
#
#   scripts/ci/install-helm-unittest.sh
#
# Not `helm plugin install`: the plugin's install hook downloads the release checksum file again with `curl -s`
# and on the GitHub runners (since 2026-12-01) fails with "shasum: standard input: no properly formatted SHA
# checksum lines found", although the release is intact. The release tgz is the whole plugin (plugin.yaml and
# the binary), so it is verified against the sha256 from the release's helm-unittest-checksum.sha and unpacked
# into helm's plugins directory. Needs helm, curl, sha256sum and tar.
set -euo pipefail

version=1.1.2
sha256=de03d6b7ba7683282064702d0b36fbbe812ab2a22691fa3a8b2ce57c2682609c # helm-unittest-linux-amd64-1.1.2.tgz

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
curl -fsSL --retry 5 --retry-all-errors -o "$tmp/helm-unittest.tgz" \
  "https://github.com/helm-unittest/helm-unittest/releases/download/v${version}/helm-unittest-linux-amd64-${version}.tgz"
echo "${sha256}  $tmp/helm-unittest.tgz" | sha256sum -c -
dir="$(helm env HELM_PLUGINS)/helm-unittest"
rm -rf "$dir"
mkdir -p "$dir"
tar -xzf "$tmp/helm-unittest.tgz" -C "$dir"
helm plugin list | grep -q '^unittest' || { echo "helm-unittest is not listed by helm plugin list" >&2; exit 1; }
echo "helm-unittest ${version} installed into $dir"
