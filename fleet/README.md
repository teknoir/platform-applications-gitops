# Fleet pointers

A fleet pointer is the teknoir-demo-gitops commit that the DeviceApplicationSets (DAS) of one hardware class
send to the robots of that class. It lives in `fleet/<class>.yaml`, one small file per class, so moving a class
to new robot content is one small gitops PR.

## Flow: a class moves to new content

1. A PR to [teknoir-demo-gitops](https://github.com/teknoir/teknoir-demo-gitops) lands and gives commit `F`.
   A push to that repo alone reaches no device: every application item names a commit.
2. A gitops PR sets `revision: F` in `fleet/<class>.yaml`.
3. Kargo promotes and verifies that commit like any other gitops change: the class DAS then send `F`.

## What a class fleet carries

Since the layered layout (teknoir-demo-gitops `e5247641`), a class DAS sends two applications:
- the shared Prometheus file `fleets/gpu-metrics/prometheus.yaml`;
- the folder of its class, for example `fleets/gpu-jetson/`.

That folder holds what the hardware dictates and nothing else:
- the GPU exporter;
- values-only overlays on the vision charts (`nvr`, `triton`, `observatory-pipeline`), with the image builds for the architecture and the limits for the board.

The vision charts themselves come from the robot type (`types/vision`). An overlay needs that base. A robot of the class whose type has no vision charts does not run those overlays: device-controller does not apply them and reports `<item> has no spec.chart or spec.chartContent in any layer` as a problem of the Device.

## Staging a class change through a ring

A move of `fleet/<class>.yaml` reaches every robot of the class at once. To stage it, use the DAS `ring-early` (label `ring: early`, priority 10, so its values win over the class fleet):

1. In `ring-early`, point the paths that change at the new commit `F`.
2. Kargo ships and verifies it. Check the ring's robot (vision-station-02) on its pages and its metrics.
3. Move `fleet/<class>.yaml` to `F`.
4. Point the ring's paths back at its own folder, `fleets/ring-early`.

The ring then holds only what is ahead of the class. `fleets/ring-early` keeps the next candidate builds, so the ring is never empty.

## The class of a robot

The class of a robot is the label `teknoir.org/hw-class` on its Robot in
`charts/device-controller/values.yaml` (`platformRobots`); the values are `jetson-orin`, `nvidia-rtx` and
`raspberry-pi`. device-controller copies the Robot's labels onto its Device, and the class DAS select on that
label (`teknoir.org/hw-class: <class>`).

## Adding a class

1. A new `fleet/<class>.yaml` with `fleets.<class>.revision`.
2. A `valueFiles` line for `../../fleet/<class>.yaml` in the device-controller Application
   (`charts/app-of-apps/templates/controllers.yaml`).
3. A DAS entry with `fleet: <class>` and a selector on `teknoir.org/hw-class: <class>`
   (`charts/device-controller/values.yaml`).

`scripts/check-pins.py` checks the pointers: one class per file, named after the file, and a 40-hex commit.

## Use-case fleets and delegated labels (`userLabels`)

Use-case fleets (such as `use-humanoid` and `use-kitti` in `charts/device-controller/values.yaml`) select on `fleet.teknoir.org/use-case` together with the capability labels their workload requires (for example `capability.teknoir.org/ros: "true"` and `capability.teknoir.org/nvidia-rtx: "true"`). They are not tied to a `fleet/<class>.yaml` pointer; each pins its `teknoir-demo-gitops` revision directly on its `platformDeviceApplicationSets` entry.

Assignment fleets follow two fixed priority bands (above class fleets at 0 and rollout rings such as `ring-early` at 10):

- **Use-case band (`priority: 200`)**: every DeviceApplicationSet whose selector references `fleet.teknoir.org/use-case`.
- **Station band (`priority: 300`)**: every DeviceApplicationSet whose selector references `fleet.teknoir.org/station`.

A DeviceApplicationSet selector may never name both `fleet.teknoir.org/use-case` and `fleet.teknoir.org/station`, and may never select on `release.teknoir.org/channel`. `scripts/check-pins.py` checks these rules on every rendered DeviceApplicationSet (`matchLabels` and `matchExpressions`).

Because staging `platformRobots` are GitOps-managed (`teknoir.org/managed-by: gitops`), the fleet API refuses UI edits by default. To allow people to switch a robot's use case from the robot page (or `PUT .../assignment/use-case`) without fighting ArgoCD, declare `userLabels` on that robot in `charts/device-controller/values.yaml`. For example, `vision-station-01` delegates `fleet.teknoir.org/use-case`:

```yaml
platformRobots:
  - name: vision-station-01
    userLabels: [fleet.teknoir.org/use-case]
    labels: {teknoir.org/hw-class: nvidia-rtx, site: karlstad, ring: dev}
```

`templates/platform-robots.yaml` renders `teknoir.org/user-labels: fleet.teknoir.org/use-case` and fails template rendering if any listed key overlaps with `.labels`, is duplicated, is malformed, or uses a reserved key/prefix (`teknoir.org`, `kubernetes.io`, `k8s.io`, `hardware`, `teknoir`). Three exact assignment keys may be delegated in `userLabels` even though their domains are reserved: `fleet.teknoir.org/use-case`, `fleet.teknoir.org/station`, and `release.teknoir.org/channel`. Any other reserved key — including other `fleet.teknoir.org/*` keys and `capability.teknoir.org/*` (which come from the robot type and may never be delegated or set in Robot `.labels`) — still fails rendering. Leave delegated keys out of git `.labels` so ArgoCD's client-side apply preserves the cluster value across syncs and releases.

## Release-channel commit pair (`demoGitops`)

`charts/device-controller/values.yaml` defines `demoGitops` (`repo_url`, `stable`, `early`), a single `teknoir-demo-gitops` commit pair shared across `platformDeviceApplicationSets`, `platformRobotTypes`, and `platformRobots`. Any application entry whose `repo_url` equals `demoGitops.repo_url` and that omits `revision` receives `revision: <stable>` and, only when `early` differs from `stable`, `channels: {early: <early>}`. Entries that carry their own `revision` (such as the mock sets) or point at another repository are written as-is; an entry may never set `channels` itself, and `templates/platform-robots.yaml` refuses any `release.teknoir.org/channel` label value other than `early` or `stable`.

Rollout rules for moving the pair (the full round and checks are described in the `teknoir-demo-gitops` README):

1. Move `early` only while **no robot is on early** (wait for the verified release before switching the first robot).
2. Switch robots to `early` one at a time via `release.teknoir.org/channel=early`.
3. Move `stable` (forward or back) only to a commit that every robot the move changes already runs on `early`.
4. Return the robots to `stable` before the next round.

The `fleet/<class>.yaml` class pointers above remain in place for now while `vision-station-02`'s entries move onto the pair first; the class pointers and `fleet: <class>` go in the next release once the remaining entries convert to `demoGitops`.
