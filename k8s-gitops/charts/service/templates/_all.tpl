{{- /* An app's templates/all.yaml is just: {{ include "service.all" . }} */ -}}
{{- define "service.all" -}}
{{ include "service.serviceaccount" . }}
---
{{ include "service.deployment" . }}
---
{{ include "service.service" . }}
{{- with include "service.pdb" . | trim }}
---
{{ . }}
{{- end }}
{{- with include "service.httproute" . | trim }}
---
{{ . }}
{{- end }}
{{- end }}
