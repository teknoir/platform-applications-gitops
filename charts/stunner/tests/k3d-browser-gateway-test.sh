#!/usr/bin/env bash
# Behavioural test of the browser-only TURN gateway of charts/stunner (templates/browser-gateway.yaml,
# plans/nvr-webrtc-cloud-design.md) on the REAL STUNner 1.2.1 operator, on the LOCAL THROWAWAY cluster
# context k3d-teknoir-dev (any other context is refused). It is the staging precondition "two STUNner
# GatewayClasses on one operator, without re-rendering teknoir-turn".
#
# What it does: installs the chart (browser.enabled=false) into stunner-system with the committed values, waits for the
# device gateway teknoir-turn and its stunnerd Deployment, records what must not change (the Deployment's generation,
# ReplicaSet and pod UIDs, the spec of the teknoir-turn / wg-hub objects, the stunnerd config line), then
#   1. creates stunner-browser-auth-secret and upgrades with browser.enabled=true: the second GatewayClass is Accepted,
#      Gateway teknoir-turn-browser Programmed, its OWN dataplane Deployment Ready and its stunnerd config routes to
#      media-relays (the relay pod) and not to wg-hub, while teknoir-turn is untouched (no re-roll, same config). The
#      browser GatewayConfig names its own Dataplane teknoir-browser (metrics endpoint on, same image) with the
#      ingress-only NetworkPolicy stunner-browser-metrics, and the device Dataplane default keeps enableMetricsEndpoint
#      false;
#   2. upgrades with browser.enabled=false: the browser objects, their Dataplane and the NetworkPolicy are gone,
#      teknoir-turn untouched.
# UDPRoute status is not asserted (it says BackendNotFound for headless Services, design note): the stunnerd config
# and logs are the truth.
#
# Stand-ins: headless Services wg-hub-pods (teknoir-ztna, UDP 51820) and wg-media-relays (teknoir-media, UDP 8189,
# selector of charts/ztna/templates/media.yaml), each with a pause pod behind it. The TURN shared secrets are made from
# /dev/urandom here and applied from a pipe: never printed, never in a file or argv of a child process.
#
# Repeatable: it refuses to start when stunner-system, teknoir-ztna, teknoir-media, a STUNner CRD or one of the
# GatewayClasses already exists (a leftover or a real install), and removes everything it created on exit: the release (with
# its cluster-scoped GatewayClasses and Dataplane), the namespaces, the STUNner CRDs and, only when the cluster had
# none, the Gateway API CRDs of charts/gateway-api-crds (k3s ships its own, which are used then and left alone).
#
#   charts/stunner/tests/k3d-browser-gateway-test.sh
#
# Needs: kubectl, helm, jq; the cluster pulls docker.io/l7mp/* and registry.k8s.io/pause.
# shellcheck disable=SC2015  # "test && ok || bad": ok and bad always return 0
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART="$(cd "${HERE}/.." && pwd)"
CRDS_FILE="$(cd "${CHART}/../gateway-api-crds/crds" && pwd)/gateway-api-standard-v1.4.1.yaml"
CONTEXT=k3d-teknoir-dev
NS=stunner-system
HUB_NS=teknoir-ztna
MEDIA_NS=teknoir-media
REL=stunner
GC_DEV=stunner-gatewayclass
GC_BROWSER=stunner-browser-gatewayclass
PAUSE=registry.k8s.io/pause:3.10

for t in kubectl helm jq; do command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 2; }; done
kubectl config get-contexts -o name | grep -qx "$CONTEXT" || { echo "context $CONTEXT does not exist (k3d cluster create teknoir-dev)" >&2; exit 2; }
KC=(kubectl --context "$CONTEXT")
HELM=(helm --kube-context "$CONTEXT")
"${KC[@]}" get ns >/dev/null 2>&1 || { echo "context $CONTEXT is not reachable (k3d cluster start teknoir-dev)" >&2; exit 2; }
if [[ ! -d "$CHART/charts" ]] || ! ls "$CHART"/charts/stunner-*.tgz >/dev/null 2>&1; then
  helm dependency build "$CHART" >/dev/null || { echo "helm dependency build failed" >&2; exit 2; }
fi

leftover=()
for n in "$NS" "$HUB_NS" "$MEDIA_NS"; do "${KC[@]}" get ns "$n" >/dev/null 2>&1 && leftover+=("namespace/$n"); done
for g in "$GC_DEV" "$GC_BROWSER"; do "${KC[@]}" get gatewayclass "$g" >/dev/null 2>&1 && leftover+=("gatewayclass/$g"); done
"${KC[@]}" get crd -o name 2>/dev/null | grep -q '\.stunner\.l7mp\.io$' && leftover+=("STUNner CRDs")
if ((${#leftover[@]})); then
  echo "refusing: ${CONTEXT} already has ${leftover[*]} (a leftover of an earlier run, or a real install)" >&2
  exit 2
fi

TMP=$(mktemp -d)
pass=0; failn=0
ok()  { printf 'ok   %s\n' "$*"; pass=$((pass+1)); }
bad() { printf 'FAIL %s\n' "$*"; failn=$((failn+1)); }
note() { printf 'note %s\n' "$*"; }
# check <description> <command...>: ok when the command succeeds
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else bad "$d"; fi; }
# wait_for <seconds> <command...>: poll once a second until the command succeeds
wait_for() { local t=$1; shift; local i; for ((i = 0; i < t; i++)); do "$@" >/dev/null 2>&1 && return 0; sleep 1; done; return 1; }

installed_gwapi=0
cleanup() {
  trap - EXIT
  "${HELM[@]}" uninstall "$REL" -n "$NS" --wait --timeout 120s >/dev/null 2>&1 || true
  "${KC[@]}" delete gatewayclass "$GC_DEV" "$GC_BROWSER" --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
  "${KC[@]}" delete dataplanes.stunner.l7mp.io --all --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
  "${KC[@]}" delete ns "$NS" "$HUB_NS" "$MEDIA_NS" --ignore-not-found --timeout=120s >/dev/null 2>&1 || true
  for c in $("${KC[@]}" get crd -o name 2>/dev/null | grep '\.stunner\.l7mp\.io$'); do
    "${KC[@]}" delete "$c" --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
  done
  [[ $installed_gwapi == 1 ]] && "${KC[@]}" delete -f "$CRDS_FILE" --ignore-not-found --timeout=120s >/dev/null 2>&1
  rm -rf "$TMP"
}
trap cleanup EXIT

# ---- setup ------------------------------------------------------------------------------------------------------
if ! "${KC[@]}" get crd gatewayclasses.gateway.networking.k8s.io >/dev/null 2>&1; then
  "${KC[@]}" apply --server-side -f "$CRDS_FILE" >/dev/null || { echo "cannot apply the Gateway API CRDs" >&2; exit 2; }
  installed_gwapi=1
  "${KC[@]}" wait --for=condition=Established crd/gatewayclasses.gateway.networking.k8s.io crd/gateways.gateway.networking.k8s.io --timeout=60s >/dev/null
else
  note "Gateway API CRDs already on $CONTEXT ($("${KC[@]}" get crd gatewayclasses.gateway.networking.k8s.io -o jsonpath='{.metadata.annotations.gateway\.networking\.k8s\.io/bundle-version}')): used, left alone"
fi

"${KC[@]}" create ns "$NS" >/dev/null && "${KC[@]}" label ns "$NS" istio-injection=disabled >/dev/null \
  && "${KC[@]}" create ns "$HUB_NS" >/dev/null && "${KC[@]}" create ns "$MEDIA_NS" >/dev/null \
  || { echo "cannot create namespaces" >&2; exit 2; }

# TURN-REST secret (type ephemeral + 48 random bytes, as infra/scripts/gen-stunner-auth-secret.sh): from a pipe only
mk_secret() { # <name>
  printf '%s\n' 'apiVersion: v1' 'kind: Secret' 'metadata:' "  name: $1" "  namespace: $NS" 'type: Opaque' \
    'stringData:' '  type: ephemeral' "  secret: \"$(head -c 48 /dev/urandom | base64 -w0)\"" |
    "${KC[@]}" create -f - >/dev/null
}
mk_secret stunner-auth-secret || { echo "cannot create stunner-auth-secret" >&2; exit 2; }

"${KC[@]}" apply -f - >/dev/null <<EOF || { echo "cannot create the stand-in backends" >&2; exit 2; }
apiVersion: v1
kind: Service
metadata: {name: wg-hub-pods, namespace: $HUB_NS}
spec:
  clusterIP: None
  publishNotReadyAddresses: true
  selector: {app.kubernetes.io/name: wg-hub, app.kubernetes.io/component: hub}
  ports: [{name: wg, port: 51820, protocol: UDP}]
---
apiVersion: v1
kind: Pod
metadata: {name: hub-standin, namespace: $HUB_NS, labels: {app.kubernetes.io/name: wg-hub, app.kubernetes.io/component: hub}}
spec:
  containers: [{name: pause, image: $PAUSE}]
---
apiVersion: v1
kind: Service
metadata: {name: wg-media-relays, namespace: $MEDIA_NS}
spec:
  clusterIP: None
  publishNotReadyAddresses: true
  selector: {ztna.teknoir.org/component: media-relay}
  ports: [{name: webrtc-ice, port: 8189, protocol: UDP}]
---
apiVersion: v1
kind: Pod
metadata: {name: relay-standin, namespace: $MEDIA_NS, labels: {ztna.teknoir.org/component: media-relay}}
spec:
  containers: [{name: pause, image: $PAUSE}]
EOF
"${KC[@]}" -n "$HUB_NS" wait --for=condition=Ready pod/hub-standin --timeout=120s >/dev/null || { echo "hub stand-in not Ready" >&2; exit 2; }
"${KC[@]}" -n "$MEDIA_NS" wait --for=condition=Ready pod/relay-standin --timeout=120s >/dev/null || { echo "relay stand-in not Ready" >&2; exit 2; }
HUB_IP=$("${KC[@]}" -n "$HUB_NS" get pod hub-standin -o jsonpath='{.status.podIP}')
RELAY_IP=$("${KC[@]}" -n "$MEDIA_NS" get pod relay-standin -o jsonpath='{.status.podIP}')

# ---- helpers on the cluster state --------------------------------------------------------------------------------
dp_ready()  { [[ "$("${KC[@]}" -n "$NS" get deploy "$1" -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" == 1 ]]; }
gw_cond()   { "${KC[@]}" -n "$NS" get gateway "$1" -o jsonpath="{.status.conditions[?(@.type==\"$2\")].status}" 2>/dev/null; }
gc_cond()   { "${KC[@]}" get gatewayclass "$1" -o jsonpath="{.status.conditions[?(@.type==\"$2\")].status}" 2>/dev/null; }
gone()      { [[ -z "$("${KC[@]}" get "$@" --ignore-not-found -o name 2>/dev/null)" ]]; }   # <get args>: no such object
# the dataplane pods carry app=stunner and the related-gateway labels (the Deployment selector uses matchExpressions)
dp_selector() { "${KC[@]}" -n "$NS" get deploy "$1" -o json | jq -r '.spec.template.metadata.labels | to_entries | map("\(.key)=\(.value)") | join(",")'; }
# the last stunnerd config status line of a dataplane (listeners, routes, clusters, endpoints)
dp_status() { "${KC[@]}" -n "$NS" logs "deploy/$1" --tail=-1 2>/dev/null |
  jq -rR 'fromjson? | select((.msg // "") | startswith("New dataplane status")) | .msg' | tail -n 1; }
# generation, ReplicaSet names and pod UIDs of a dataplane Deployment, one string
dp_identity() {
  local sel; sel=$(dp_selector "$1")
  printf 'generation=%s\n' "$("${KC[@]}" -n "$NS" get deploy "$1" -o jsonpath='{.metadata.generation}')"
  "${KC[@]}" -n "$NS" get rs -l "$sel" -o json | jq -r '.items[] | select(.spec.replicas > 0) | "rs=\(.metadata.name)"' | sort
  "${KC[@]}" -n "$NS" get pods -l "$sel" -o json | jq -r '.items[] | "pod=\(.metadata.name) uid=\(.metadata.uid)"' | sort
}
# the spec and generation of the objects of the device gateway, normalized (sorted keys)
dev_objects() {
  { "${KC[@]}" -n "$NS" get gatewayconfigs.stunner.l7mp.io stunner-gatewayconfig -o json
    "${KC[@]}" -n "$NS" get gateway teknoir-turn -o json
    "${KC[@]}" -n "$NS" get udproutes.stunner.l7mp.io wg-hub -o json
    "${KC[@]}" get gatewayclass "$GC_DEV" -o json; } |
    jq -S '{kind: .kind, name: .metadata.name, generation: .metadata.generation, annotations: (.metadata.annotations // {}), spec: .spec}'
}

# ---- 1. the device gateway alone (browser.enabled=false) ----------------------------------------------------------
echo "== install charts/stunner with browser.enabled=false"
"${HELM[@]}" upgrade --install "$REL" "$CHART" -n "$NS" --set browser.enabled=false --wait --timeout 5m >"$TMP/helm1.log" 2>&1 \
  || { echo "helm install failed:" >&2; tail -20 "$TMP/helm1.log" >&2; exit 2; }
wait_for 120 dp_ready teknoir-turn || { echo "dataplane teknoir-turn did not become Ready" >&2; exit 2; }
check "Gateway teknoir-turn Programmed" test "$(gw_cond teknoir-turn Programmed)" = True
check "GatewayClass $GC_DEV Accepted" test "$(gc_cond "$GC_DEV" Accepted)" = True
gone gatewayclass "$GC_BROWSER" && gone -n "$NS" gateway teknoir-turn-browser && gone -n "$NS" deploy teknoir-turn-browser \
  && gone dataplanes.stunner.l7mp.io teknoir-browser && gone -n "$NS" networkpolicy stunner-browser-metrics \
  && ok "no browser GatewayClass, Gateway, dataplane, Dataplane or metrics NetworkPolicy with browser.enabled=false" \
  || bad "browser objects exist with browser.enabled=false"
want_dev() { local s; s=$(dp_status teknoir-turn); [[ $s == *'routes=[stunner-system/wg-hub]'* && $s == *"endpoints=[${HUB_IP}:<51820-51820>]"* && $s == *'status=READY'* ]]; }
wait_for 90 want_dev
check "teknoir-turn stunnerd lists routes=[wg-hub] with the hub endpoint ${HUB_IP}:51820" want_dev

BEFORE_ID=$(dp_identity teknoir-turn)
BEFORE_OBJ=$(dev_objects)
BEFORE_STATUS=$(dp_status teknoir-turn)
BEFORE_SVC=$("${KC[@]}" -n "$NS" get svc teknoir-turn -o json | jq -S '.spec | {type, ports, externalTrafficPolicy}')
[[ -n $BEFORE_ID && -n $BEFORE_OBJ && -n $BEFORE_STATUS ]] || { echo "could not record the teknoir-turn baseline" >&2; exit 2; }
note "baseline: $(printf '%s' "$BEFORE_ID" | tr '\n' ' ' | cut -c1-200)"

same_dev() { # <description>: teknoir-turn is what it was
  local d=$1
  [[ "$(dp_identity teknoir-turn)" == "$BEFORE_ID" ]] && ok "$d: dataplane Deployment generation, ReplicaSet and pod UIDs unchanged (no re-roll)" \
    || { bad "$d: teknoir-turn dataplane changed"; diff <(printf '%s\n' "$BEFORE_ID") <(dp_identity teknoir-turn) | sed 's/^/     /'; }
  [[ "$(dev_objects)" == "$BEFORE_OBJ" ]] && ok "$d: GatewayConfig, Gateway, UDPRoute wg-hub and GatewayClass specs byte-identical" \
    || { bad "$d: teknoir-turn objects changed"; diff <(printf '%s\n' "$BEFORE_OBJ") <(dev_objects) | sed 's/^/     /'; }
  [[ "$("${KC[@]}" -n "$NS" get svc teknoir-turn -o json | jq -S '.spec | {type, ports, externalTrafficPolicy}')" == "$BEFORE_SVC" ]] \
    && ok "$d: LoadBalancer Service teknoir-turn unchanged" || bad "$d: Service teknoir-turn changed"
  [[ "$(dp_status teknoir-turn)" == "$BEFORE_STATUS" ]] && ok "$d: teknoir-turn stunnerd config unchanged (still routes=[wg-hub])" \
    || { bad "$d: teknoir-turn stunnerd config changed"; printf '     before: %s\n     after:  %s\n' "${BEFORE_STATUS:0:600}" "$(dp_status teknoir-turn | cut -c1-600)"; }
}

# ---- 2. browser.enabled=true --------------------------------------------------------------------------------------
echo "== upgrade with browser.enabled=true (second GatewayClass on the same operator)"
mk_secret stunner-browser-auth-secret || { echo "cannot create stunner-browser-auth-secret" >&2; exit 2; }
"${HELM[@]}" upgrade "$REL" "$CHART" -n "$NS" --set browser.enabled=true --wait --timeout 5m >"$TMP/helm2.log" 2>&1 \
  || { echo "helm upgrade (browser on) failed:" >&2; tail -20 "$TMP/helm2.log" >&2; exit 2; }
wait_for 120 dp_ready teknoir-turn-browser
want_browser() { local s; s=$(dp_status teknoir-turn-browser); [[ $s == *'routes=[stunner-system/media-relays]'* && $s == *"endpoints=[${RELAY_IP}:<8189-8189>]"* && $s == *'status=READY'* ]]; }
wait_for 90 want_browser

check "GatewayClass $GC_BROWSER Accepted" test "$(gc_cond "$GC_BROWSER" Accepted)" = True
check "Gateway teknoir-turn-browser Programmed" test "$(gw_cond teknoir-turn-browser Programmed)" = True
check "browser dataplane Deployment teknoir-turn-browser Ready" dp_ready teknoir-turn-browser
BROWSER_SEL=$(dp_selector teknoir-turn-browser)
BROWSER_UID=$("${KC[@]}" -n "$NS" get pods -l "$BROWSER_SEL" -o jsonpath='{.items[0].metadata.uid}' 2>/dev/null)
if [[ -n $BROWSER_UID && $BEFORE_ID != *"$BROWSER_UID"* && $BROWSER_SEL != "$(dp_selector teknoir-turn)" ]]; then
  ok "the browser dataplane is its own Deployment and pod, not a teknoir-turn pod"
else bad "the browser dataplane shares or lacks a pod"; fi
browser_svc_ok() { "${KC[@]}" -n "$NS" get svc teknoir-turn-browser -o json |
  jq -e '.spec.type == "LoadBalancer" and ([.spec.ports[] | "\(.port)/\(.protocol)"] | sort) == ["3479/UDP", "3480/TCP"]'; }
# browser.tls.enabled defaults to true (#355): TURN over UDP on 3479 plus the TURN-TCP listener on 3480.
check "browser Service teknoir-turn-browser is a LoadBalancer on 3479/UDP and 3480/TCP" browser_svc_ok
BS=$(dp_status teknoir-turn-browser)
[[ $BS == *'routes=[stunner-system/media-relays]'* ]] && ok "browser stunnerd lists routes=[media-relays]" || bad "browser stunnerd routes: ${BS:0:500}"
[[ $BS == *"endpoints=[${RELAY_IP}:<8189-8189>]"* ]] && ok "browser route endpoint is the relay pod ${RELAY_IP}:8189 only" || bad "browser route endpoint: ${BS:0:500}"
[[ $BS != *wg-hub* && $BS != *51820* ]] && ok "browser stunnerd does not name wg-hub or the WireGuard port" || bad "browser stunnerd names wg-hub: ${BS:0:500}"
[[ $BS == *'realm="browser.stunner.l7mp.io"'* ]] && ok "browser stunnerd uses realm browser.stunner.l7mp.io" || bad "browser stunnerd realm: ${BS:0:300}"

# V3-1: the browser stunnerd runs on its own Dataplane with the metrics endpoint; the device Dataplane default and
# the teknoir-turn pod are untouched (same image, metrics off, no restart).
dp_field() { "${KC[@]}" get dataplanes.stunner.l7mp.io "$1" -o jsonpath="{.spec.$2}" 2>/dev/null; }
check "browser Dataplane teknoir-browser has enableMetricsEndpoint true" test "$(dp_field teknoir-browser enableMetricsEndpoint)" = true
check "device Dataplane default keeps enableMetricsEndpoint false" test "$(dp_field default enableMetricsEndpoint)" = false
[[ "$(dp_field teknoir-browser image)" == "$(dp_field default image)" ]] \
  && ok "browser Dataplane uses the same stunnerd image as default ($(dp_field teknoir-browser image))" \
  || bad "browser Dataplane image '$(dp_field teknoir-browser image)' differs from default '$(dp_field default image)'"
check "browser GatewayConfig names Dataplane teknoir-browser" test \
  "$("${KC[@]}" -n "$NS" get gatewayconfigs.stunner.l7mp.io stunner-browser-gatewayconfig -o jsonpath='{.spec.dataplane}')" = teknoir-browser
browser_netpol() {
  "${KC[@]}" -n "$NS" get networkpolicy stunner-browser-metrics -o json |
    jq -e '.spec.policyTypes == ["Ingress"]
      and .spec.podSelector.matchLabels == {"stunner.l7mp.io/related-gateway-name":"teknoir-turn-browser"}
      and ([.spec.ingress[]|select(.from==null)|.ports[]|"\(.protocol)/\(.port)"]|sort) == ["TCP/3480","TCP/8086","UDP/3479"]
      and ([.spec.ingress[]|select(.from!=null)|{ns:.from[0].namespaceSelector.matchLabels["kubernetes.io/metadata.name"],ports:[(.ports//[])[]|"\(.protocol)/\(.port // "all")"]}]|sort_by(.ns)) == [{"ns":"teknoir-media","ports":["UDP/all"]},{"ns":"teknoir-system","ports":["TCP/8080"]}]'
}
check "NetworkPolicy stunner-browser-metrics selects only the browser dataplane and admits 8080 (teknoir-system), UDP from teknoir-media, the TURN and health ports" browser_netpol
S=$(dp_status teknoir-turn)
[[ $S == *'routes=[stunner-system/wg-hub]'* && $S != *media-relays* ]] && ok "teknoir-turn stunnerd still lists routes=[wg-hub] and not media-relays" || bad "teknoir-turn stunnerd routes: ${S:0:500}"
sleep 10   # let the operator settle: a late re-render of teknoir-turn would show here
check "teknoir-turn dataplane pod not restarted by the browser Dataplane (same Deployment, ReplicaSet and pod UID)" \
  test "$(dp_identity teknoir-turn)" = "$BEFORE_ID"
same_dev "browser on"

# ---- 3. browser.enabled=false again -------------------------------------------------------------------------------
echo "== upgrade with browser.enabled=false (the browser objects go away)"
"${HELM[@]}" upgrade "$REL" "$CHART" -n "$NS" --set browser.enabled=false --wait --timeout 5m >"$TMP/helm3.log" 2>&1 \
  || { echo "helm upgrade (browser off) failed:" >&2; tail -20 "$TMP/helm3.log" >&2; exit 2; }
browser_gone() {
  gone gatewayclass "$GC_BROWSER" && gone -n "$NS" gateway teknoir-turn-browser && gone -n "$NS" gatewayconfigs.stunner.l7mp.io stunner-browser-gatewayconfig \
    && gone -n "$NS" udproutes.stunner.l7mp.io media-relays && gone -n "$NS" deploy teknoir-turn-browser && gone -n "$NS" svc teknoir-turn-browser \
    && gone dataplanes.stunner.l7mp.io teknoir-browser && gone -n "$NS" networkpolicy stunner-browser-metrics \
    && gone -n "$NS" pods -l "$BROWSER_SEL"
}
wait_for 120 browser_gone
check "browser GatewayClass, GatewayConfig, Gateway, UDPRoute, Deployment, Service, Dataplane, metrics NetworkPolicy and pods removed" browser_gone
same_dev "browser off"
check "teknoir-turn still Ready" dp_ready teknoir-turn

echo
echo "$pass ok, $failn FAIL"
[[ $failn -eq 0 ]]
