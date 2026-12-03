# stunner

Wrapper chart for the [STUNner](https://github.com/l7mp/stunner) Kubernetes gateway operator 1.2.1 (dependency
`stunner` from https://l7mp.io/stunner, exact version) plus the TURN gateway that WireGuard (ZTNA) tunnels use.
Deployed by `charts/app-of-apps` (Application `stunner`, namespace `stunner-system`, `ServerSideApply`,
`SkipDryRunOnMissingResource`, labels `istio-injection=disabled` through `managedNamespaceMetadata`) on `teknoir-cloud`
only, behind `ztna.enabled`. See `charts/ztna/README.md`.

| Object | Notes |
|---|---|
| Operator Deployment, `Dataplane default` | Images pinned by index digest (`1.2.1@sha256:...`). stunnerd runs non-root with a read-only root file system (the upstream image sets no user; verify on first rollout) |
| `GatewayClass stunner-gatewayclass` | `controllerName: stunner.l7mp.io/gateway-operator`, `parametersRef` -> GatewayConfig |
| `GatewayConfig stunner-gatewayconfig` | realm `stunner.l7mp.io`, `authRef` -> `Secret stunner-system/stunner-auth-secret` (`type: ephemeral`, `secret`). **Not in Git**: `infra/scripts/gen-stunner-auth-secret.sh` |
| `Gateway teknoir-turn` | listener `turn-udp`, protocol `TURN-UDP`, port 3478; annotation `stunner.l7mp.io/disable-health-check-expose: "true"`. The operator creates Deployment `teknoir-turn` (pods `app=stunner`) and a LoadBalancer Service `teknoir-turn` in `stunner-system` (k3s servicelb) |
| `UDPRoute wg-hub` (`stunner.l7mp.io/v1`) | one backend: Service `teknoir-ztna/wg-hub-pods`, `port: 51820`, no `endPort`. Cross-namespace backends need no ReferenceGrant with STUNner's own UDPRoute |

## Browser TURN gateway (`browser.enabled`, default false)

`templates/browser-gateway.yaml`, the cloud WebRTC camera path (`plans/nvr-webrtc-cloud-design.md`): a second STUNner
realm for the browser, with the same wave annotations as `templates/gateway.yaml`. The device gateway `teknoir-turn`, its
GatewayConfig and the `wg-hub` route do not change.

| Object | Notes |
|---|---|
| `GatewayClass stunner-browser-gatewayclass` | same `controllerName`, `parametersRef` -> `GatewayConfig stunner-browser-gatewayconfig` |
| `GatewayConfig stunner-browser-gatewayconfig` | realm `browser.stunner.l7mp.io`, `authRef` -> `Secret stunner-system/stunner-browser-auth-secret`. **Not in Git**: `infra/scripts/gen-stunner-auth-secret.sh --name stunner-browser-auth-secret`; rotate it separately from `stunner-auth-secret` |
| `Gateway teknoir-turn-browser` | listener `turn-udp`, `TURN-UDP`, port 3479; the LoadBalancer and external-traffic-policy annotations of `teknoir-turn` |
| `UDPRoute media-relays` | one backend: Service `teknoir-media/wg-media-relays`, `port: 8189` (charts/ztna `media.enabled`) |

## Browser TURN metrics (`browser.metrics`, default on)

`templates/browser-dataplane.yaml` and `templates/browser-metrics-networkpolicy.yaml`: Prometheus metrics of the browser
TURN server only. A cluster-scoped `Dataplane teknoir-browser` copies `stunner.stunnerGatewayOperator.dataplane.spec`
(one image pin) with `enableMetricsEndpoint: true`, wave "0"; the browser `GatewayConfig` names it in `spec.dataplane`.
The browser stunnerd serves `:8080/metrics` (container port `metrics-port`), scraped by `charts/monitoring`
(`stunnerScrape`, PodMonitor `custom-stunner-browser-monitor`, job `stunner-browser`). The device `Dataplane default`
and `teknoir-turn` render exactly as before (`enableMetricsEndpoint: false`, never restarted). The NetworkPolicy
`stunner-browser-metrics` selects only the `teknoir-turn-browser` pod and admits TCP 8080 from `teknoir-system`, the TURN
listeners (UDP 3479, TCP 3480) from anywhere and the health port TCP 8086. Off: no Dataplane, no NetworkPolicy, and the
browser GatewayConfig stays on `default`, as before.

The hub mints the browser credentials (`charts/ztna` `turn.browser.*`). Tests: `helm unittest charts/stunner` (its
dependencies are vendored; `scripts/ci/helm-unittest.sh` runs it).

The REST auth service is not deployed (the hub mints TURN-REST credentials itself). The Gateway API CRDs are **not** installed by
this chart (`stunner.standardCrds.enabled=false`, `experimentalCrds.enabled=false`): `charts/gateway-api-crds` installs them
once. The experimental channel is not needed: the operator watches the Gateway API v1alpha2 UDPRoute only when its CRD exists.

`helm dependency build` pulls the pinned chart; `Chart.lock` and `charts/*.tgz` are not committed (ArgoCD builds them, like
`charts/cert-manager`).
