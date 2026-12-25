# seaweedfs

SeaweedFS and its CSI driver: the object store behind the teamspace shared storage (the `cloudstorage` folder) on staging
and other installs without a cloud object store. Design and test results: workspace `plans/unified-storage/design.md`.

- **Server** (`seaweedfs-0`): master, volume server, filer and S3 gateway in one process. One node, one disk, **one copy of the
  data and no backup**. Data: `/opt/teknoir/seaweedfs` on r415.
- **`seaweedfs-mount`**: runs one `weed mount` process per folder on the node. **`seaweedfs-node`**: the CSI node plugin.
- profile-controller (plugin `SharedStorage`) makes each teamspace's bucket, key and volumes. Nothing here knows teamspaces.

## Security

The NetworkPolicies are the lock. The filer's file API (gRPC 18888, HTTP reads on 8888 inside the namespace) has no
authentication the 4.59 mounts can use (`grpc_require_token` breaks them), so only this namespace may reach anything but S3
8333. **Never run a tenant workload in `teknoir-storage`, and never let one use hostNetwork.**

Checks after a change, from a pod in a teamspace (`seaweedfs.teknoir-storage`): 8333 answers; 8888, 18888, 9333, 19333, 8080,
18080 and 18333 do not connect. With a teamspace's key: other buckets, `CreateBucket`, `PutBucketPolicy` and
`CreateAccessKey` are denied.

The mounts' cache is in memory on purpose: on r415's disk an image pull makes a single sync take seconds, and a mount that
is not there after 10 s is given up ("timeout waiting for mount" in the events of a pod).

## Restarts

| What | Effect |
|---|---|
| `seaweedfs-0` | folders stall 30-60 s, then go on; a bot may see one failed write |
| `seaweedfs-node` pod | none, but it moves the live folders to the `weed` of the current mount image |
| `seaweedfs-mount` pod | every folder of the node fails for 20 to 40 s; **a bot's folder is dead until the bot is suspended and resumed** |

Both DaemonSets are `OnDelete`: a merged image bump does nothing until someone deletes the pods.

## Upgrading

1. Read the release notes and advisories of every version in between (the project releases weekly).
2. Server: bump `server.image`, merge. Then check a workspace's folder.
3. Driver: bump `csi.driverImage` and `csi.mountImage` together, merge. In a quiet moment suspend the bots that use the folder,
   delete the `seaweedfs-mount` pod, then the `seaweedfs-node` pod, check a workspace, resume the bots.
4. `templates/csi.yaml` and the `stageWeed` helper come from upstream chart `seaweedfs-csi-driver` 0.2.51. Compare with the new
   chart's `daemonset*.yaml` and `_helpers.tpl`. Left out on purpose: the controller Deployment (static volumes need no
   provisioner; its ClusterRole reads every Secret), the StorageClass (anyone who can make a claim could make folders) and
   `fsGroupPolicy: File` (the kubelet would re-own every file at each pod start).

## Removing a teamspace's files for good

Turning shared storage off, or deleting the teamspace, keeps the bucket. To delete it (cannot be undone), in `seaweedfs-0`:
`echo "s3.bucket.delete -name <bucket>" | weed shell -master=localhost:9333 -filer=localhost:8888`.
To hand the files to a new teamspace of the same name instead, set the bucket's tag `teknoir.org/profile-uid` to the new
Profile's UID (S3 `PutBucketTagging` with the admin key).

## Turning it off

1. Turn shared storage off in every teamspace (Services, Volumes) and suspend the bots that use it, until each says **Off**.
2. In `charts/app-of-apps/values.yaml`: `profileController.sharedStorage: ""`. The portal then shows no shared storage.
3. `seaweedfs.serverEnabled: false` there. The namespace, the volume and the data stay.

In this order: while a teamspace has a key, profile-controller needs the store to take it back, and reports an error without it.
