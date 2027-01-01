# Demo robots, fleets and release channels

## Release-channel commit pair (`demoGitops`)

`charts/device-controller/values.yaml` defines `demoGitops` (`repo_url`, `stable`, `early`), a single
[teknoir-demo-gitops](https://github.com/teknoir/teknoir-demo-gitops) commit pair shared across
`platformDeviceApplicationSets`, `platformRobotTypes` and `platformRobots`.

- Any application entry whose `repo_url` equals `demoGitops.repo_url` and that omits `revision` receives
  `revision: <stable>` and, only when `early` differs from `stable`, `channels: {early: <early>}`.
- Entries that carry their own literal `revision` (the two mock sets `mock-io` and `mock-telemetry`, pinned at
  `1ea24b5f…`) or point at another repository are written as-is.
- An entry may never set `channels` directly, both commits in `demoGitops` must be 40-character lowercase hex,
  and `templates/platform-robots.yaml` refuses any `release.teknoir.org/channel` label value other than `early`
  or `stable`.
- A push to `teknoir-demo-gitops` alone reaches no device. Run `scripts/check-pins.py --demo-repo <clone>` on
  the render before moving a commit to verify that every referenced path exists with a direct YAML file at both
  commits and to see which paths differ.

Rollout rules for moving the pair (the full round and checks are described in the `teknoir-demo-gitops` README). Moving either commit in `demoGitops` is one changed line in `charts/device-controller/values.yaml`:

1. Move `early` only while **no robot is on early** (wait for the verified release before switching the first robot).
2. Put robots on `early` one at a time — on the robot's page in Backstage (Release channel) or through the fleet API
   `PUT <teamspace>/robots/<name>/assignment/channel` (`{"value": "early", "expected": null}`; back to `stable` with
   `{"value": null, "expected": "early"}`), which sets or clears `release.teknoir.org/channel`.
3. Move `stable` (forward or back) only to a commit that every robot the move changes already runs on `early`.
4. Return the robots to `stable` before the next round.

Undoing a promote is an ordinary round with `early` set to the old commit; never revert once a robot is back on `stable`.

## The class of a robot

The class of a robot is the label `teknoir.org/hw-class` on its Robot in `charts/device-controller/values.yaml`
(`platformRobots`); the values are `jetson-orin`, `nvidia-rtx` and `raspberry-pi`. `device-controller` copies
the Robot's labels onto its Device, and the hardware-class DeviceApplicationSets (`gpu-jetson`, `gpu-nvidia`)
select on that label (`teknoir.org/hw-class: <class>`).

Each hardware-class DeviceApplicationSet sends two applications from `demoGitops`:
- the shared Prometheus file `fleets/gpu-metrics/prometheus.yaml`;
- the folder of its class (`fleets/gpu-jetson` or `fleets/gpu-nvidia`), holding what the hardware dictates:
  the GPU exporter and values-only overlays on the vision charts (`nvr`, `triton`, `observatory-pipeline`) with
  the image builds for the architecture and the limits for the board.

A RobotType says the same about its hardware: it lists `types/gpu-metrics/prometheus.yaml` and
`types/hw-<class>`, ahead of its own folder: `vision-station-jetson` and `mobile-robot` list
`types/hw-jetson-orin`, `vision-station` lists `types/hw-nvidia-rtx` (then `types/ros-demo`). The class fleets
`gpu-jetson` and `gpu-nvidia` still send equal values from the higher layer until they are removed.

The vision charts (`mediamtx`, `nvr`, `observatory-pipeline`, `triton`) are installed by the use-case
fleets (`apps/vision`; no RobotType lists `types/vision` any more). Hardware- and
robot-specific overlays carry `teknoir.org/only-with-app: "true"`, so they apply only while a layer installs
the base chart.

## Use-case fleets, priority bands and delegated labels (`userLabels`)

Use-case fleets (`use-humanoid`, `use-kitti`, `use-surveillance` and `use-lab-arm` in
`charts/device-controller/values.yaml`) select on `fleet.teknoir.org/use-case` together with the capability
labels their workload requires (for example `capability.teknoir.org/ros: "true"` and
`capability.teknoir.org/nvidia-rtx: "true"` for `use-humanoid`, or `capability.teknoir.org/jetson-orin: "true"`
and `capability.teknoir.org/vision: "true"` for `use-surveillance` and `use-lab-arm`). Like the other
demo-repo entries, they omit `revision` and take their commit from `demoGitops`.

Each vision use-case fleet brings the four vision apps itself (`apps/vision`), followed by its own overlay
folder (`fleets/demo-humanoid`, `fleets/demo-kitti`, `fleets/surveillance`, `fleets/lab-arm`) with the
cameras, videos, streams and (where applicable) ROS nodes.

- **Order rule (`apps/*` first)**: in every fleet whose selector references `fleet.teknoir.org/use-case`,
  all `apps/*` entries must come before the other entries (`fleets/*`). `apps/vision` sets `instances: []`
  and base streams, so listing it after the use-case overlay folder would remove the cameras.
  `scripts/tests/test_platform_robots.py` enforces this order and checks that every camera use-case fleet
  lists `apps/vision`.
- **No use case, no cameras**: once a robot runs the new `teknoir-demo-gitops` version (where `types/vision`
  holds only marked stubs and camera lists live only in the use-case fleets), a robot without
  `fleet.teknoir.org/use-case` has none of the four vision apps and no cameras — every hardware and robot
  overlay on those charts carries `teknoir.org/only-with-app: "true"` and is skipped cleanly (on
  `vision-station-01`, `types/ros-demo` keeps `ros-tools` and the discovery server; GPU metrics, dev tools
  and mocks stay).

Assignment fleets follow two fixed priority bands (above class fleets at priority 0):

- **Use-case band (`priority: 200`)**: every DeviceApplicationSet whose selector references `fleet.teknoir.org/use-case`.
- **Station band (`priority: 300`)**: every DeviceApplicationSet whose selector references `fleet.teknoir.org/station`.

A DeviceApplicationSet selector may never name both `fleet.teknoir.org/use-case` and `fleet.teknoir.org/station`,
and may never select on `release.teknoir.org/channel`. `scripts/check-pins.py` checks these rules on every
rendered DeviceApplicationSet (`matchLabels` and `matchExpressions`).

Because staging `platformRobots` are GitOps-managed (`teknoir.org/managed-by: gitops`), the fleet API refuses
UI edits by default. To allow people to switch a robot's use case or release channel from the robot page (or
`PUT <teamspace>/robots/<name>/assignment/use-case` and `PUT <teamspace>/robots/<name>/assignment/channel`) without
fighting ArgoCD, declare `userLabels` on that robot in `charts/device-controller/values.yaml`. All four demo robots
(`mobile-01`, `sensor-unit-01`, `vision-station-01`, `vision-station-02`) delegate `release.teknoir.org/channel`, and
the three vision robots (`mobile-01`, `vision-station-01`, `vision-station-02`) also delegate
`fleet.teknoir.org/use-case` (`sensor-unit-01` delegates only `release.teknoir.org/channel`):

```yaml
platformRobots:
  - name: vision-station-01
    userLabels:
      - fleet.teknoir.org/use-case
      - release.teknoir.org/channel
    labels: {teknoir.org/hw-class: nvidia-rtx, site: karlstad, ring: dev}
```

`templates/platform-robots.yaml` renders `teknoir.org/user-labels: fleet.teknoir.org/use-case,release.teknoir.org/channel`
and fails template rendering if any listed key overlaps with `.labels`, is duplicated, is malformed, or uses a reserved
key/prefix (`teknoir.org`, `kubernetes.io`, `k8s.io`, `hardware`, `teknoir`). Three exact assignment keys may be delegated in
`userLabels` even though their domains are reserved: `fleet.teknoir.org/use-case`, `fleet.teknoir.org/station`,
and `release.teknoir.org/channel`. Any other reserved key — including other `fleet.teknoir.org/*` keys and
`capability.teknoir.org/*` (which come from the robot type and may never be delegated or set in Robot `.labels`) —
still fails rendering. Leave delegated keys out of git `.labels` so ArgoCD's client-side apply preserves the
cluster value across syncs and releases.
