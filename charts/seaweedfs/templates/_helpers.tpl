{{- define "seaweedfs.labels" -}}
app.kubernetes.io/name: seaweedfs
app.kubernetes.io/part-of: teknoir-storage
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{- define "seaweedfs.selector" -}}
app.kubernetes.io/name: seaweedfs
app.kubernetes.io/component: server
{{- end }}

{{- /*
Upstream's stage-weed init container (chart 0.2.51), verbatim but for the values: it copies the weed binary of the mount
image to the node, so a folder's process does not depend on the pod that started it. publish "true" (the node plugin)
replaces an older staged binary, and the mount service then hands its live folders over to the new one.
*/ -}}
{{- define "seaweedfs.stageWeed" -}}
- name: stage-weed
  image: {{ .image }}
  securityContext: {privileged: true}
  env:
    - name: SOCKET_DIR
      value: /var/lib/seaweedfs-mount
    - name: PUBLISH
      value: {{ .publish | quote }}
  command:
    - /bin/sh
    - -c
    - |
      set -eu
      dir="$SOCKET_DIR/bin"
      mkdir -p "$dir"
      # The node plugin and the mount service pods of a node may run this at
      # the same time; one waits for the other.
      exec 9>"$dir/.lock"
      flock 9
      # Nobody else writes here while the lock is held: a temporary file is
      # left by a run that was killed.
      find "$dir" -maxdepth 1 -name '.*.tmp' ! -type d -exec rm -f {} +
      # A staged weed is complete if its sha256 is the one its name starts.
      if [ "$PUBLISH" != true ] && staged=$(readlink "$dir/weed") && [ -f "$dir/$staged" ] &&
        [ "weed-$(sha256sum "$dir/$staged" | cut -c1-16)" = "$staged" ]; then
        echo "weed mounts on this node start $dir/$staged, staged by the node plugin"
        exit 0
      fi
      tmp="$dir/.weed.tmp"
      sum=$(sha256sum /usr/bin/weed | cut -d' ' -f1)
      weed=weed-$(echo "$sum" | cut -c1-16)
      if ! echo "$sum  $dir/$weed" | sha256sum -c >/dev/null 2>&1; then
        cp /usr/bin/weed "$tmp"
        chmod 0755 "$tmp"
        mv -f "$tmp" "$dir/$weed"
      fi
      prev=$(readlink "$dir/weed" 2>/dev/null || true)
      ln -s "$weed" "$tmp"
      mv -f "$tmp" "$dir/weed"
      for f in "$dir"/weed-*; do
        [ "$f" = "$dir/$weed" ] || [ "$f" = "$dir/$prev" ] || rm -f "$f"
      done
      echo "weed mounts on this node start $dir/$weed"
  volumeMounts:
    - {name: mount-socket, mountPath: /var/lib/seaweedfs-mount}
{{- end }}
