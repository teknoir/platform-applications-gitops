{{/*
Expand the name of the chart.
*/}}
{{- define "device-controller.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Create a default fully qualified app name.
We truncate at 63 chars because some Kubernetes name fields are limited to this (by the DNS naming spec).
If release name contains chart name it will be used as a full name.
*/}}
{{- define "device-controller.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- $name := default .Chart.Name .Values.nameOverride }}
{{- if contains $name .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}
{{- end }}

{{/*
Create chart name and version as used by the chart label.
*/}}
{{- define "device-controller.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Common labels
*/}}
{{- define "device-controller.labels" -}}
helm.sh/chart: {{ include "device-controller.chart" . }}
{{ include "device-controller.selectorLabels" . }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/*
Selector labels
*/}}
{{- define "device-controller.selectorLabels" -}}
app.kubernetes.io/name: {{ include "device-controller.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/*
Create the name of the service account to use
*/}}
{{- define "device-controller.serviceAccountName" -}}
{{- if .Values.serviceAccount.create }}
{{- default (include "device-controller.fullname" .) .Values.serviceAccount.name }}
{{- else }}
{{- default "default" .Values.serviceAccount.name }}
{{- end }}
{{- end }}

{{/*
Retained config republish (R0, plans/teknoirbot/root-in-vm.md): the RETAINED_CONFIG_REPUBLISH value, off,
log or on. An unquoted off or on arrives as a boolean (YAML 1.1), so false (and an absent or empty value)
means off and true means on. Anything else fails the render.
*/}}
{{- define "device-controller.retainedConfigRepublish" -}}
{{- $raw := .Values.retainedConfigRepublish -}}
{{- $v := ternary "" (toString $raw) (kindIs "invalid" $raw) -}}
{{- if or (eq $v "false") (eq $v "") -}}
{{- $v = "off" -}}
{{- else if eq $v "true" -}}
{{- $v = "on" -}}
{{- end -}}
{{- if not (has $v (list "off" "log" "on")) -}}
{{- fail (printf "retainedConfigRepublish must be \"off\", \"log\" or \"on\" (got %q)" $v) -}}
{{- end -}}
{{- $v -}}
{{- end }}

{{/*
Virtual devices: whole-number parsing for the allowance and maxPerDevice values.
Called with a dict: value (the raw value), unit ("" or "Gi"), what (for the error).
Returns the digits as a string; fails the render, naming the field, if malformed.
*/}}
{{- define "device-controller.vdev.whole" -}}
{{- $s := toString .value -}}
{{- if not (regexMatch (printf "^[1-9][0-9]{0,5}%s$" .unit) $s) -}}
{{- fail (printf "virtualDevices: %s must be a whole number%s greater than zero (got %q)" .what (ternary " followed by Gi" "" (eq .unit "Gi")) $s) -}}
{{- end -}}
{{- trimSuffix .unit $s -}}
{{- end }}

{{/*
Virtual devices: the device count of an allowance. Like "whole" but 0 is allowed: an
entry with devices: 0 is the GitOps revoke form (the isolation objects keep rendering,
the allowance admits nothing). Called with a dict: value, what.
*/}}
{{- define "device-controller.vdev.devices" -}}
{{- $s := toString .value -}}
{{- if not (regexMatch "^(0|[1-9][0-9]{0,5})$" $s) -}}
{{- fail (printf "virtualDevices: %s must be a whole number, 0 or greater (0 revokes the allowance) (got %q)" .what $s) -}}
{{- end -}}
{{- $s -}}
{{- end }}

{{/*
Virtual devices: the ResourceQuota hard limits for one allowance. Integer math only
(2.2*S would round wrongly in floating point). Called with a dict: ns, allowance,
overcommit. Renders the YAML map entries of spec.hard.
  requests.cpu = ceil(C*1000/O)+1000m   limits.cpu = C+1
  requests.memory = (M+D)Gi            limits.memory = (M+D+1)Gi
  requests.storage = ceil(2.2*S)Gi+1Gi  (the 1Gi and one PVC: the claim of the teamspace's shared folder)
With devices: 0 (revoked) the VM/VMI/DataVolume counts are 0, so nothing new can be
created; pods, PVCs and Secrets keep the headroom of one device so existing guests can
still restart or reschedule.
*/}}
{{- define "device-controller.vdev.hard" -}}
{{- $w := printf "virtualDevices.allowances.%s" .ns -}}
{{- $d := atoi (include "device-controller.vdev.devices" (dict "value" .allowance.devices "what" (printf "%s.devices" $w))) -}}
{{- $c := atoi (include "device-controller.vdev.whole" (dict "value" .allowance.cpu "unit" "" "what" (printf "%s.cpu" $w))) -}}
{{- $m := atoi (include "device-controller.vdev.whole" (dict "value" .allowance.memory "unit" "Gi" "what" (printf "%s.memory" $w))) -}}
{{- $s := atoi (include "device-controller.vdev.whole" (dict "value" .allowance.disk "unit" "Gi" "what" (printf "%s.disk" $w))) -}}
{{- $o := atoi (include "device-controller.vdev.whole" (dict "value" .overcommit "unit" "" "what" "virtualDevices.cpuOvercommit")) -}}
requests.cpu: {{ printf "%dm" (add (div (add (mul $c 1000) (sub $o 1)) $o) 1000) | quote }}
limits.cpu: {{ add $c 1 | toString | quote }}
{{- $h := max $d 1 }}
requests.memory: {{ printf "%dGi" (add $m $h) | quote }}
limits.memory: {{ printf "%dGi" (add $m $h 1) | quote }}
requests.storage: {{ printf "%dGi" (add (div (add (mul 22 $s) 9) 10) 1) | quote }}
persistentvolumeclaims: {{ add (mul 3 $h) 1 | toString | quote }}
pods: {{ mul 3 $h | toString | quote }}
count/secrets: {{ add (mul 2 $h) 2 | toString | quote }}
count/virtualmachines.kubevirt.io: {{ $d | toString | quote }}
count/virtualmachineinstances.kubevirt.io: {{ $d | toString | quote }}
count/datavolumes.cdi.kubevirt.io: {{ $d | toString | quote }}
services: "0"
services.loadbalancers: "0"
services.nodeports: "0"
requests.nvidia.com/gpu: "0"
{{- end }}

{{/*
Virtual devices: the allowance annotation the controller and Backstage read
(teknoir.org/allowance), compact JSON in a fixed key order from the validated values.
Called with a dict: ns, allowance.
*/}}
{{- define "device-controller.vdev.allowanceJSON" -}}
{{- $w := printf "virtualDevices.allowances.%s" .ns -}}
{{- $d := atoi (include "device-controller.vdev.devices" (dict "value" .allowance.devices "what" (printf "%s.devices" $w))) -}}
{{- $c := atoi (include "device-controller.vdev.whole" (dict "value" .allowance.cpu "unit" "" "what" (printf "%s.cpu" $w))) -}}
{{- $m := atoi (include "device-controller.vdev.whole" (dict "value" .allowance.memory "unit" "Gi" "what" (printf "%s.memory" $w))) -}}
{{- $s := atoi (include "device-controller.vdev.whole" (dict "value" .allowance.disk "unit" "Gi" "what" (printf "%s.disk" $w))) -}}
{{- printf "{\"devices\":%d,\"cpu\":\"%d\",\"memory\":\"%dGi\",\"disk\":\"%dGi\"}" $d $c $m $s -}}
{{- end }}

{{/*
Virtual devices: the VIRTUAL_DEVICES JSON for the controller (no allowances: those live
on the quota annotation). Only included in the ConfigMap when virtualDevices.enabled.
*/}}
{{- define "device-controller.vdev.configJSON" -}}
{{- $v := .Values.virtualDevices -}}
{{- $mp := $v.maxPerDevice | default dict -}}
{{- $o := atoi (include "device-controller.vdev.whole" (dict "value" $v.cpuOvercommit "unit" "" "what" "virtualDevices.cpuOvercommit")) -}}
{{- $c := atoi (include "device-controller.vdev.whole" (dict "value" $mp.cpu "unit" "" "what" "virtualDevices.maxPerDevice.cpu")) -}}
{{- $m := atoi (include "device-controller.vdev.whole" (dict "value" $mp.memory "unit" "Gi" "what" "virtualDevices.maxPerDevice.memory")) -}}
{{- $s := atoi (include "device-controller.vdev.whole" (dict "value" $mp.disk "unit" "Gi" "what" "virtualDevices.maxPerDevice.disk")) -}}
{{- $max := dict "cpu" (printf "%d" $c) "memory" (printf "%dGi" $m) "disk" (printf "%dGi" $s) -}}
{{- $c := dict "enabled" true "osImage" $v.osImage "k3sVersion" $v.k3sVersion "innerCIDRs" $v.innerCIDRs "cpuOvercommit" $o "maxPerDevice" $max "storageClassName" $v.storageClassName "priorityClassName" $v.priorityClassName -}}
{{- with $v.nodeSelector }}{{- $_ := set $c "nodeSelector" . -}}{{- end -}}
{{- with $v.tolerations }}{{- $_ := set $c "tolerations" . -}}{{- end -}}
{{- /* Harbor pull-through cache for new VMs (device-controller vm-registry-mirror): only emitted when
set, and an older controller image ignores the key. */ -}}
{{- with $v.registryMirror }}
{{- $sec := .secret | default dict -}}
{{- if and .host (not (regexMatch "^[a-z0-9]([a-z0-9-]*[a-z0-9])?([.][a-z0-9]([a-z0-9-]*[a-z0-9])?)*(:[0-9]{1,5})?$" .host)) -}}
{{- fail (printf "virtualDevices.registryMirror.host must be a host name such as harbor.teknoir.cloud (no scheme or path), not %q" .host) -}}
{{- end -}}
{{- $_ := set $c "registryMirror" (dict "host" (required "virtualDevices.registryMirror.host is required (the Harbor host, e.g. harbor.teknoir.cloud)" .host) "secret" (dict "namespace" (required "virtualDevices.registryMirror.secret.namespace is required" $sec.namespace) "name" (required "virtualDevices.registryMirror.secret.name is required" $sec.name))) -}}
{{- end -}}
{{- toJson $c -}}
{{- end }}

{{/*
ZTNA: the ZTNA JSON for the controller (key ZTNA of the parameters ConfigMap; the controller's
ZTNAConfig, internal/controller/utils/ztna_config.go). Only included in the ConfigMap when
ztna.enabled. The images are required: the controller refuses an enabled config without them.
*/}}
{{- define "device-controller.ztna.configJSON" -}}
{{- $z := .Values.ztna -}}
{{- $c := dict "enabled" true "hubNamespace" $z.hubNamespace "agentImage" (required "ztna.agentImage is required when ztna.enabled (the wg-agent image, '<tag>@sha256:<digest>')" $z.agentImage) "terminalImage" (required "ztna.terminalImage is required when ztna.enabled (the WireGuard web terminal image)" $z.terminalImage) "allowedPorts" $z.allowedPorts "enrollWindowMinutes" (int $z.enrollWindowMinutes) -}}
{{- if $z.ingressPrincipals }}{{- $_ := set $c "ingressPrincipals" $z.ingressPrincipals -}}{{- end -}}
{{- /* hasKey, not if: an explicit [] must reach the controller (no inspect rule); an absent key means its default */ -}}
{{- if hasKey $z "inspectPrincipals" }}{{- $_ := set $c "inspectPrincipals" $z.inspectPrincipals -}}{{- end -}}
{{- if $z.attestorEnabled }}{{- $_ := set $c "attestorEnabled" true -}}{{- end -}}
{{- /* An empty gatewayImage is the controller's off switch for the web gateway, so it cannot be `required` in
place: fail instead, because an enabled ZTNA without the gateway would silently leave web services without a URL. */ -}}
{{- if not $z.gatewayImage }}{{- fail "ztna.gatewayImage is required when ztna.enabled (the wg-gateway image, '<tag>@sha256:<digest>'; pinned in pins/wg-tunnel.yaml)" -}}{{- end -}}
{{- $_ := set $c "gatewayImage" $z.gatewayImage -}}
{{- if $z.frameAncestors -}}
{{- $hostRE := "^https://([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*)(:([1-9][0-9]{0,4}))?$" -}}
{{- $ipv4RE := "^((25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])\\.){3}(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])$" -}}
{{- range $fa := $z.frameAncestors -}}
{{- if not (regexMatch $hostRE $fa) -}}
{{- fail (printf "ztna.frameAncestors entry %q must be an exact https://host[:port] origin" $fa) -}}
{{- end -}}
{{- $hp := trimPrefix "https://" $fa -}}
{{- $parts := splitList ":" $hp -}}
{{- $host := index $parts 0 -}}
{{- if gt (len $parts) 1 -}}
{{- $port := atoi (index $parts 1) -}}
{{- if or (lt $port 1) (gt $port 65535) -}}
{{- fail (printf "ztna.frameAncestors entry %q has port out of range (1-65535)" $fa) -}}
{{- end -}}
{{- end -}}
{{- if not (regexMatch $ipv4RE $host) -}}
{{- $labels := splitList "." $host -}}
{{- $last := index $labels (sub (len $labels) 1) -}}
{{- if or (gt (len $host) 253) (regexMatch "^[0-9]+$" $last) (regexMatch "^0[xX][0-9A-Fa-f]+$" $last) -}}
{{- fail (printf "ztna.frameAncestors entry %q has an invalid host" $fa) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- $_ := set $c "frameAncestors" $z.frameAncestors -}}
{{- end -}}
{{- if $z.terminalRunAsUser }}{{- $_ := set $c "terminalRunAsUser" (int64 $z.terminalRunAsUser) -}}{{- end -}}
{{- /* Tunneling on by default (device-controller wg-default-on, plans/ssh-tunnel-removal.md): only
emitted when set, so an older controller image never sees the keys. */ -}}
{{- if $z.defaultOn }}{{- $_ := set $c "defaultOn" true -}}{{- end -}}
{{- if $z.deviceKeyWindowMinutes }}{{- $_ := set $c "deviceKeyWindowMinutes" (int $z.deviceKeyWindowMinutes) -}}{{- end -}}
{{- /* Cloud WebRTC camera path (plans/nvr-webrtc-cloud-design.md): only with its own switch, so an older
controller image never sees the key. The relay image is required then: an empty one is the controller's
off switch, and an enabled media config without it would silently create no relays. */ -}}
{{- $m := $z.media | default dict -}}
{{- if $m.enabled -}}
{{- if not $m.relayImage }}{{- fail "ztna.media.relayImage is required when ztna.media.enabled (the mediamtx image, '<tag>@sha256:<digest>', through the registry mirror; scripts/images.yaml mediamtx)" -}}{{- end -}}
{{- $_ := set $c "media" (dict "enabled" true "relayImage" $m.relayImage "relayNamespace" ($m.relayNamespace | default "teknoir-media") "viewerPrincipals" ($m.viewerPrincipals | default list) "metricsPrincipals" ($m.metricsPrincipals | default list)) -}}
{{- end -}}
{{- toJson $c -}}
{{- end }}

{{/*
Desktop: the DESKTOP JSON for the controller (key DESKTOP of the parameters ConfigMap). Only included
in the ConfigMap when desktop.enabled and ztna.enabled. The image is required, as is the agent image
once the agent switch (teknoirbotApi.enabled) is on.
*/}}
{{- define "device-controller.desktop.configJSON" -}}
{{- $d := .Values.desktop -}}
{{- $c := dict "enabled" true "image" (required "desktop.image is required when desktop.enabled (the teknoir-desktop image, '<tag>@sha256:<digest>'; pin it with scripts/pin-image teknoir-desktop ...)" $d.image) "hostGroupID" (int $d.hostGroupID) -}}
{{- /* The TeknoirBot council on a bot's computer: only with the agent switch (teknoirbotApi.enabled, from
app-of-apps teknoirbot.agent.enabled). An agent image is required then: an empty one is the off switch the switch
replaces, and it would silently leave the bot without its council. Then the buildkit and registry images are
required too; councilMemoryLimit is optional (the controller's default is 2Gi, at least 1Gi). */ -}}
{{- $a := $d.agent | default dict -}}
{{- if (.Values.teknoirbotApi).enabled -}}
{{- if not $a.image }}{{- fail "desktop.agent.image is required when teknoirbotApi.enabled (the TeknoirBot council image, '<tag>@sha256:<digest>'; pinned in pins/teknoir-desktop.yaml)" -}}{{- end -}}
{{- $agent := dict "image" $a.image "buildkitImage" (required "desktop.agent.buildkitImage is required when desktop.agent.image is set (moby/buildkit '<tag>@sha256:<digest>'; scripts/pin-image)" $a.buildkitImage) "registryImage" (required "desktop.agent.registryImage is required when desktop.agent.image is set (registry '<tag>@sha256:<digest>'; scripts/pin-image)" $a.registryImage) -}}
{{- if $a.councilMemoryLimit -}}
{{- $_ := set $agent "councilMemoryLimit" $a.councilMemoryLimit -}}
{{- end -}}
{{- if and (hasKey $a "shared") (not (kindIs "invalid" $a.shared)) -}}
{{- if not (kindIs "bool" $a.shared) -}}
{{- fail (printf "desktop.agent.shared must be a boolean, got %T (%v)" $a.shared $a.shared) -}}
{{- end -}}
{{- if $a.shared -}}
{{- $_ := set $agent "shared" true -}}
{{- end -}}
{{- end -}}
{{- $_ := set $c "agent" $agent -}}
{{- end -}}
{{- toJson $c -}}
{{- end }}

{{/*
Resolve application entries of platformDeviceApplicationSets, platformRobotTypes and platformRobots
against demoGitops ({repo_url, stable, early}).
Called with a dict: demoGitops, applications, object (for errors), out (result dict).
Writes the resolved list to .out.applications without mutating inputs:
- an entry that sets channels itself fails the render (naming the object and path);
- an entry whose repo_url equals demoGitops.repo_url and that has no revision gets revision: <stable>
  and, only when early differs from stable, channels: {early: <early>}; both commits must be 40
  lower-case hex (checked only when an entry needs the pair);
- an entry with a revision, or of another repo, is copied as-is.
*/}}
{{- define "device-controller.resolveApplications" -}}
{{- $dg := .demoGitops -}}
{{- $dgRepo := "" -}}
{{- if kindIs "map" $dg -}}
  {{- $dgRepo = toString (get $dg "repo_url" | default "") -}}
{{- end -}}
{{- $obj := .object -}}
{{- $outApps := list -}}
{{- range .applications -}}
  {{- $item := deepCopy . -}}
  {{- if kindIs "map" $item -}}
    {{- $path := toString (get $item "path" | default "<no path>") -}}
    {{- if hasKey $item "channels" -}}
      {{- fail (printf "%s: application %s must not set channels directly (channels come from demoGitops)" $obj $path) -}}
    {{- end -}}
    {{- if and (not (hasKey $item "revision")) (ne $dgRepo "") (eq (toString (get $item "repo_url" | default "")) $dgRepo) -}}
      {{- $stable := get $dg "stable" -}}
      {{- $early := get $dg "early" -}}
      {{- if not (and (kindIs "string" $stable) (regexMatch "^[0-9a-f]{40}$" $stable)) -}}
        {{- fail (printf "%s: application %s needs demoGitops.stable to be a 40-character lowercase hex commit (got %v)" $obj $path $stable) -}}
      {{- end -}}
      {{- if not (and (kindIs "string" $early) (regexMatch "^[0-9a-f]{40}$" $early)) -}}
        {{- fail (printf "%s: application %s needs demoGitops.early to be a 40-character lowercase hex commit (got %v)" $obj $path $early) -}}
      {{- end -}}
      {{- $_ := set $item "revision" $stable -}}
      {{- if ne $early $stable -}}
        {{- $_ := set $item "channels" (dict "early" $early) -}}
      {{- end -}}
    {{- end -}}
  {{- end -}}
  {{- $outApps = append $outApps $item -}}
{{- end -}}
{{- $_ := set .out "applications" $outApps -}}
{{- end }}
