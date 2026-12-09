{{- /*
Defaults of every app. A library chart has no values.yaml of its own, so they live here and are merged under the
app's values: an app's values.yaml (and clusters/<cluster>/<app>.yaml) holds only what differs.
*/ -}}
{{- define "service.defaults" -}}
replicas: 2
port: 8080                  # the port the container listens on
healthPath: /healthz        # readiness and liveness: HTTP GET on `port`
env: {}                     # plain variables: NAME: value
envFromSecrets: []          # names of Secrets whose keys become variables (ExternalSecret-created later)
volumes: []                 # extra pod volumes, e.g. a ConfigMap of the app's own templates/
volumeMounts: []            # their mounts into the container (the root filesystem stays read-only)
resources:                  # starting point: measure, then adjust. No CPU limit; a memory limit.
  requests:
    cpu: 100m
    memory: 128Mi
  limits:
    memory: 256Mi
pdb:
  enabled: true             # one pod at a time may be evicted (drain); off for 1 replica
  maxUnavailable: 1
route:
  enabled: true
  hostnames: []             # empty = any host name
  paths: []                 # PathPrefix list, e.g. [/api/orders]
  stripPrefix: false        # false: the app gets the full path (/api/orders/1). true: the prefix is cut (/1), for apps
                            # that know nothing about their URL prefix (stock nginx)
  gateway:
    name: apisix
    namespace: apisix
{{- end }}

{{- /* The values the other templates use: defaults, overridden by the app's values; image is required. */ -}}
{{- define "service.values" -}}
{{- $v := mergeOverwrite (fromYaml (include "service.defaults" .)) (deepCopy .Values) -}}
{{- $_ := required "image.repository is required" ($v.image).repository -}}
{{- $_ := required "image.tag is required (set it per cluster in clusters/<cluster>/<app>.yaml)" ($v.image).tag -}}
{{- toYaml $v -}}
{{- end }}
