{{- define "service.httproute" -}}
{{- $v := include "service.values" . | fromYaml -}}
{{- if $v.route.enabled }}
{{- if not $v.route.paths }}{{ fail "route.paths is required when route.enabled (e.g. [/api/orders]); or set route.enabled: false" }}{{ end }}
# The app's own routing: attaches to the shared Gateway (platform: components/apisix-gateway). No change there per app.
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: {{ .Release.Name }}
  namespace: {{ .Release.Namespace }}
  labels:
    {{- include "service.labels" . | nindent 4 }}
spec:
  parentRefs:
    - name: {{ $v.route.gateway.name }}
      namespace: {{ $v.route.gateway.namespace }}
  {{- with $v.route.hostnames }}
  hostnames:
    {{- toYaml . | nindent 4 }}
  {{- end }}
  rules:
    {{- range $v.route.paths }}
    - matches:
        - path:
            type: PathPrefix
            value: {{ . }}
      {{- if $v.route.stripPrefix }}
      filters:
        - type: URLRewrite
          urlRewrite:
            path:
              type: ReplacePrefixMatch
              replacePrefixMatch: /
      {{- end }}
      backendRefs:
        - name: {{ $.Release.Name }}
          port: 80
    {{- end }}
{{- end }}
{{- end }}
