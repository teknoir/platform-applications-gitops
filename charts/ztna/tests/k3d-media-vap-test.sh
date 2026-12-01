#!/usr/bin/env bash
# Behavioural test of the media-relay admission policies of charts/ztna (templates/admission.yaml:
# ztna-workloads, ztna-no-token-mint, ztna-delegate-accounts, ztna-no-exec for teknoir-ztna AND teknoir-media,
# plans/nvr-webrtc-cloud-design.md) on the LOCAL THROWAWAY cluster context k3d-teknoir-dev (any other context is
# refused). It is the staging precondition "the new VAPs must not deny device-controller". vap-test.sh covers the
# policy expressions against a bare apiserver; this one runs the REAL controllers and kubelet of a k3s cluster, so
# what an envtest apiserver cannot show is proven here: the ReplicaSet controller creates the pods of a device-controller
# Deployment in teknoir-media and teknoir-ztna past ztna-workloads, and the kubelet mints the projected
# ServiceAccount token (audience teknoir-ztna-media) of a wgm- account past ztna-no-token-mint.
#
# It renders only templates/admission.yaml (no image is pulled for it), applies it plus the namespaces teknoir-ztna,
# teknoir-media, stunner-system and teknoir-system, and gives the ServiceAccount teknoir-system/device-controller-service-account
# the Roles that device-controller has in teknoir-media (charts/device-controller/templates/rbac.yaml, "-media") and a
# like one in teknoir-ztna. That identity (--as) creates the wgm- ServiceAccounts and the two Deployments; the cluster
# admin (no --as) must be denied, each time by the policy named in the message.
#
# The projected token is never printed: the dialer container checks that its file is non-empty and says so in its log (exec is
# denied in these namespaces, which is part of what is tested).
#
# Repeatable: it refuses to start when one of the four namespaces or a ztna-* policy already exists (a leftover or a
# real install), and removes the policies, bindings and namespaces on exit.
#
#   charts/ztna/tests/k3d-media-vap-test.sh
#
# Needs: kubectl, helm; the cluster pulls docker.io/library/busybox.
# shellcheck disable=SC2015  # "test && ok || bad": ok and bad always return 0
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART="$(cd "${HERE}/.." && pwd)"
CONTEXT=k3d-teknoir-dev
ZNS=teknoir-ztna
MNS=teknoir-media
SNS=stunner-system
TNS=teknoir-system
DC_SA=device-controller-service-account
DC=system:serviceaccount:${TNS}:${DC_SA}
WGM=wgm-0123456789abcdef0123
IMAGE=docker.io/library/busybox:1.37

for t in kubectl helm; do command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 2; }; done
kubectl config get-contexts -o name | grep -qx "$CONTEXT" || { echo "context $CONTEXT does not exist (k3d cluster create teknoir-dev)" >&2; exit 2; }
KC=(kubectl --context "$CONTEXT")
"${KC[@]}" get ns >/dev/null 2>&1 || { echo "context $CONTEXT is not reachable (k3d cluster start teknoir-dev)" >&2; exit 2; }
leftover=()
for n in "$ZNS" "$MNS" "$SNS" "$TNS"; do "${KC[@]}" get ns "$n" >/dev/null 2>&1 && leftover+=("namespace/$n"); done
"${KC[@]}" get validatingadmissionpolicy -o name 2>/dev/null | grep -q '/ztna-' && leftover+=("ztna-* policies")
if ((${#leftover[@]})); then
  echo "refusing: ${CONTEXT} already has ${leftover[*]} (a leftover of an earlier run, or a real install)" >&2
  exit 2
fi

TMP=$(mktemp -d)
pass=0; failn=0
ok()  { printf 'ok   %s\n' "$*"; pass=$((pass+1)); }
bad() { printf 'FAIL %s\n' "$*"; failn=$((failn+1)); }
wait_for() { local t=$1; shift; local i; for ((i = 0; i < t; i++)); do "$@" >/dev/null 2>&1 && return 0; sleep 1; done; return 1; }

cleanup() {
  trap - EXIT
  # policies first: nothing of theirs may get in the way of the namespace teardown
  [[ -s "$TMP/admission.yaml" ]] && "${KC[@]}" delete -f "$TMP/admission.yaml" --ignore-not-found --timeout=60s >/dev/null 2>&1
  "${KC[@]}" delete ns "$ZNS" "$MNS" "$SNS" "$TNS" --ignore-not-found --timeout=120s >/dev/null 2>&1
  rm -rf "$TMP"
}
trap cleanup EXIT

as_admin() { "${KC[@]}" "$@"; }
as_dc()    { "${KC[@]}" --as="$DC" "$@"; }

# denied <description> <policy> -- <command...>: the command must fail and the message must name the policy.
# The output is never printed on success of the command (a token would be in it).
denied() {
  local d=$1 pol=$2; shift 3
  local out rc
  out=$("$@" 2>&1); rc=$?
  if [[ $rc -eq 0 ]]; then bad "$d: was ALLOWED (expected denial by $pol)"
  elif [[ $out == *"'$pol'"* || $out == *"$pol"* ]]; then ok "$d: denied by $pol"
  else bad "$d: failed, but not by $pol: $(printf '%s' "$out" | head -c 300)"; fi
}
# allowed <description> -- <command...>
allowed() {
  local d=$1; shift 2
  local out
  if out=$("$@" 2>&1); then ok "$d"; else bad "$d: $(printf '%s' "$out" | head -c 300)"; fi
}

# ---- setup ------------------------------------------------------------------------------------------------------
for n in "$ZNS" "$MNS" "$SNS" "$TNS"; do "${KC[@]}" create ns "$n" >/dev/null || { echo "cannot create namespace $n" >&2; exit 2; }; done
helm template ztna "$CHART" --namespace "$ZNS" --set hub.image.tag=sha-test -s templates/admission.yaml >"$TMP/admission.yaml" \
  || { echo "helm template failed" >&2; exit 2; }
"${KC[@]}" apply -f "$TMP/admission.yaml" >/dev/null || { echo "cannot apply the admission policies" >&2; exit 2; }

# device-controller's identity and the rights it has in the two namespaces (rbac.yaml "-media" Role; the same shape in teknoir-ztna)
"${KC[@]}" -n "$TNS" create sa "$DC_SA" >/dev/null || { echo "cannot create the device-controller ServiceAccount" >&2; exit 2; }
for n in "$ZNS" "$MNS"; do
  "${KC[@]}" apply -f - >/dev/null <<EOF || { echo "cannot create the Role in $n" >&2; exit 2; }
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: device-controller-media-test, namespace: $n}
rules:
- apiGroups: [""]
  resources: [serviceaccounts, services]
  verbs: [get, list, watch, create, update, patch, delete]
- apiGroups: [apps]
  resources: [deployments]
  verbs: [get, list, watch, create, update, patch, delete]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: device-controller-media-test, namespace: $n}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: device-controller-media-test}
subjects: [{kind: ServiceAccount, name: $DC_SA, namespace: $TNS}]
EOF
done

# The apiserver loads a new policy and binding a moment after the apply: wait until each denies its probe.
probe_workloads() { ! as_admin -n "$MNS" create deployment probe --image="$IMAGE" --dry-run=server -o name; }
probe_delegate()  { ! as_admin -n "$MNS" create sa wgm-probe --dry-run=server -o name; }
probe_token() { ! printf '%s\n' 'apiVersion: v1' 'kind: Secret' 'metadata:' '  name: probe' '  annotations:' '    kubernetes.io/service-account.name: wgm-probe' \
  'type: kubernetes.io/service-account-token' | as_admin -n "$MNS" create --dry-run=server -f -; }
for p in probe_workloads probe_delegate probe_token; do
  wait_for 90 "$p" || { echo "policy probe $p never denied: the policies are not active" >&2; exit 2; }
done
sleep 3

# ---- device-controller creates the device's objects ---------------------------------------------------------------
echo "== device-controller (impersonated) creates the wgm- ServiceAccounts and the two Deployments"
for n in "$ZNS" "$MNS"; do
  allowed "device-controller creates ServiceAccount $WGM in $n" -- as_dc apply -f - < <(cat <<EOF
apiVersion: v1
kind: ServiceAccount
metadata:
  name: $WGM
  namespace: $n
  labels: {app.kubernetes.io/managed-by: device-controller}
  annotations:
    ztna.teknoir.org/namespace: ts-test
    ztna.teknoir.org/device: dev-test
automountServiceAccountToken: false
EOF
)
done

# The dialer (teknoir-ztna): a projected token with audience teknoir-ztna-media, the way device-controller renders it.
# Its log says whether the token file is non-empty; the token itself is never read out.
allowed "device-controller creates the dialer Deployment in $ZNS (projected token, audience teknoir-ztna-media)" -- as_dc apply -f - < <(cat <<EOF
apiVersion: apps/v1
kind: Deployment
metadata: {name: wgm-dialer, namespace: $ZNS, labels: {app.kubernetes.io/managed-by: device-controller}}
spec:
  replicas: 1
  selector: {matchLabels: {app: wgm-dialer}}
  template:
    metadata: {labels: {app: wgm-dialer}}
    spec:
      serviceAccountName: $WGM
      automountServiceAccountToken: false
      terminationGracePeriodSeconds: 0
      containers:
      - name: dialer
        image: $IMAGE
        command: [sh, -c, 'if [ -s /var/run/ztna-media/token ]; then echo TOKEN_NONEMPTY; else echo TOKEN_MISSING; fi; exec sleep 3600']
        volumeMounts: [{name: ztna-media, mountPath: /var/run/ztna-media, readOnly: true}]
      volumes:
      - name: ztna-media
        projected:
          sources:
          - serviceAccountToken: {audience: teknoir-ztna-media, expirationSeconds: 600, path: token}
EOF
)
allowed "device-controller creates the relay Deployment in $MNS (no token mounted)" -- as_dc apply -f - < <(cat <<EOF
apiVersion: apps/v1
kind: Deployment
metadata: {name: wgm-relay, namespace: $MNS, labels: {app.kubernetes.io/managed-by: device-controller}}
spec:
  replicas: 1
  selector: {matchLabels: {app: wgm-relay}}
  template:
    metadata: {labels: {app: wgm-relay}}
    spec:
      serviceAccountName: $WGM
      automountServiceAccountToken: false
      terminationGracePeriodSeconds: 0
      containers:
      - name: relay
        image: $IMAGE
        command: [sleep, "3600"]
EOF
)

pod_running() { [[ "$("${KC[@]}" -n "$1" get pods -l "app=$2" -o jsonpath='{.items[0].status.phase}' 2>/dev/null)" == Running ]]; }
pod_events() { "${KC[@]}" -n "$1" get events --field-selector type=Warning -o custom-columns=REASON:.reason,MSG:.message --no-headers 2>/dev/null | head -n 5 | cut -c1-300 | sed 's/^/     /'; }
if wait_for 180 pod_running "$ZNS" wgm-dialer; then ok "dialer pod Running in $ZNS (ReplicaSet controller past ztna-workloads, kubelet token mint past ztna-no-token-mint)"
else bad "dialer pod not Running in $ZNS"; pod_events "$ZNS"; fi
if wait_for 180 pod_running "$MNS" wgm-relay; then ok "relay pod Running in $MNS (ReplicaSet controller past ztna-workloads)"
else bad "relay pod not Running in $MNS"; pod_events "$MNS"; fi
dialer_log() { "${KC[@]}" -n "$ZNS" logs -l app=wgm-dialer --tail=5 2>/dev/null; }
dialer_done() { dialer_log | grep -q TOKEN_; }
wait_for 30 dialer_done
[[ "$(dialer_log)" == *TOKEN_NONEMPTY* ]] && ok "the projected token file (audience teknoir-ztna-media) exists and is non-empty in the dialer pod" \
  || bad "projected token file missing or empty in the dialer pod: $(dialer_log | head -c 200)"
[[ "$("${KC[@]}" -n "$ZNS" get pods -l app=wgm-dialer -o jsonpath='{.items[0].spec.serviceAccountName}')" == "$WGM" ]] \
  && ok "the dialer pod runs as $WGM" || bad "the dialer pod does not run as $WGM"

# ---- denials ------------------------------------------------------------------------------------------------------
echo "== the cluster admin and exec are denied, each by the named policy"
denied "admin creates a Deployment in $MNS" ztna-workloads -- as_admin -n "$MNS" create deployment admin-made --image="$IMAGE"
denied "admin creates a pod in $MNS" ztna-workloads -- as_admin -n "$MNS" run admin-pod --image="$IMAGE"
denied "admin creates a Deployment in $ZNS" ztna-workloads -- as_admin -n "$ZNS" create deployment admin-made --image="$IMAGE"
denied "admin mints a token for $WGM in $MNS" ztna-no-token-mint -- as_admin -n "$MNS" create token "$WGM"
denied "admin mints a token for $WGM in $ZNS" ztna-no-token-mint -- as_admin -n "$ZNS" create token "$WGM"
denied "admin annotates the device of $WGM" ztna-delegate-accounts -- as_admin -n "$MNS" annotate sa "$WGM" ztna.teknoir.org/device=other-device --overwrite
denied "admin relabels $WGM" ztna-delegate-accounts -- as_admin -n "$ZNS" label sa "$WGM" app.kubernetes.io/managed-by=somebody --overwrite
denied "admin creates a wgm- ServiceAccount" ztna-delegate-accounts -- as_admin -n "$MNS" create sa wgm-aaaaaaaaaaaaaaaaaaaa
denied "admin creates a ServiceAccount bound to a device by annotation" ztna-delegate-accounts -- as_admin -n "$ZNS" apply -f - < <(printf '%s\n' \
  'apiVersion: v1' 'kind: ServiceAccount' 'metadata:' '  name: plain' "  namespace: $ZNS" '  annotations:' '    ztna.teknoir.org/device: dev-test')
denied "admin creates a legacy token Secret for $WGM in $MNS" ztna-no-token-mint -- as_admin -n "$MNS" apply -f - < <(printf '%s\n' \
  'apiVersion: v1' 'kind: Secret' 'metadata:' '  name: legacy-token' "  namespace: $MNS" "  annotations:" "    kubernetes.io/service-account.name: $WGM" \
  'type: kubernetes.io/service-account-token')
RELAY_POD=$("${KC[@]}" -n "$MNS" get pods -l app=wgm-relay -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
DIAL_POD=$("${KC[@]}" -n "$ZNS" get pods -l app=wgm-dialer -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
denied "admin execs into the relay pod in $MNS" ztna-no-exec -- as_admin -n "$MNS" exec "$RELAY_POD" -- true
denied "admin execs into the dialer pod in $ZNS" ztna-no-exec -- as_admin -n "$ZNS" exec "$DIAL_POD" -- true
denied "admin creates a pod in $SNS" ztna-workloads -- as_admin -n "$SNS" run admin-pod --image="$IMAGE"

# ---- device-controller keeps working ------------------------------------------------------------------------------
echo "== device-controller updates its ServiceAccounts and deletes everything again"
allowed "device-controller updates the annotations of $WGM in $MNS" -- as_dc -n "$MNS" annotate sa "$WGM" ztna.teknoir.org/device=dev-test ztna.teknoir.org/services=svc --overwrite
allowed "device-controller updates the annotations of $WGM in $ZNS" -- as_dc -n "$ZNS" annotate sa "$WGM" ztna.teknoir.org/device=dev-test ztna.teknoir.org/services=svc --overwrite
allowed "device-controller updates the relay Deployment in $MNS (a new pod template)" -- as_dc -n "$MNS" patch deployment wgm-relay --type=merge \
  -p '{"spec":{"template":{"metadata":{"annotations":{"rolled":"1"}}}}}'
rolled() { [[ "$("${KC[@]}" -n "$MNS" get deploy wgm-relay -o jsonpath='{.status.updatedReplicas}/{.status.readyReplicas}/{.status.replicas}')" == 1/1/1 ]]; }
wait_for 120 rolled && ok "the rolled relay pod (second ReplicaSet) is Ready in $MNS" || bad "the rolled relay pod did not become Ready in $MNS"
allowed "device-controller deletes the Deployments" -- as_dc delete deployment wgm-dialer -n "$ZNS" --timeout=60s
allowed "device-controller deletes the relay Deployment" -- as_dc delete deployment wgm-relay -n "$MNS" --timeout=60s
for n in "$ZNS" "$MNS"; do allowed "device-controller deletes the ServiceAccount in $n" -- as_dc delete sa "$WGM" -n "$n" --timeout=60s; done
no_pods() { [[ -z "$("${KC[@]}" get pods -n "$1" -o name 2>/dev/null)" ]]; }
for n in "$ZNS" "$MNS"; do wait_for 60 no_pods "$n" && ok "no pods left in $n" || bad "pods left in $n"; done
no_sa() { [[ -z "$("${KC[@]}" -n "$1" get sa "$WGM" --ignore-not-found -o name)" ]]; }
for n in "$ZNS" "$MNS"; do no_sa "$n" && ok "ServiceAccount $WGM gone from $n" || bad "ServiceAccount $WGM left in $n"; done

echo
echo "$pass ok, $failn FAIL"
[[ $failn -eq 0 ]]
