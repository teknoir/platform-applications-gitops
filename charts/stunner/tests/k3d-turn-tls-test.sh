#!/usr/bin/env bash
# Behavioural test of TURN over TLS on 443 (charts/stunner templates/browser-tls.yaml + the TURN-TCP listener of
# templates/browser-gateway.yaml, plans/nvr-webrtc-cloud-design.md "TURN over TLS") on a REAL Istio 1.29.2 ingress and the
# REAL STUNner 1.2.1 operator, on the LOCAL THROWAWAY cluster context k3d-teknoir-dev (any other context is refused).
#
# Path under test: client --TLS, SNI turn-tls.<domain>--> Istio ingress :443 (Gateway istio-system/turn-tls, protocol TLS,
# SIMPLE, wildcard certificate) --VirtualService tcp route--> Service stunner-system/teknoir-turn-browser:3480 (TURN-TCP
# listener of the browser Gateway, mixed-protocol Service next to TURN-UDP 3479) --UDPRoute media-relays--> relay pod :8189.
#
# What it does:
#   1. installs Istio 1.29.2 (istioctl, ingress gateway labelled istio: ingressgateway, ClusterIP) and a self-signed CA +
#      wildcard certificate for *.example.test as Secret example-test-wildcard-tls;
#   2. mimics staging's 443: Gateway teknoir-gateway (HTTPS, example.test and *.example.test, SIMPLE) with a VirtualService
#      www.example.test -> an HTTP echo, an EnvoyFilter on http_connection_manager (a Lua header) standing in for charts/auth's
#      ext_authz, and a PASSTHROUGH server for another domain like delegated-gateway;
#   3. installs charts/stunner (--set domain=example.test) next to stand-in headless Services for wg-hub and the media relays;
#   4. asserts the Gateways, Services, istioctl analyze, istiod/ingress config sync and the ingress filter chains;
#   5. drives the ingress with turn_tls_probe.py (TLS handshake, STUN Binding, Allocate 401, TURN-REST Allocate,
#      CreatePermission) and checks that www.example.test still gets the echo AND the Lua header, and that
#      turn-tls.example.test does not answer HTTP;
#   6. upgrades with browser.tls.enabled=false: Gateway/VirtualService turn-tls gone, the Gateway has only turn-udp, the Service
#      only 3479/UDP, www.example.test still works, teknoir-turn untouched.
# The TURN shared secrets are made from /dev/urandom and travel only through pipes (kubectl create, probe stdin): never printed,
# never in a file or in the argv of a child process.
#
# Repeatable: it refuses to start when Istio (istio-system, *.istio.io CRDs), stunner-system, teknoir-ztna, teknoir-media, a
# STUNner CRD or one of the GatewayClasses already exists, and removes on exit everything it created: the Helm release, Istio
# (istioctl uninstall --purge, its CRDs and the GatewayClasses istiod made), the namespaces, the STUNner CRDs and, only when
# the cluster had none, the Gateway API CRDs of charts/gateway-api-crds.
#
#   charts/stunner/tests/k3d-turn-tls-test.sh
#
# Needs: kubectl, helm, istioctl 1.29.x, jq, openssl, curl, python3; the cluster pulls docker.io/l7mp/*, docker.io/istio/*,
# docker.io/library/busybox and registry.k8s.io/pause.
# shellcheck disable=SC2015  # "test && ok || bad": ok and bad always return 0
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART="$(cd "${HERE}/.." && pwd)"
CRDS_FILE="$(cd "${CHART}/../gateway-api-crds/crds" && pwd)/gateway-api-standard-v1.4.1.yaml"
PROBE="${HERE}/turn_tls_probe.py"
CONTEXT=k3d-teknoir-dev
ISTIO_VERSION=1.29.2
NS=stunner-system
HUB_NS=teknoir-ztna
MEDIA_NS=teknoir-media
ISTIO_NS=istio-system
REL=stunner
DOMAIN=example.test
TLS_HOST="turn-tls.${DOMAIN}"
WWW_HOST="www.${DOMAIN}"
CRED=example-test-wildcard-tls
GC_DEV=stunner-gatewayclass
GC_BROWSER=stunner-browser-gatewayclass
BROWSER_REALM=browser.stunner.l7mp.io
PAUSE=registry.k8s.io/pause:3.10
BUSYBOX=docker.io/library/busybox:1.37
ECHO_BODY="echo-body-7f3a1c"
LUA_HEADER="x-standin-authz"

for t in kubectl helm istioctl jq openssl curl python3; do command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 2; }; done
kubectl config get-contexts -o name | grep -qx "$CONTEXT" || { echo "context $CONTEXT does not exist (k3d cluster create teknoir-dev)" >&2; exit 2; }
KC=(kubectl --context "$CONTEXT")
HELM=(helm --kube-context "$CONTEXT")
IC=(istioctl --context "$CONTEXT")
"${KC[@]}" get ns >/dev/null 2>&1 || { echo "context $CONTEXT is not reachable (k3d cluster start teknoir-dev)" >&2; exit 2; }
[[ "$(istioctl version --remote=false 2>/dev/null | awk '{print $NF}')" == "$ISTIO_VERSION" ]] || { echo "istioctl $ISTIO_VERSION needed (got: $(istioctl version --remote=false 2>&1))" >&2; exit 2; }
if [[ ! -d "$CHART/charts" ]] || ! ls "$CHART"/charts/stunner-*.tgz >/dev/null 2>&1; then
  helm dependency build "$CHART" >/dev/null || { echo "helm dependency build failed" >&2; exit 2; }
fi

leftover=()
for n in "$NS" "$HUB_NS" "$MEDIA_NS" "$ISTIO_NS"; do "${KC[@]}" get ns "$n" >/dev/null 2>&1 && leftover+=("namespace/$n"); done
for g in "$GC_DEV" "$GC_BROWSER"; do "${KC[@]}" get gatewayclass "$g" >/dev/null 2>&1 && leftover+=("gatewayclass/$g"); done
"${KC[@]}" get crd -o name 2>/dev/null | grep -q '\.stunner\.l7mp\.io$' && leftover+=("STUNner CRDs")
"${KC[@]}" get crd -o name 2>/dev/null | grep -q '\.istio\.io$' && leftover+=("Istio CRDs")
if ((${#leftover[@]})); then
  echo "refusing: ${CONTEXT} already has ${leftover[*]} (a leftover of an earlier run, or a real install)" >&2
  exit 2
fi
# GatewayClasses that exist now are not ours to delete (istiod creates istio and istio-remote once the Gateway API CRDs exist)
PRE_GC=$("${KC[@]}" get gatewayclass -o name 2>/dev/null | sort)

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
installed_istio=0
PF_PID=""
cleanup() {
  trap - EXIT
  [[ -n $PF_PID ]] && kill "$PF_PID" >/dev/null 2>&1
  "${HELM[@]}" uninstall "$REL" -n "$NS" --wait --timeout 120s >/dev/null 2>&1 || true
  "${KC[@]}" delete gatewayclass "$GC_DEV" "$GC_BROWSER" --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
  "${KC[@]}" delete dataplanes.stunner.l7mp.io --all --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
  "${KC[@]}" delete ns "$NS" "$HUB_NS" "$MEDIA_NS" --ignore-not-found --timeout=120s >/dev/null 2>&1 || true
  for c in $("${KC[@]}" get crd -o name 2>/dev/null | grep '\.stunner\.l7mp\.io$'); do
    "${KC[@]}" delete "$c" --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
  done
  if [[ $installed_istio == 1 ]]; then
    "${IC[@]}" uninstall --purge -y >/dev/null 2>&1 || true
    "${KC[@]}" delete ns "$ISTIO_NS" --ignore-not-found --timeout=120s >/dev/null 2>&1 || true
    # the refusal above guarantees that every *.istio.io CRD is ours
    for c in $("${KC[@]}" get crd -o name 2>/dev/null | grep '\.istio\.io$'); do
      "${KC[@]}" delete "$c" --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
    done
    for g in $("${KC[@]}" get gatewayclass -o name 2>/dev/null | sort | comm -13 <(printf '%s\n' "$PRE_GC") -); do
      "${KC[@]}" delete "$g" --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
    done
  fi
  [[ $installed_gwapi == 1 ]] && "${KC[@]}" delete -f "$CRDS_FILE" --ignore-not-found --timeout=120s >/dev/null 2>&1
  rm -rf "$TMP"
}
trap cleanup EXIT

# ---- setup: CA and wildcard certificate (a throwaway key in a mktemp dir, removed on exit) ----------------------------
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$TMP/ca.key" -out "$TMP/ca.crt" -days 2 \
  -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" -subj "/CN=example-test-ca" >/dev/null 2>&1 || { echo "cannot create the test CA" >&2; exit 2; }
openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$TMP/tls.key" -out "$TMP/tls.csr" \
  -subj "/CN=*.${DOMAIN}" >/dev/null 2>&1 || { echo "cannot create the wildcard key" >&2; exit 2; }
printf 'subjectAltName=DNS:%s,DNS:*.%s\nbasicConstraints=CA:FALSE\nkeyUsage=digitalSignature\nextendedKeyUsage=serverAuth\n' "$DOMAIN" "$DOMAIN" >"$TMP/ext.cnf"
openssl x509 -req -in "$TMP/tls.csr" -CA "$TMP/ca.crt" -CAkey "$TMP/ca.key" -CAcreateserial -out "$TMP/tls.crt" -days 2 \
  -extfile "$TMP/ext.cnf" >/dev/null 2>&1 || { echo "cannot sign the wildcard certificate" >&2; exit 2; }

if ! "${KC[@]}" get crd gatewayclasses.gateway.networking.k8s.io >/dev/null 2>&1; then
  "${KC[@]}" apply --server-side -f "$CRDS_FILE" >/dev/null || { echo "cannot apply the Gateway API CRDs" >&2; exit 2; }
  installed_gwapi=1
  "${KC[@]}" wait --for=condition=Established crd/gatewayclasses.gateway.networking.k8s.io crd/gateways.gateway.networking.k8s.io --timeout=60s >/dev/null
else
  note "Gateway API CRDs already on $CONTEXT ($("${KC[@]}" get crd gatewayclasses.gateway.networking.k8s.io -o jsonpath='{.metadata.annotations.gateway\.networking\.k8s\.io/bundle-version}')): used, left alone"
fi

# ---- 1. Istio ------------------------------------------------------------------------------------------------------------
echo "== install Istio $ISTIO_VERSION with an ingress gateway (istio: ingressgateway)"
cat >"$TMP/istio.yaml" <<EOF
apiVersion: install.istio.io/v1alpha1
kind: IstioOperator
spec:
  profile: minimal
  components:
    pilot:
      k8s:
        resources: {requests: {cpu: 100m, memory: 256Mi}}
    ingressGateways:
      - name: istio-ingressgateway
        enabled: true
        k8s:
          resources: {requests: {cpu: 50m, memory: 128Mi}}
          # as charts/istio: the pod binds 80 and 443 itself (targetPort 443, not 8443), which is the port number an
          # EnvoyFilter match (portNumber: 443, charts/auth) sees. ClusterIP instead of LoadBalancer: no hostPort on the node.
          service:
            type: ClusterIP
            ports:
              - {name: status-port, port: 15021, protocol: TCP, targetPort: 15021}
              - {name: http2, port: 80, protocol: TCP, targetPort: 80}
              - {name: https, port: 443, protocol: TCP, targetPort: 443}
  values:
    gateways:
      istio-ingressgateway:
        runAsRoot: true   # istioctl refuses targetPort < 1024 otherwise
EOF
installed_istio=1
"${IC[@]}" install -y -f "$TMP/istio.yaml" >"$TMP/istio-install.log" 2>&1 \
  || { echo "istioctl install failed:" >&2; tail -20 "$TMP/istio-install.log" >&2; exit 2; }
"${KC[@]}" -n "$ISTIO_NS" rollout status deploy/istiod deploy/istio-ingressgateway --timeout=300s >/dev/null 2>&1 \
  || { echo "Istio did not become Ready" >&2; exit 2; }
"${KC[@]}" -n "$ISTIO_NS" create secret tls "$CRED" --cert="$TMP/tls.crt" --key="$TMP/tls.key" >/dev/null \
  || { echo "cannot create the wildcard Secret" >&2; exit 2; }
ISTIO_REV=$("${KC[@]}" -n "$ISTIO_NS" get deploy istiod -o jsonpath='{.spec.template.spec.containers[0].image}')
note "Istio: $ISTIO_REV"

# ---- 2. staging's 443: HTTPS server for *.example.test, EnvoyFilter on the HCM, a PASSTHROUGH server, an HTTP echo -----------
"${KC[@]}" apply -f - >/dev/null <<EOF || { echo "cannot create the 443 stand-ins" >&2; exit 2; }
apiVersion: v1
kind: Pod
metadata: {name: echo, namespace: $ISTIO_NS, labels: {app: echo}}
spec:
  containers:
    - name: httpd
      image: $BUSYBOX
      command: [sh, -c, "mkdir -p /www && echo $ECHO_BODY > /www/index.html && exec httpd -f -p 8080 -h /www"]
---
apiVersion: v1
kind: Service
metadata: {name: echo, namespace: $ISTIO_NS}
spec:
  selector: {app: echo}
  ports: [{name: http, port: 8080}]
---
apiVersion: networking.istio.io/v1beta1
kind: Gateway
metadata: {name: teknoir-gateway, namespace: $ISTIO_NS}
spec:
  selector: {istio: ingressgateway}
  servers:
    - port: {number: 443, name: https, protocol: HTTPS}
      hosts: ["$DOMAIN", "*.$DOMAIN"]
      tls: {mode: SIMPLE, credentialName: $CRED}
---
apiVersion: networking.istio.io/v1beta1
kind: Gateway
metadata: {name: delegated-gateway, namespace: $ISTIO_NS}
spec:
  selector: {istio: ingressgateway}
  servers:
    - port: {number: 443, name: tls-delegated, protocol: TLS}
      hosts: ["other.test", "*.other.test"]
      tls: {mode: PASSTHROUGH}
---
apiVersion: networking.istio.io/v1beta1
kind: VirtualService
metadata: {name: www, namespace: $ISTIO_NS}
spec:
  hosts: ["$WWW_HOST"]
  gateways: [teknoir-gateway]
  http:
    - route: [{destination: {host: echo.$ISTIO_NS.svc.cluster.local, port: {number: 8080}}}]
---
apiVersion: networking.istio.io/v1beta1
kind: VirtualService
metadata: {name: delegated, namespace: $ISTIO_NS}
spec:
  hosts: ["*.other.test"]
  gateways: [delegated-gateway]
  tls:
    - match: [{port: 443, sniHosts: ["*.other.test"]}]
      route: [{destination: {host: echo.$ISTIO_NS.svc.cluster.local, port: {number: 8080}}}]
---
# Stands in for charts/auth's oauth2-proxy-ext-authz: a filter on http_connection_manager of port 443 only
apiVersion: networking.istio.io/v1alpha3
kind: EnvoyFilter
metadata: {name: standin-ext-authz, namespace: $ISTIO_NS}
spec:
  workloadSelector: {labels: {istio: ingressgateway}}
  configPatches:
    - applyTo: HTTP_FILTER
      match:
        context: GATEWAY
        listener:
          portNumber: 443
          filterChain: {filter: {name: envoy.filters.network.http_connection_manager}}
      patch:
        operation: INSERT_FIRST
        value:
          name: envoy.filters.http.lua
          typed_config:
            "@type": type.googleapis.com/envoy.extensions.filters.http.lua.v3.Lua
            default_source_code:
              inline_string: |
                function envoy_on_response(handle)
                  handle:headers():add("$LUA_HEADER", "applied")
                end
EOF
"${KC[@]}" -n "$ISTIO_NS" wait --for=condition=Ready pod/echo --timeout=120s >/dev/null || { echo "echo pod not Ready" >&2; exit 2; }

# ---- 3. STUNner chart, stand-in backends ----------------------------------------------------------------------------------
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
mk_secret stunner-browser-auth-secret || { echo "cannot create stunner-browser-auth-secret" >&2; exit 2; }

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
gone()      { [[ -z "$("${KC[@]}" get "$@" --ignore-not-found -o name 2>/dev/null)" ]]; }   # <get args>: no such object
dp_selector() { "${KC[@]}" -n "$NS" get deploy "$1" -o json | jq -r '.spec.template.metadata.labels | to_entries | map("\(.key)=\(.value)") | join(",")'; }
dp_status() { "${KC[@]}" -n "$NS" logs "deploy/$1" --tail=-1 2>/dev/null |
  jq -rR 'fromjson? | select((.msg // "") | startswith("New dataplane status")) | .msg' | tail -n 1; }
dp_identity() {
  local sel; sel=$(dp_selector "$1")
  printf 'generation=%s\n' "$("${KC[@]}" -n "$NS" get deploy "$1" -o jsonpath='{.metadata.generation}')"
  "${KC[@]}" -n "$NS" get rs -l "$sel" -o json | jq -r '.items[] | select(.spec.replicas > 0) | "rs=\(.metadata.name)"' | sort
  "${KC[@]}" -n "$NS" get pods -l "$sel" -o json | jq -r '.items[] | "pod=\(.metadata.name) uid=\(.metadata.uid)"' | sort
}
dev_objects() {
  { "${KC[@]}" -n "$NS" get gatewayconfigs.stunner.l7mp.io stunner-gatewayconfig -o json
    "${KC[@]}" -n "$NS" get gateway teknoir-turn -o json
    "${KC[@]}" -n "$NS" get udproutes.stunner.l7mp.io wg-hub -o json
    "${KC[@]}" get gatewayclass "$GC_DEV" -o json; } |
    jq -S '{kind: .kind, name: .metadata.name, generation: .metadata.generation, annotations: (.metadata.annotations // {}), spec: .spec}'
}
dev_svc() { "${KC[@]}" -n "$NS" get svc teknoir-turn -o json | jq -S '.spec | {type, ports, externalTrafficPolicy}'; }
# "<port>/<protocol>" lines of a Service
svc_ports() { "${KC[@]}" -n "$NS" get svc "$1" -o json | jq -r '.spec.ports[] | "\(.port)/\(.protocol)"' | sort | tr '\n' ' '; }
# the status of listener <name> of Gateway <gw> as "Accepted=True Programmed=True"
listener_state() { "${KC[@]}" -n "$NS" get gateway "$1" -o json |
  jq -r --arg l "$2" '.status.listeners[]? | select(.name == $l) | [.conditions[] | select(.type == "Accepted" or .type == "Programmed") | "\(.type)=\(.status)"] | sort | join(" ")'; }

# ---- 4. helm install ------------------------------------------------------------------------------------------------------
echo "== install charts/stunner with domain=$DOMAIN (browser.enabled and browser.tls.enabled on by default)"
"${HELM[@]}" upgrade --install "$REL" "$CHART" -n "$NS" --set domain="$DOMAIN" --wait --timeout 5m >"$TMP/helm1.log" 2>&1 \
  || { echo "helm install failed:" >&2; tail -20 "$TMP/helm1.log" >&2; exit 2; }
wait_for 120 dp_ready teknoir-turn || { echo "dataplane teknoir-turn did not become Ready" >&2; exit 2; }
wait_for 120 dp_ready teknoir-turn-browser || { echo "dataplane teknoir-turn-browser did not become Ready" >&2; exit 2; }
want_browser() { local s; s=$(dp_status teknoir-turn-browser); [[ $s == *'routes=[stunner-system/media-relays]'* && $s == *"endpoints=[${RELAY_IP}:<8189-8189>]"* && $s == *'status=READY'* ]]; }
wait_for 90 want_browser
want_dev() { local s; s=$(dp_status teknoir-turn); [[ $s == *'routes=[stunner-system/wg-hub]'* && $s == *"endpoints=[${HUB_IP}:<51820-51820>]"* && $s == *'status=READY'* ]]; }
wait_for 90 want_dev

BEFORE_ID=$(dp_identity teknoir-turn)
BEFORE_OBJ=$(dev_objects)
BEFORE_SVC=$(dev_svc)
BEFORE_STATUS=$(dp_status teknoir-turn)
[[ -n $BEFORE_ID && -n $BEFORE_OBJ && -n $BEFORE_STATUS ]] || { echo "could not record the teknoir-turn baseline" >&2; exit 2; }

# ---- 5. the Gateways, Services and the Istio configuration ------------------------------------------------------------------
echo "== Gateways, Services and Istio config"
check "Gateway teknoir-turn-browser Programmed=True" test "$(gw_cond teknoir-turn-browser Programmed)" = True
check "Gateway teknoir-turn-browser Accepted=True" test "$(gw_cond teknoir-turn-browser Accepted)" = True
L=$(listener_state teknoir-turn-browser turn-udp)
[[ $L == *"Accepted=True"* ]] && ok "listener turn-udp ($L)" || bad "listener turn-udp: '$L'"
L=$(listener_state teknoir-turn-browser turn-tcp)
[[ $L == *"Accepted=True"* ]] && ok "listener turn-tcp ($L)" || bad "listener turn-tcp: '$L'"
P=$(svc_ports teknoir-turn-browser)
[[ $P == "3479/UDP 3480/TCP " ]] && ok "Service teknoir-turn-browser has 3479/UDP and 3480/TCP" || bad "Service teknoir-turn-browser ports: '$P'"
[[ "$("${KC[@]}" -n "$NS" get svc teknoir-turn-browser -o jsonpath='{.metadata.annotations.stunner\.l7mp\.io/enable-mixed-protocol-lb}')" == true ]] \
  && ok "Service carries stunner.l7mp.io/enable-mixed-protocol-lb=true" || bad "mixed-protocol annotation missing on the Service"
BS=$(dp_status teknoir-turn-browser)
[[ $BS == *'turn-udp'* && $BS == *'turn-tcp'* ]] && ok "browser stunnerd runs both listeners turn-udp and turn-tcp" || bad "browser stunnerd listeners: ${BS:0:500}"
check "Gateway teknoir-turn Programmed=True (device gateway)" test "$(gw_cond teknoir-turn Programmed)" = True
[[ "$(svc_ports teknoir-turn)" == "3478/UDP " ]] && ok "Service teknoir-turn still has 3478/UDP only" || bad "Service teknoir-turn ports: '$(svc_ports teknoir-turn)'"
check "Istio Gateway ${ISTIO_NS}/turn-tls and VirtualService ${NS}/turn-tls exist" \
  bash -c '"$@" -n istio-system get gateways.networking.istio.io turn-tls && "$@" -n stunner-system get virtualservices.networking.istio.io turn-tls' _ "${KC[@]}"

analyze() { # <namespace>: print everything, fail on Error lines
  local out; out=$("${IC[@]}" analyze -n "$1" 2>&1)
  printf '%s\n' "$out" | grep -E '^(Error|Warning|Info)' | sed 's/^/     istioctl analyze -n '"$1"': /'
  ! grep -q '^Error' <<<"$out"
}
analyze "$ISTIO_NS" && ok "istioctl analyze -n $ISTIO_NS: no errors" || bad "istioctl analyze -n $ISTIO_NS: errors"
analyze "$NS" && ok "istioctl analyze -n $NS: no errors" || bad "istioctl analyze -n $NS: errors"

INGRESS_POD=$("${KC[@]}" -n "$ISTIO_NS" get pod -l istio=ingressgateway -o jsonpath='{.items[0].metadata.name}')
synced() { "${IC[@]}" proxy-status 2>/dev/null | grep "^${INGRESS_POD}\\.${ISTIO_NS}" | grep -qv -e STALE -e 'NOT SENT'; }
wait_for 60 synced
check "istioctl proxy-status: the ingress ($INGRESS_POD) is SYNCED (no STALE / NOT SENT)" synced
sleep 5
if "${KC[@]}" -n "$ISTIO_NS" logs deploy/istiod --tail=-1 2>/dev/null | grep -E 'ACK ERROR|NACK' | head -3 | grep .; then
  bad "istiod log has ACK ERROR / rejected config"
else ok "istiod log: no ACK ERROR / rejected"; fi
if "${KC[@]}" -n "$ISTIO_NS" logs "$INGRESS_POD" --tail=-1 2>/dev/null | grep -E 'rejected|NACK|ACK ERROR' | head -3 | grep .; then
  bad "ingress gateway log has rejected config"
else ok "ingress gateway log: no rejected LDS/RDS config"; fi

# the ingress filter chains: an SNI chain for turn-tls with tcp_proxy to the 3480 cluster, and the HTTP chain (with the Lua
# filter) for the wildcard
"${IC[@]}" proxy-config listener "${INGRESS_POD}.${ISTIO_NS}" -o json >"$TMP/listeners.json" 2>/dev/null
chain_tls() { jq -e --arg h "$TLS_HOST" '[.[].filterChains[]? | select((.filterChainMatch.serverNames // []) | index($h)) | .filters[].name]
  | index("envoy.filters.network.tcp_proxy") != null and index("envoy.filters.network.http_connection_manager") == null' "$TMP/listeners.json"; }
chain_cluster() { jq -e --arg h "$TLS_HOST" '[.[].filterChains[]? | select((.filterChainMatch.serverNames // []) | index($h)) | .filters[]
  | select(.name == "envoy.filters.network.tcp_proxy") | .typedConfig.cluster] | index("outbound|3480||teknoir-turn-browser.stunner-system.svc.cluster.local") != null' "$TMP/listeners.json"; }
chain_http() { jq -e --arg h "*.$DOMAIN" '[.[].filterChains[]? | select((.filterChainMatch.serverNames // []) | index($h))
  | .filters[] | select(.name == "envoy.filters.network.http_connection_manager") | .typedConfig.httpFilters[].name] | index("envoy.filters.http.lua") != null' "$TMP/listeners.json"; }
check "ingress listener: SNI chain $TLS_HOST is tcp_proxy only (no http_connection_manager, so no ext_authz/Lua)" chain_tls
check "ingress listener: that chain's tcp_proxy cluster is outbound|3480||teknoir-turn-browser.stunner-system" chain_cluster
check "ingress listener: SNI chain *.$DOMAIN is the HTTP chain and carries the Lua filter" chain_http

# ---- 6. through the ingress ---------------------------------------------------------------------------------------------------
echo "== through the ingress (port-forward to svc/istio-ingressgateway:443, trusting the test CA)"
PF_PORT=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
"${KC[@]}" -n "$ISTIO_NS" port-forward svc/istio-ingressgateway "${PF_PORT}:443" --address 127.0.0.1 >"$TMP/pf.log" 2>&1 &
PF_PID=$!
tls_ready() { openssl s_client -connect "127.0.0.1:${PF_PORT}" -servername "$1" -CAfile "$TMP/ca.crt" -verify_hostname "$1" -verify_return_error </dev/null 2>&1 | grep -q 'Verification: OK'; }
wait_for 60 tls_ready "$TLS_HOST" || { echo "no TLS answer for $TLS_HOST through the port-forward" >&2; cat "$TMP/pf.log" >&2; exit 2; }

probe() { # the secret goes through the pipe into the probe's stdin; nothing secret in argv
  "${KC[@]}" -n "$NS" get secret stunner-browser-auth-secret -o jsonpath='{.data.secret}' | base64 -d | echo_line | python3 -I "$PROBE" \
    --port "$PF_PORT" --sni "$TLS_HOST" --cafile "$TMP/ca.crt" --expect-cert "$TMP/tls.crt" --san "*.$DOMAIN" \
    --realm "$BROWSER_REALM" --peer-ip "$RELAY_IP" --peer-port 8189
}
echo_line() { cat; echo; }   # the probe reads one line
PROBE_OUT=$(probe 2>&1); PROBE_RC=$?
while IFS= read -r l; do
  case $l in
    "ok   "*) ok "${l#ok   }" ;;
    "FAIL "*) bad "${l#FAIL }" ;;
    *) [[ -n $l ]] && note "probe: $l" ;;
  esac
done <<<"$PROBE_OUT"
[[ $PROBE_RC -eq 0 ]] || { bad "probe exited $PROBE_RC"; }
[[ $PROBE_OUT == *"TURN Allocate with TURN-REST credentials: success"* ]] || note "probe output: $(printf '%s' "$PROBE_OUT" | tail -3 | tr '\n' '|')"

curl_https() { # <host> [extra curl args]: body, then the HTTP status and the Lua header on separate lines
  local h=$1; shift
  rm -f "$TMP/body" "$TMP/hdr"
  curl -sS --max-time 10 --cacert "$TMP/ca.crt" --resolve "${h}:${PF_PORT}:127.0.0.1" -D "$TMP/hdr" -o "$TMP/body" -w '%{http_code}' "$@" "https://${h}:${PF_PORT}/"
}
echo "== regression on the same 443"
CODE=$(curl_https "$WWW_HOST" 2>"$TMP/curl.err")
[[ $CODE == 200 && "$(cat "$TMP/body")" == "$ECHO_BODY" ]] && ok "https://$WWW_HOST (SNI $WWW_HOST) returns 200 and the echo body" || bad "https://$WWW_HOST: code '$CODE' body '$(head -c 80 "$TMP/body" 2>/dev/null)' $(cat "$TMP/curl.err")"
grep -qi "^${LUA_HEADER}: applied" "$TMP/hdr" && ok "https://$WWW_HOST carries the Lua header (the HCM EnvoyFilter still applies to the wildcard name)" || bad "https://$WWW_HOST lacks the Lua header $LUA_HEADER"
CODE=$(curl_https "$TLS_HOST" 2>"$TMP/curl.err"); RC=$?
[[ $CODE != 2* && $CODE != 3* && $CODE != 4* && $CODE != 5* && "$(cat "$TMP/body" 2>/dev/null)" != *"$ECHO_BODY"* ]] \
  && ok "https://$TLS_HOST does not return HTTP (curl exit $RC, status '$CODE'): the TCP route took the connection" || bad "https://$TLS_HOST answered HTTP: status '$CODE'"
OTHER=$(openssl s_client -connect "127.0.0.1:${PF_PORT}" -servername foo.other.test </dev/null 2>&1)
[[ $OTHER != *"example.test"* ]] && ok "SNI foo.other.test (PASSTHROUGH server) is not served the wildcard certificate" || bad "SNI foo.other.test got the example.test certificate"
check "the HTTPS chain of the apex $DOMAIN still serves the wildcard certificate" tls_ready "$DOMAIN"

# ---- 7. browser.tls.enabled=false ---------------------------------------------------------------------------------------------
echo "== upgrade with browser.tls.enabled=false"
"${HELM[@]}" upgrade "$REL" "$CHART" -n "$NS" --set domain="$DOMAIN" --set browser.tls.enabled=false --wait --timeout 5m >"$TMP/helm2.log" 2>&1 \
  || { echo "helm upgrade (tls off) failed:" >&2; tail -20 "$TMP/helm2.log" >&2; exit 2; }
tls_gone() { gone -n "$ISTIO_NS" gateways.networking.istio.io turn-tls && gone -n "$NS" virtualservices.networking.istio.io turn-tls; }
wait_for 60 tls_gone
check "Istio Gateway turn-tls and VirtualService turn-tls are gone" tls_gone
only_udp() { [[ "$("${KC[@]}" -n "$NS" get gateway teknoir-turn-browser -o json | jq -r '[.spec.listeners[].name] | join(",")')" == turn-udp ]]; }
check "Gateway teknoir-turn-browser has only the listener turn-udp" only_udp
svc_udp() { [[ "$(svc_ports teknoir-turn-browser)" == "3479/UDP " ]]; }
wait_for 60 svc_udp
check "Service teknoir-turn-browser has only 3479/UDP" svc_udp
check "Gateway teknoir-turn-browser still Programmed=True" test "$(gw_cond teknoir-turn-browser Programmed)" = True
wait_for 60 dp_ready teknoir-turn-browser
check "browser dataplane still Ready" dp_ready teknoir-turn-browser
sleep 5
CODE=$(curl_https "$WWW_HOST" 2>"$TMP/curl.err")
[[ $CODE == 200 && "$(cat "$TMP/body")" == "$ECHO_BODY" ]] && ok "https://$WWW_HOST still returns 200 and the echo body" || bad "https://$WWW_HOST after tls off: code '$CODE' $(cat "$TMP/curl.err")"
grep -qi "^${LUA_HEADER}: applied" "$TMP/hdr" && ok "https://$WWW_HOST still carries the Lua header" || bad "https://$WWW_HOST lost the Lua header"
CODE=$(curl_https "$TLS_HOST" 2>"$TMP/curl.err")
[[ $CODE == 404 ]] && ok "https://$TLS_HOST now falls to the wildcard HTTP chain (404: no route), no TCP route" || bad "https://$TLS_HOST after tls off: status '$CODE' $(cat "$TMP/curl.err")"
[[ "$(dp_identity teknoir-turn)" == "$BEFORE_ID" ]] && ok "teknoir-turn dataplane generation, ReplicaSet and pod UIDs unchanged through both upgrades" || bad "teknoir-turn dataplane changed"
[[ "$(dev_objects)" == "$BEFORE_OBJ" ]] && ok "teknoir-turn GatewayConfig, Gateway, UDPRoute and GatewayClass specs byte-identical" || bad "teknoir-turn objects changed"
[[ "$(dev_svc)" == "$BEFORE_SVC" ]] && ok "Service teknoir-turn unchanged" || bad "Service teknoir-turn changed"
[[ "$(dp_status teknoir-turn)" == "$BEFORE_STATUS" ]] && ok "teknoir-turn stunnerd config unchanged" || bad "teknoir-turn stunnerd config changed"

echo
echo "$pass ok, $failn FAIL"
[[ $failn -eq 0 ]]
