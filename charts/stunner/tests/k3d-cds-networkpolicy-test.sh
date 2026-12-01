#!/usr/bin/env bash
# Behavioural test of the NetworkPolicy on the STUNner config discovery service (charts/stunner
# templates/cds-networkpolicy.yaml, value cdsNetworkPolicy.enabled) on the REAL STUNner 1.2.1 operator, on the LOCAL
# THROWAWAY cluster context k3d-teknoir-dev (any other context is refused). The unit tests
# (tests/cds_networkpolicy_test.yaml) only prove what the policy says; this proves what the cluster does with it.
#
# Why: the operator's CDS (TCP 13478) has no authentication and serves every dataplane's full config, TURN shared secrets
# included. The policy admits only pods of stunner-system labelled app=stunner AND stunner.l7mp.io/related-gateway-namespace=
# stunner-system (the stunnerd dataplanes the operator creates) on 13478, and anyone on the health port 8081. If a label
# were wrong, the next dataplane roll would stall (a new stunnerd starts only once it reaches CDS), so the positive side
# matters as much as the negative one.
#
# What it does (no Istio, no ztna: browser.tls.enabled=false; headless stand-in Services for the UDPRoute backends):
#   0. calibration: a throwaway server/client pod pair and a deny-all NetworkPolicy prove that k3s's built-in kube-router
#      enforces NetworkPolicy on this cluster at all (client reaches the server, is blocked once the policy exists, reaches
#      it again once the policy is gone); without that the run fails, because every negative result below would be void;
#   1. installs charts/stunner with the policy on: both dataplane Deployments (teknoir-turn, teknoir-turn-browser) become Ready
#      (they need CDS config), their stunnerd logs show the CDS connection, then one dataplane is rolled
#      (`kubectl rollout restart`) and the new pod gets its config through the policy and becomes Ready;
#   2. probe pods (busybox, sleep; TCP connect only with `nc -z`, never a request, never a config body):
#      allowed: stunner-system, app=stunner + related-gateway-namespace=stunner-system (no related-gateway-name);
#      blocked: unlabelled; only app=stunner; only related-gateway-namespace; app=stunner + related-gateway-namespace of another
#      namespace; and a pod of ANOTHER namespace carrying both right labels (the policy has no namespaceSelector);
#   3. every probe pod reaches the health port 8081 (/healthz) and a blocked result only counts when the same pod reaches
#      8081 right after (kube-router answers a denied connect with a refusal or a timeout; a broken probe is neither);
#   4. upgrades with cdsNetworkPolicy.enabled=false: the policy is gone and every probe pod now reaches 13478 (so the blocks
#      above came from the policy and not from the probes or the cluster).
# Not testable here, and not tried: a hostNetwork pod on the node (or the node itself) bypasses NetworkPolicy, because node-local
# traffic is accepted by kube-router; that is the documented residual in the policy template, and it needs a privileged pod,
# which this test never creates.
# The TURN shared secrets are made from /dev/urandom and applied from a pipe: never printed, never in a file or argv. The
# stunnerd logs hold the dataplane config ("New configuration available"): they are only filtered for the one CDS connection
# message (a URL without credentials) and never printed otherwise.
#
# Repeatable: it refuses to start when stunner-system, teknoir-ztna, teknoir-media, cdsnp-other, a STUNner CRD or one of the
# GatewayClasses already exists (a leftover or a real install), and removes everything it created on exit: the release (with its
# cluster-scoped GatewayClasses and Dataplane), the namespaces, the STUNner CRDs and, only when the cluster had none, the
# Gateway API CRDs of charts/gateway-api-crds (k3s ships its own, which are used then and left alone).
#
#   charts/stunner/tests/k3d-cds-networkpolicy-test.sh
#
# Needs: kubectl, helm, jq; the cluster pulls docker.io/l7mp/*, docker.io/library/busybox and registry.k8s.io/pause.
# shellcheck disable=SC2015  # "test && ok || bad": ok and bad always return 0
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART="$(cd "${HERE}/.." && pwd)"
CRDS_FILE="$(cd "${CHART}/../gateway-api-crds/crds" && pwd)/gateway-api-standard-v1.4.1.yaml"
CONTEXT=k3d-teknoir-dev
NS=stunner-system
HUB_NS=teknoir-ztna
MEDIA_NS=teknoir-media
OTHER_NS=cdsnp-other
REL=stunner
GC_DEV=stunner-gatewayclass
GC_BROWSER=stunner-browser-gatewayclass
POLICY=stunner-config-discovery
CDS_PORT=13478
HEALTH_PORT=8081
OP_SEL=control-plane=stunner-gateway-operator-controller-manager
PAUSE=registry.k8s.io/pause:3.10
BUSYBOX=docker.io/library/busybox:1.37

for t in kubectl helm jq; do command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 2; }; done
kubectl config get-contexts -o name | grep -qx "$CONTEXT" || { echo "context $CONTEXT does not exist (k3d cluster create teknoir-dev)" >&2; exit 2; }
KC=(kubectl --context "$CONTEXT")
HELM=(helm --kube-context "$CONTEXT")
"${KC[@]}" get ns >/dev/null 2>&1 || { echo "context $CONTEXT is not reachable (k3d cluster start teknoir-dev)" >&2; exit 2; }
if [[ ! -d "$CHART/charts" ]] || ! ls "$CHART"/charts/stunner-*.tgz >/dev/null 2>&1; then
  helm dependency build "$CHART" >/dev/null || { echo "helm dependency build failed" >&2; exit 2; }
fi

leftover=()
for n in "$NS" "$HUB_NS" "$MEDIA_NS" "$OTHER_NS"; do "${KC[@]}" get ns "$n" >/dev/null 2>&1 && leftover+=("namespace/$n"); done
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
  "${KC[@]}" delete ns "$NS" "$HUB_NS" "$MEDIA_NS" "$OTHER_NS" --ignore-not-found --timeout=120s >/dev/null 2>&1 || true
  for c in $("${KC[@]}" get crd -o name 2>/dev/null | grep '\.stunner\.l7mp\.io$'); do
    "${KC[@]}" delete "$c" --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
  done
  [[ $installed_gwapi == 1 ]] && "${KC[@]}" delete -f "$CRDS_FILE" --ignore-not-found --timeout=120s >/dev/null 2>&1
  rm -rf "$TMP"
}
trap cleanup EXIT
summary() { echo; echo "$pass ok, $failn FAIL"; }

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
  && "${KC[@]}" create ns "$OTHER_NS" >/dev/null \
  || { echo "cannot create namespaces" >&2; exit 2; }

# TCP connect only: busybox nc -z -w 3 (exit 0 = connected). <ns> <pod> <ip> <port>
reach() { "${KC[@]}" -n "$1" exec "$2" -- nc -z -w 3 "$3" "$4" >/dev/null 2>&1; }

# ---- 0. calibration: is a NetworkPolicy enforced on this cluster at all? --------------------------------------------
echo "== calibration: a deny-all NetworkPolicy on a throwaway pod pair"
"${KC[@]}" -n "$OTHER_NS" run calib-server --image="$BUSYBOX" --restart=Never --labels=calib=server -- httpd -f -p 8080 -h /tmp >/dev/null \
  && "${KC[@]}" -n "$OTHER_NS" run calib-client --image="$BUSYBOX" --restart=Never --labels=calib=client -- sleep 3600 >/dev/null \
  || { echo "cannot create the calibration pods" >&2; exit 2; }
"${KC[@]}" -n "$OTHER_NS" wait --for=condition=Ready pod/calib-server pod/calib-client --timeout=180s >/dev/null || { echo "calibration pods not Ready" >&2; exit 2; }
CALIB_IP=$("${KC[@]}" -n "$OTHER_NS" get pod calib-server -o jsonpath='{.status.podIP}')
calib_open() { reach "$OTHER_NS" calib-client "$CALIB_IP" 8080; }
calib_shut() { ! calib_open; }
wait_for 30 calib_open || { echo "calibration: the client cannot reach the server even without a policy (cluster network problem)" >&2; exit 2; }
ok "calibration: without a policy the client reaches the server ${CALIB_IP}:8080"
"${KC[@]}" apply -f - >/dev/null <<EOF || { echo "cannot create the calibration policy" >&2; exit 2; }
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: calib-deny-all, namespace: $OTHER_NS}
spec:
  podSelector: {matchLabels: {calib: server}}
  policyTypes: [Ingress]
EOF
if wait_for 60 calib_shut; then
  ok "calibration: NetworkPolicy is ENFORCED (the same client is blocked once a deny-all policy selects the server)"
else
  bad "calibration: a deny-all NetworkPolicy does NOT block the client: this cluster does not enforce NetworkPolicy, every result below would be void"
  summary; exit 1
fi
"${KC[@]}" -n "$OTHER_NS" delete networkpolicy calib-deny-all >/dev/null
wait_for 60 calib_open && ok "calibration: deleting the policy lets the client reach the server again (the block was the policy)" \
  || bad "calibration: the client stays blocked after the policy was deleted"
"${KC[@]}" -n "$OTHER_NS" delete pod calib-server calib-client --now --wait=false >/dev/null 2>&1

# ---- stand-in backends and TURN secrets ------------------------------------------------------------------------------
# TURN-REST secret (type ephemeral + 48 random bytes, as infra/scripts/gen-stunner-auth-secret.sh): from a pipe only
mk_secret() { # <name>
  printf '%s\n' 'apiVersion: v1' 'kind: Secret' 'metadata:' "  name: $1" "  namespace: $NS" 'type: Opaque' \
    'stringData:' '  type: ephemeral' "  secret: \"$(head -c 48 /dev/urandom | base64 -w0)\"" |
    "${KC[@]}" create -f - >/dev/null
}
mk_secret stunner-auth-secret && mk_secret stunner-browser-auth-secret || { echo "cannot create the TURN secrets" >&2; exit 2; }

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

# ---- helpers on the cluster state --------------------------------------------------------------------------------
dp_ready() { [[ "$("${KC[@]}" -n "$NS" get deploy "$1" -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" == 1 ]]; }
gone()     { [[ -z "$("${KC[@]}" get "$@" --ignore-not-found -o name 2>/dev/null)" ]]; }   # <get args>: no such object
op_ip()    { "${KC[@]}" -n "$NS" get pod -l "$OP_SEL" -o jsonpath='{.items[0].status.podIP}' 2>/dev/null; }
# the dataplane pods of a Deployment that are not terminating, newest first (the Deployment selector uses matchExpressions)
dp_pods() {
  local sel
  sel=$("${KC[@]}" -n "$NS" get deploy "$1" -o json | jq -r '.spec.template.metadata.labels | to_entries | map("\(.key)=\(.value)") | join(",")')
  "${KC[@]}" -n "$NS" get pods -l "$sel" -o json |
    jq -r '[.items[] | select(.metadata.deletionTimestamp == null)] | sort_by(.metadata.creationTimestamp) | reverse | .[].metadata.name'
}
# the stunnerd log line that says a dataplane reached the CDS (a URL: host, port, path, node name; no credentials). The
# "New configuration available" lines hold the config and are never printed.
CDS_MSG='connection successfully opened to config discovery server at ws://'
cds_line() { "${KC[@]}" -n "$NS" logs "$1" --tail=-1 2>/dev/null |
  jq -rR --arg p "$CDS_MSG" 'fromjson? | select((.msg // "") | startswith($p)) | .msg' | head -n 1 | sed 's/?.*//'; }
helm_up() { "${HELM[@]}" upgrade --install "$REL" "$CHART" -n "$NS" --set browser.tls.enabled=false "$@" --wait --timeout 5m; }

# ---- 1. install with the policy on, both dataplanes get their config through it ---------------------------------------
echo "== install charts/stunner with the policy on (browser.tls.enabled=false: no Istio)"
helm_up >"$TMP/helm1.log" 2>&1 || { echo "helm install failed:" >&2; tail -20 "$TMP/helm1.log" >&2; exit 2; }
check "NetworkPolicy $POLICY exists and selects the operator pod" \
  test "$("${KC[@]}" -n "$NS" get networkpolicy "$POLICY" -o jsonpath='{.spec.podSelector.matchLabels.control-plane}')" = stunner-gateway-operator-controller-manager
OP_IP=$(op_ip)
[[ -n $OP_IP ]] || { echo "no operator pod IP" >&2; exit 2; }
note "operator pod $OP_IP"
wait_for 240 dp_ready teknoir-turn
wait_for 240 dp_ready teknoir-turn-browser
check "dataplane Deployment teknoir-turn Ready with the policy in place (Ready needs the CDS config)" dp_ready teknoir-turn
check "dataplane Deployment teknoir-turn-browser Ready with the policy in place" dp_ready teknoir-turn-browser
for d in teknoir-turn teknoir-turn-browser; do
  P=$(dp_pods "$d" | head -n 1)
  L=$(cds_line "$P")
  [[ $L == "${CDS_MSG}${OP_IP}:${CDS_PORT}/api/v1/configs/${NS}/${d}" ]] \
    && ok "$d stunnerd log: \"${CDS_MSG}${OP_IP}:${CDS_PORT}/api/v1/configs/${NS}/${d}\"" \
    || bad "$d stunnerd log has no CDS connection to the operator ${OP_IP}:${CDS_PORT} (got: '${L:0:200}')"
done

echo "== roll teknoir-turn with the policy in place: the new pod must get its config"
OLD_POD=$(dp_pods teknoir-turn | head -n 1)
"${KC[@]}" -n "$NS" rollout restart deploy/teknoir-turn >/dev/null || { echo "rollout restart failed" >&2; exit 2; }
check "rollout of teknoir-turn completes (rollout status --timeout=420s)" "${KC[@]}" -n "$NS" rollout status deploy/teknoir-turn --timeout=420s
wait_for 60 dp_ready teknoir-turn
sleep 5   # the operator reconciles the Deployment right after the restart annotation lands
NEW_POD=$(dp_pods teknoir-turn | head -n 1)
if [[ $NEW_POD == "$OLD_POD" ]]; then
  # Finding: the operator owns the Deployment template and reverts the kubectl.kubernetes.io/restartedAt annotation, so
  # `rollout restart` ends in the same ReplicaSet and the same pod. Delete the pod instead: the Deployment makes a new one.
  note "rollout restart left the pod unchanged ($OLD_POD): the operator reverts the restartedAt annotation; deleting the pod instead"
  "${KC[@]}" -n "$NS" delete pod "$OLD_POD" --wait=true --timeout=120s >/dev/null || { echo "cannot delete $OLD_POD" >&2; exit 2; }
  new_pod_ready() { local p; p=$(dp_pods teknoir-turn | head -n 1); [[ -n $p && $p != "$OLD_POD" ]] && "${KC[@]}" -n "$NS" wait --for=condition=Ready "pod/$p" --timeout=5s; }
  wait_for 420 new_pod_ready
  NEW_POD=$(dp_pods teknoir-turn | head -n 1)
fi
if [[ -n $NEW_POD && $NEW_POD != "$OLD_POD" ]]; then ok "teknoir-turn runs a new pod ($NEW_POD, was $OLD_POD)"; else bad "teknoir-turn did not get a new pod ($NEW_POD)"; fi
check "the new teknoir-turn pod is Ready" dp_ready teknoir-turn
L=$(cds_line "$NEW_POD")
[[ $L == "${CDS_MSG}${OP_IP}:${CDS_PORT}/api/v1/configs/${NS}/teknoir-turn" ]] \
  && ok "the new teknoir-turn pod's stunnerd log shows the CDS connection to ${OP_IP}:${CDS_PORT}" \
  || bad "the new teknoir-turn pod's stunnerd log has no CDS connection (got: '${L:0:200}')"
# a new pod's first dial can fail until kube-router has the pod in its policy sets (the reason is the tail of the error, no URL)
FIRST_ERR=$("${KC[@]}" -n "$NS" logs "$NEW_POD" --tail=-1 2>/dev/null |
  jq -rR 'fromjson? | select((.msg // "") | startswith("failed to init CDS watcher")) | .msg' | head -n 1 | sed 's/.*): //')
[[ -z $FIRST_ERR ]] && note "the new pod's first CDS connect succeeded at once" \
  || note "the new pod's first CDS connect failed once and was retried (informational): $FIRST_ERR"

# ---- 2. probe pods ------------------------------------------------------------------------------------------------
echo "== probe pods (TCP connect only)"
RGN=stunner.l7mp.io/related-gateway-namespace
probe() { # <ns> <name> <labels>
  "${KC[@]}" -n "$1" run "$2" --image="$BUSYBOX" --restart=Never --labels="$3" -- sleep 3600 >/dev/null || { echo "cannot create probe $2" >&2; exit 2; }
}
probe "$NS"       p-ok       "app=stunner,${RGN}=${NS}"
probe "$NS"       p-plain    "cdsnp-test=probe"
probe "$NS"       p-app      "app=stunner"
probe "$NS"       p-gwns     "${RGN}=${NS}"
probe "$NS"       p-wrongns  "app=stunner,${RGN}=${OTHER_NS}"
probe "$OTHER_NS" p-other    "app=stunner,${RGN}=${NS}"
for p in p-ok p-plain p-app p-gwns p-wrongns; do "${KC[@]}" -n "$NS" wait --for=condition=Ready "pod/$p" --timeout=180s >/dev/null || { echo "probe $p not Ready" >&2; exit 2; }; done
"${KC[@]}" -n "$OTHER_NS" wait --for=condition=Ready pod/p-other --timeout=180s >/dev/null || { echo "probe p-other not Ready" >&2; exit 2; }
# "ns/pod" of every probe
ALL=("$NS/p-ok" "$NS/p-plain" "$NS/p-app" "$NS/p-gwns" "$NS/p-wrongns" "$OTHER_NS/p-other")
BLOCKED=("$NS/p-plain" "$NS/p-app" "$NS/p-gwns" "$NS/p-wrongns" "$OTHER_NS/p-other")
declare -A DESC=(
  ["$NS/p-ok"]="app=stunner + related-gateway-namespace=$NS, no related-gateway-name"
  ["$NS/p-plain"]="unlabelled pod in $NS"
  ["$NS/p-app"]="pod in $NS labelled only app=stunner"
  ["$NS/p-gwns"]="pod in $NS labelled only related-gateway-namespace=$NS"
  ["$NS/p-wrongns"]="pod in $NS with app=stunner and related-gateway-namespace=$OTHER_NS"
  ["$OTHER_NS/p-other"]="pod in namespace $OTHER_NS with both right labels"
)
r() { reach "${1%%/*}" "${1##*/}" "$OP_IP" "$2"; }   # <ns/pod> <port>
cds_ok()      { r "$1" "$CDS_PORT"; }
health_ok()   { r "$1" "$HEALTH_PORT"; }
# blocked: the connect to CDS fails (refused or timed out) while the same pod reaches the health port right after
cds_blocked() { ! cds_ok "$1" && health_ok "$1"; }

wait_for 60 cds_ok "$NS/p-ok"
cds_ok "$NS/p-ok" && ok "CAN connect to ${OP_IP}:${CDS_PORT}: ${DESC[$NS/p-ok]}" || bad "CANNOT connect to ${OP_IP}:${CDS_PORT}: ${DESC[$NS/p-ok]} (the policy blocks a pod it must admit)"
for p in "${BLOCKED[@]}"; do
  if cds_blocked "$p"; then ok "CANNOT connect to ${OP_IP}:${CDS_PORT}: ${DESC[$p]}"
  elif cds_ok "$p"; then bad "CAN connect to ${OP_IP}:${CDS_PORT}: ${DESC[$p]} (the policy admits a pod it must block)"
  else bad "connect to ${OP_IP}:${CDS_PORT} failed but the pod does not reach ${HEALTH_PORT} either: ${DESC[$p]} (probe broken, not a policy result)"; fi
done
for p in "${ALL[@]}"; do
  health_ok "$p" && ok "reaches ${OP_IP}:${HEALTH_PORT}: ${DESC[$p]}" || bad "does NOT reach ${OP_IP}:${HEALTH_PORT}: ${DESC[$p]}"
done
health_http() { "${KC[@]}" -n "$NS" exec p-plain -- wget -q -T 3 -O /dev/null "http://${OP_IP}:${HEALTH_PORT}/healthz"; }
check "GET /healthz on the operator health port answers 200 for an unlabelled pod" health_http
note "not covered: a hostNetwork pod (or the node) bypasses NetworkPolicy, node-local traffic is accepted by kube-router; documented in templates/cds-networkpolicy.yaml, no privileged pod is created here"

# ---- 3. policy off ------------------------------------------------------------------------------------------------
echo "== upgrade with cdsNetworkPolicy.enabled=false"
helm_up --set cdsNetworkPolicy.enabled=false >"$TMP/helm2.log" 2>&1 || { echo "helm upgrade (policy off) failed:" >&2; tail -20 "$TMP/helm2.log" >&2; exit 2; }
check "NetworkPolicy $POLICY is gone" gone -n "$NS" networkpolicy "$POLICY"
NEW_OP_IP=$(op_ip)
if [[ -n $NEW_OP_IP && $NEW_OP_IP != "$OP_IP" ]]; then note "operator pod IP changed to $NEW_OP_IP: the probes use it from now on"; OP_IP=$NEW_OP_IP; fi
wait_for 120 cds_ok "$NS/p-plain"
for p in "${BLOCKED[@]}"; do
  wait_for 60 cds_ok "$p"
  cds_ok "$p" && ok "policy off: CAN connect to ${OP_IP}:${CDS_PORT}: ${DESC[$p]}" || bad "policy off: still cannot connect to ${OP_IP}:${CDS_PORT}: ${DESC[$p]} (the earlier blocks were not caused by the policy)"
done

summary
[[ $failn -eq 0 ]]
