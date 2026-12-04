{{/*
Expand the name of the chart.
*/}}
{{- define "mariadb.name" -}}
{{- include "cloudpirates.name" . -}}
{{- end }}

{{/*
Create a default fully qualified app name.
We truncate at 63 chars because some Kubernetes name fields are limited to this (by the DNS naming spec).
If release name contains chart name it will be used as a full name.
*/}}
{{- define "mariadb.fullname" -}}
{{- include "cloudpirates.fullname" . -}}
{{- end }}

{{/*
Create chart name and version as used by the chart label.
*/}}
{{- define "mariadb.chart" -}}
{{- include "cloudpirates.chart" . -}}
{{- end }}

{{/*
Common labels
*/}}
{{- define "mariadb.labels" -}}
{{- include "cloudpirates.labels" . -}}
{{- end }}

{{/*
Selector labels
*/}}
{{- define "mariadb.selectorLabels" -}}
{{- include "cloudpirates.selectorLabels" . -}}
{{- end }}

{{/*
Return the proper MariaDB image name
*/}}
{{- define "mariadb.image" -}}
{{- include "cloudpirates.image" (dict "image" .Values.image "global" .Values.global) -}}
{{- end }}

{{/*
Return the proper MariaDB exporter image name
*/}}
{{- define "mariadb.metrics.image" -}}
{{- include "cloudpirates.image" (dict "image" .Values.metrics.image "global" .Values.global) -}}
{{- end }}

{{/*
Return the proper Docker Image Registry Secret Names
*/}}
{{- define "mariadb.imagePullSecrets" -}}
{{ include "cloudpirates.images.renderPullSecrets" (dict "images" (list .Values.image) "context" .) }}
{{- end -}}
{{/*
Get the secret name for MariaDB root password
*/}}
{{- define "mariadb.secretName" -}}
{{- if .Values.auth.existingSecret }}
{{- include "cloudpirates.tplvalues.render" (dict "value" .Values.auth.existingSecret "context" .) }}
{{- else }}
{{- include "mariadb.fullname" . }}
{{- end }}
{{- end }}

{{/*
Validate values of MariaDB - Authentication
*/}}
{{- define "mariadb.validateValues.auth" -}}
{{/* No validation needed - empty rootPassword will trigger auto-generation */}}
{{- end }}

{{/*
Return the MariaDB initdb scripts ConfigMap Name
*/}}
{{- define "mariadb.initdbScriptsConfigMap" -}}
{{- if .Values.initdbScriptsConfigMap }}
{{- printf "%s" (tpl .Values.initdbScriptsConfigMap $) -}}
{{- else }}
{{- printf "" }}
{{- end }}
{{- end }}


{{/*
Return the MariaDB ConfigMap Name
*/}}
{{- define "mariadb.configMapName" -}}
{{- if .Values.config.existingConfigMap }}
{{- printf "%s" (tpl .Values.config.existingConfigMap $) -}}
{{- else }}
{{- include "mariadb.fullname" . }}
{{- end }}
{{- end }}

{{/*
Get the secret name for Galera SST authentication
*/}}
{{- define "mariadb.galeraSecretName" -}}
{{- if .Values.galera.sst.existingSecret }}
{{- .Values.galera.sst.existingSecret }}
{{- else }}
{{- printf "%s-galera" (include "mariadb.fullname" .) }}
{{- end }}
{{- end }}

{{/*
Generate Galera cluster address list
*/}}
{{- define "mariadb.galeraClusterAddress" -}}
{{- $fullname := include "mariadb.fullname" . -}}
{{- $replicaCount := int .Values.galera.replicaCount -}}
{{- $namespace := include "cloudpirates.namespace" . -}}
{{- $addresses := list -}}
{{- range $i := until $replicaCount -}}
{{- $addresses = append $addresses (printf "%s-%d.%s-headless.%s.svc.%s:4567" $fullname $i $fullname $namespace $.Values.clusterDomain) -}}
{{- end -}}
{{- join "," $addresses -}}
{{- end }}

{{/*
Space-separated FQDNs of the Galera pods, for the bootstrap election of galera-start.sh
*/}}
{{- define "mariadb.galeraPeers" -}}
{{- $fullname := include "mariadb.fullname" . -}}
{{- $namespace := include "cloudpirates.namespace" . -}}
{{- $peers := list -}}
{{- range $i := until (int .Values.galera.replicaCount) -}}
{{- $peers = append $peers (printf "%s-%d.%s-headless.%s.svc.%s" $fullname $i $fullname $namespace $.Values.clusterDomain) -}}
{{- end -}}
{{- join " " $peers -}}
{{- end }}

{{/*
Generate Galera cluster name with release context
*/}}
{{- define "mariadb.galeraClusterName" -}}
{{- printf "%s-%s" .Release.Name .Values.galera.name -}}
{{- end }}

{{/*
Generate Galera node name with pod name
*/}}
{{- define "mariadb.galeraNodeName" -}}
{{- printf "%s-%s" (include "mariadb.fullname" .) "REPLICA_NUM" -}}
{{- end }}

{{/*
Generate Galera node address
*/}}
{{- define "mariadb.galeraNodeAddress" -}}
{{- printf "%s-%s.%s-headless.%s.svc.%s" (include "mariadb.fullname" .) "REPLICA_NUM" (include "mariadb.fullname" .) (include "cloudpirates.namespace" .) .Values.clusterDomain -}}
{{- end }}

{{/*
Create the name of the service account to use
*/}}
{{- define "mariadb.serviceAccountName" -}}
{{- if .Values.serviceAccount.create }}
{{- default (include "mariadb.fullname" .) .Values.serviceAccount.name }}
{{- else }}
{{- default "default" .Values.serviceAccount.name }}
{{- end }}
{{- end }}

{{/*
Whether the Galera StatefulSet uses the Parallel pod management policy, which also enables the wsrep-aware probes
*/}}
{{- define "mariadb.galeraParallel" -}}
{{- if and .Values.galera.enabled (eq .Values.galera.podManagementPolicy "Parallel") }}true{{ end -}}
{{- end }}

{{/*
Validate the Galera values
*/}}
{{- define "mariadb.validateValues.galera" -}}
{{- if and .Values.galera.enabled (not (has .Values.galera.podManagementPolicy (list "OrderedReady" "Parallel"))) }}
{{- fail (printf "galera.podManagementPolicy must be OrderedReady or Parallel, got %q" (toString .Values.galera.podManagementPolicy)) }}
{{- end }}
{{- if and (include "mariadb.galeraParallel" .) .Values.galera.forceSafeToBootstrap }}
{{- fail "galera.forceSafeToBootstrap would bootstrap every node at once with galera.podManagementPolicy=Parallel: create a .bootstrap file in the datadir of the node to bootstrap instead (see README_GALERA.md)" }}
{{- end }}
{{- end }}

{{/*
Lets the Galera liveness and startup probes pass while the node cannot answer yet but is not stuck: galera-start.sh
waits for its peers before starting mariadbd, or the node receives a state transfer (the mariabackup and rsync SST
scripts create sst_in_progress in the datadir, and mariadbd accepts no connection until the transfer ends)
*/}}
{{- define "mariadb.galeraStartingGuard" -}}
[ -f /tmp/galera-waiting ] || [ -f /var/lib/mysql/sst_in_progress ] ||
{{- end }}

{{/*
Client options of the Galera probes. Only the node that initialised the cluster has the .my-healthcheck.cnf file of
docker-entrypoint.sh (nodes that joined by SST do not), so the probes connect as root: user from galera-probe.cnf,
password from the environment
*/}}
{{- define "mariadb.galeraHealthcheck" -}}
{{- if .Values.auth.enabled }}MYSQL_PWD="$MARIADB_ROOT_PASSWORD" {{ end }}healthcheck.sh --defaults-extra-file=/etc/mysql/galera-probe.cnf{{ with .Values.healthcheckExtraArgs }} {{ . }}{{ end }}
{{- end }}

{{- define "mariadb.galeraClient" -}}
{{- if .Values.auth.enabled }}MYSQL_PWD="$MARIADB_ROOT_PASSWORD" {{ end }}mariadb --defaults-extra-file=/etc/mysql/galera-probe.cnf
{{- end }}
