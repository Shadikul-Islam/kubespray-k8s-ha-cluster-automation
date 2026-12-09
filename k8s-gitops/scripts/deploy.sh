#!/usr/bin/env bash
# scripts/deploy.sh diff|deploy CLUSTER COMPONENT   (called by make diff / deploy / deploy-all)
# One Helm release per component: release name = component name, namespace from components.txt.
# Chart: components/<c> (platform) or apps/<c> (app). Values: <chart>/values.yaml, then clusters/<cluster>/<c>.yaml when it exists.
set -euo pipefail
usage="usage: deploy.sh diff|deploy CLUSTER COMPONENT"
MODE=${1:?$usage}; CLUSTER=${2:?$usage}; COMPONENT=${3:?$usage}
cd "$(dirname "$0")/.."

ns="$(awk -v c="$COMPONENT" '$1 == c { print $2 }' components.txt)"
[ -n "$ns" ] || { echo "Unknown component '$COMPONENT'. components.txt lists: $(awk '/^[a-z]/ { print $1 }' components.txt | xargs)" >&2; exit 2; }
chart="components/$COMPONENT"; [ -d "$chart" ] || chart="apps/$COMPONENT"   # platform component or app
args=(--namespace "$ns" -f "$chart/values.yaml")
[ ! -f "clusters/$CLUSTER/$COMPONENT.yaml" ] || args+=(-f "clusters/$CLUSTER/$COMPONENT.yaml")

echo "==> $MODE $COMPONENT (namespace $ns, cluster $CLUSTER)"
# helm dependency build downloads only from repos Helm knows: add each repo URL in Chart.lock that is not known yet
# (repo name derived from the URL, so it never clashes with a name already in use).
while read -r url; do
  helm repo list -o json | grep -qF "\"url\":\"$url\"" \
    || helm repo add "$(sed -E 's#^https?://##; s#[^A-Za-z0-9]+#-#g; s#-$##' <<<"$url")" "$url" >/dev/null
done < <(awk '$1 == "repository:" && $2 ~ /^https?:/ { print $2 }' "$chart/Chart.lock" 2>/dev/null)
helm dependency build "$chart" >/dev/null   # fetches the pinned upstream chart (Chart.lock) into $chart/charts/

case $MODE in
  diff)
    helm diff upgrade "$COMPONENT" "$chart" --install "${args[@]}" ;;
  deploy)
    # An admission webhook of an earlier component (MetalLB's, for metallb-config) serves requests only some time after
    # its pod is Ready, and Helm's --wait does not see that. A server-side dry run goes through the webhooks and changes
    # nothing: retry it until the API server accepts the manifests. Skipped while the namespace does not exist yet.
    if kubectl get namespace "$ns" >/dev/null 2>&1; then
      err="$(mktemp)"; trap 'rm -f "$err"' EXIT
      for try in $(seq 30); do
        # Objects of an API the cluster does not serve yet are left out of the check: their CRDs come with this chart
        # (crds/, installed by Helm just before them), so the dry run would only fail with "no matches for kind".
        # Example: apisix's GatewayProxy, when make secrets has already created the namespace.
        helm template "$COMPONENT" "$chart" "${args[@]}" \
          | awk -v served="$(kubectl api-versions)" '
              function flush() { if (doc != "" && (v == "" || v in ok)) printf "---\n%s", doc; doc = ""; v = "" }
              BEGIN { n = split(served, a, "\n"); for (i = 1; i <= n; i++) ok[a[i]] = 1 }
              /^---/ { flush(); next }
              /^apiVersion:/ { v = $2 }
              { doc = doc $0 "\n" }
              END { flush() }' \
          | kubectl apply --namespace "$ns" --server-side --force-conflicts --field-manager=deploy-check --dry-run=server -f - \
          >/dev/null 2>"$err" && break
        [ "$try" -lt 30 ] || { echo "The API server still rejects $COMPONENT:" >&2; cat "$err" >&2; exit 1; }
        echo "API server does not accept $COMPONENT yet (try $try/30, next in 10s): $(tail -n 1 "$err")"
        sleep 10
      done
    fi
    # --rollback-on-failure is Helm 4's name for --atomic: a failed install is removed, a failed upgrade rolled back.
    # It implies --wait=watcher: Helm returns only when every object is ready.
    helm upgrade --install "$COMPONENT" "$chart" "${args[@]}" --create-namespace --rollback-on-failure --timeout 10m ;;
  *)
    echo "$usage" >&2; exit 2 ;;
esac
