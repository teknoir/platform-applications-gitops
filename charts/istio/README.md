# Istio Chart

Deploys the r415 edge: Istio base/istiod, the ingress gateways, and the edge
`Gateway` resources.

## Domains fronted by the r415 edge

r415 is the single public entry point (the UDM Pro forwards `:443`/`:80` here),
so every hostname must be demultiplexed on this cluster's ingress gateway.

| Domain | Gateway | TLS termination | Backend |
| --- | --- | --- | --- |
| `teknoir.cloud`, `*.teknoir.cloud` | `teknoir-gateway` | r415 (`teknoir-cloud-wildcard-tls`) | in-cluster services |
| `delegated.site`, `*.delegated.site`, `test.redbluecorner.se` | `delegated-gateway` | delegated ingress (passthrough) | `192.168.2.204:443` |
| `app-kaas.teknoir.cloud` (KaaS PoC demo app) | `teknoir-gateway` | r415 (`teknoir-cloud-wildcard-tls`) | stakater-anders `192.168.2.19:80` (HTTP) |
| `sco-kaas.teknoir.cloud`, `auth-kaas.teknoir.cloud` (KaaS PoC) | `teknoir-gateway` | r415 (`teknoir-cloud-wildcard-tls`) | stakater-anders `192.168.2.19:8080` (HTTP) |
| `api-kaas.teknoir.cloud` (KaaS PoC tenant API) | `kaas-gateway` | Kamaji tenant API (passthrough) | stakater-anders `192.168.2.19:443` |

All 443 servers share the `istio: ingressgateway` workload and Istio selects the
server by SNI, so the `Gateway` resources coexist. An exact SNI
(`api-kaas.teknoir.cloud`) wins over the `*.teknoir.cloud` wildcard, so the
tenant API reaches its backend untouched while every other `teknoir.cloud` name
terminates here.

## delegated.site

`delegated.backend.*` in `values.yaml` sets the external endpoint, SNI and
verification. Default `tls.mode: PASSTHROUGH`: the delegated ingress holds and
renews its own certificate, so nothing is copied here.

`tls.mode: SIMPLE` restores the old setup: r415 terminates with
`delegated-site-wildcard-tls` and re-encrypts. r415 has no DNS-01 credentials
for `delegated.site` (the Loopia webhook lives on the delegated cluster), so that
secret is **copied out-of-band** and is **not** managed by this chart:

```sh
infra/scripts/copy-delegated-cert-secret.sh
```

Set `delegated.enabled: false` to drop the delegated Gateway and routing
resources. A copied secret is left in place.

## KaaS PoC

`kaas.*` in `values.yaml` (`templates/kaas.yaml`). DNS (`*.teknoir.cloud`) and
the certificate need nothing new. Add an HTTP host as a `kaas.http` entry
(name, host, port) plus a matching `charts/auth` `istio.bypassAuth` entry: the
edge login is off for every KaaS host (the demo app is public; sco and auth use
the PoC's own sign-in at `auth-kaas`). The
tenant API keeps its own CA and client-certificate auth; its serving
certificate must list `api-kaas.teknoir.cloud` as a SAN, and an outside
kubeconfig uses `server: https://api-kaas.teknoir.cloud`.

Set `kaas.enabled: false` to drop the KaaS Gateway and routing resources.
