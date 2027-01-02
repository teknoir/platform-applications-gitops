# Demo robots, fleets and release channels

## Release-channel commit pair (`demoGitops`)

`charts/device-controller/values.yaml` defines `demoGitops` (`repo_url`, `stable`, `early`), a single
[teknoir-demo-gitops](https://github.com/teknoir/teknoir-demo-gitops) commit pair shared across
`platformDeviceApplicationSets`, `platformRobotTypes` and `platformRobots`.

- Any application entry whose `repo_url` equals `demoGitops.repo_url` and that omits `revision` receives
  `revision: <stable>` and, only when `early` differs from `stable`, `channels: {early: <early>}`.
- An entry that carries its own literal `revision` (none today; a test refuses one in this repository's shipped values)
  or points at another repository is written as-is.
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
the Robot's labels onto its Device.

No fleet selects on that label. What the hardware is comes from the RobotType: it lists `types/gpu-metrics/prometheus.yaml` and
`types/hw-<class>`, ahead of its own folder: `vision-station-jetson` and `mobile-robot` list
`types/hw-jetson-orin`, `vision-station` lists `types/hw-nvidia-rtx` (then `types/ros-demo`). The folder holds
the GPU exporter and values-only overlays on the vision charts (`nvr`, `triton`, `observatory-pipeline`) with
the image builds for the architecture and the limits for the board.

The vision charts (`mediamtx`, `nvr`, `observatory-pipeline`, `triton`) are installed by the use-case
fleets (`apps/vision`; no RobotType lists `types/vision` any more). Hardware- and
robot-specific overlays carry `teknoir.org/only-with-app: "true"`, so they apply only while a layer installs
the base chart.

## Use-case fleets, priority bands and delegated labels (`userLabels`)

Use-case fleets (`use-humanoid`, `use-kitti`, `use-surveillance`, `use-lab-arm` and `use-camera-comparison` in
`charts/device-controller/values.yaml`) select on `fleet.teknoir.org/use-case` together with the capability
labels their workload requires (for example `capability.teknoir.org/ros: "true"` and
`capability.teknoir.org/nvidia-rtx: "true"` for `use-humanoid`). `use-surveillance` and `use-lab-arm` need only
`capability.teknoir.org/vision: "true"`, so they run on Jetson and RTX robots alike; the one hardware difference
in their camera pipelines, the recording encoder, comes from `types/hw-*` in `teknoir-demo-gitops`. Like the
other demo-repo entries, they omit `revision` and take their commit from `demoGitops`.

Each vision use-case fleet brings the four vision apps itself (`apps/vision`), followed by its own overlay
folder (`fleets/demo-humanoid`, `fleets/demo-kitti`, `fleets/surveillance`, `fleets/lab-arm`) with the
cameras, videos, streams and (where applicable) ROS nodes.

`use-camera-comparison` ("Camera comparison") shows the two lab cameras as live video and nothing else. It lists
`apps/camera-relay` (`nvr` as a relay with an empty camera list) and then `fleets/camera-comparison` (the two
cameras), never `apps/vision`, and selects on the use-case label only: every robot can relay (Raspberry Pi,
Jetson and RTX). The login of these two cameras stands in `teknoir-demo-gitops` as an exception (its README).

- **Order rule (`apps/*` first)**: in every fleet whose selector references `fleet.teknoir.org/use-case`,
  all `apps/*` entries must come before the other entries (`fleets/*`). `apps/vision` sets `instances: []`
  and base streams, so listing it after the use-case overlay folder would remove the cameras.
  `scripts/tests/test_platform_robots.py` enforces this order and checks that every camera use-case fleet
  lists `apps/vision`.
- **No use case, no cameras**: once a robot runs the new `teknoir-demo-gitops` version (where `types/vision`
  holds only marked stubs and camera lists live only in the use-case fleets), a robot without
  `fleet.teknoir.org/use-case` has none of the vision apps, no `vision-metrics` and no cameras (`sensor-unit-01` has no relay) — every hardware and robot
  overlay on those charts carries `teknoir.org/only-with-app: "true"` and is skipped cleanly (on
  `vision-station-01`, `types/ros-demo` keeps `ros-tools` and the discovery server; GPU metrics and dev tools
  stay).
- **Selectors only widen in place**: a condition may be removed from the selector of a shipped fleet, never added
  or changed. Removing one keeps every robot that matched before; adding or changing one can take a fleet, and
  with it the apps, away from a running robot.

Assignment fleets follow two fixed priority bands (above the fleets without a priority):

- **Use-case band (`priority: 200`)**: every DeviceApplicationSet whose selector references `fleet.teknoir.org/use-case`.
- **Station band (`priority: 300`)**: every DeviceApplicationSet whose selector references `fleet.teknoir.org/station`.

A DeviceApplicationSet selector may never name both `fleet.teknoir.org/use-case` and `fleet.teknoir.org/station`,
and may never select on `release.teknoir.org/channel`. `scripts/check-pins.py` checks these rules on every
rendered DeviceApplicationSet (`matchLabels` and `matchExpressions`).

Because staging `platformRobots` are GitOps-managed (`teknoir.org/managed-by: gitops`), the fleet API refuses
UI edits by default. To allow people to switch a robot's use case or release channel from the robot page (or
`PUT <teamspace>/robots/<name>/assignment/use-case` and `PUT <teamspace>/robots/<name>/assignment/channel`) without
fighting ArgoCD, declare `userLabels` on that robot in `charts/device-controller/values.yaml`. All four demo robots
(`mobile-01`, `sensor-unit-01`, `vision-station-01`, `vision-station-02`) delegate `release.teknoir.org/channel` and
`fleet.teknoir.org/use-case`:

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
