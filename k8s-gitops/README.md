# k8s-gitops

Everything that runs inside the Kubernetes clusters, as one Helm chart per component.
The clusters themselves (nodes, Kubernetes, Cilium, API VIP) are built by `../k8s-cluster`. Its runbooks say when to
run what here. For now this folder lives in the same repository as `k8s-cluster/`; it will move to a repository of its
own later, unchanged except for `INFRA_DIR`.

`make` is the only entrypoint (`make help`). It runs Helm from the Ansible VM. Later Argo CD reads the same folders.

## Layout

```text
components.txt                      deploy order, one line per component: <name> <namespace>
components/<name>/                  one Helm wrapper chart per platform component (release name = <name>)
  Chart.yaml                        upstream chart as a pinned dependency, or none for local templates
  Chart.lock                        committed; the fetched charts/*.tgz is git-ignored
  values.yaml                       values for all clusters (only what differs from the upstream defaults)
  templates/                        local templates
charts/service/                     shared library chart for apps: Deployment, Service, ServiceAccount, PDB, HTTPRoute
apps/<app>/                         one folder per app: Chart.yaml (uses charts/service), values.yaml; apps/_template is the skeleton
clusters/<cluster>/<name>.yaml      per-cluster overrides (component or app); no file = no overrides
scripts/deploy.sh                   helm dependency build, then helm diff or helm upgrade --install (called by make)
scripts/ensure-secrets.sh           creates the Secrets of secrets/README.md where missing (called by make secrets)
secrets/README.md                   the Secrets contract: names, keys, who creates them now and later
```

| Component | Namespace | What |
|---|---|---|
| `metallb` | `metallb-system` | MetalLB 0.16.2, L2 mode only; controller and speakers on workers only |
| `metallb-config` | `metallb-system` | `IPAddressPool` `ingress` (`autoAssign: false`) + `L2Advertisement` on workers |
| `apisix` | `apisix` | APISIX 3.21.0 (chart 3.1.0), standalone (no etcd), Service `LoadBalancer` with a fixed IP of the pool `ingress`; bundled ingress controller 2.2.0 (Gateway API) and the Gateway API v1.6.0 CRDs (kept on uninstall) |
| `apisix-gateway` | `apisix` | `GatewayClass` `apisix` + the shared `Gateway` `apisix/apisix` (HTTP :80, routes from all namespaces) |

## Use

Needs, from the infra repo for the same cluster: `make bootstrap` (pinned helm, helm-diff and kubectl in
`k8s-cluster/.cache/bin`) and `make kubeconfig` (`~/.kube/<cluster>.conf`).
`make` uses exactly that kubeconfig and those tools, whatever the shell has set.
`INFRA_DIR` defaults to `../k8s-cluster`; after the move to its own repository, add `INFRA_DIR=<the k8s-cluster folder>`.

```bash
make secrets    CLUSTER=single-cluster                       # create missing Secrets (secrets/README.md); before apisix
make diff       CLUSTER=single-cluster COMPONENT=metallb     # what would change; changes nothing
make deploy     CLUSTER=single-cluster COMPONENT=metallb     # install/upgrade, wait until ready, roll back on failure
make deploy-all CLUSTER=single-cluster                       # every component in components.txt order
make status     CLUSTER=single-cluster                       # releases and their pods
```

A deploy first retries a server-side dry run until the API server accepts the manifests (up to 5 minutes).
This covers webhooks that start after their pod is Ready, such as MetalLB's.
Without it, `metallb-config` right after `metallb` can fail.
Objects of an API that is not served yet (a CRD that the chart itself installs) are left out of that check.

## Rules

- **No secrets in git.** A component that needs one reads a Kubernetes Secret with a fixed name. A script in `scripts/`
  creates that Secret if it is missing (`make secrets`); it is never a file in this repo. See `secrets/README.md`.
- **Everything pinned.** Upstream charts are pinned to an exact version in `Chart.yaml` + `Chart.lock`.
  Helm and kubectl are pinned and sha256-checked by the infra repo.
- **Cluster names = infra inventory names** (`single-cluster`, `ha-cluster`). Values that also live in the inventory
  (such as the MetalLB range = `ingress_lb_range`) carry a comment that points to it. Change both together.
- **Values files hold only what differs from the chart defaults.** Check every key against
  `helm show values <chart> --repo <repo> --version <pinned>`.
- **Never rename** a component, its namespace or a Secret name: Argo CD and External Secrets adopt them by name.

## Add a component

1. `components/<name>/Chart.yaml`: the upstream chart as a dependency at an exact version (or templates of your own).
   Run `helm dependency update components/<name>` and commit `Chart.lock`.
2. `components/<name>/values.yaml`: only what differs from the defaults, with a comment that says why.
3. `clusters/<cluster>/<name>.yaml` only where a cluster differs.
4. Add `<name> <namespace>` to `components.txt` after everything it needs.
5. Check, then deploy on `single-cluster` first:

   ```bash
   yamllint --strict . && shellcheck scripts/*.sh   # both in the infra repo's k8s-cluster/.cache/venv-dev/bin (make lint there)
   helm lint components/<name> -f components/<name>/values.yaml   # add -f clusters/single-cluster/<name>.yaml if it exists
   make diff CLUSTER=single-cluster COMPONENT=<name>
   ```

## Add an app

Platform (`components/`) is the cluster's add-ons. Apps are what the teams ship; every app has the same shape, from the shared
chart `charts/service`: non-root, read-only filesystem, probes, memory limit, spread over nodes, PDB, ClusterIP Service
and its own `HTTPRoute` on the shared Gateway (`apisix/apisix`). Adding an app never touches the platform folders.

1. `cp -r apps/_template apps/<app>`, then in `apps/<app>/Chart.yaml` set `name: <app>`.
2. `apps/<app>/values.yaml`: image repository, port, health path, and the URL path(s) under `route.paths`
   (e.g. `/api/orders`). Only what differs from the defaults in `charts/service/templates/_defaults.tpl`.
   The app gets the full path (`/api/orders/1`). An app that knows nothing about its prefix (stock nginx) needs
   `route.stripPrefix: true`: it then gets `/1`.
3. `clusters/<cluster>/<app>.yaml`: the image **tag** (required) and what differs per cluster, e.g. on `single-cluster`:

   ```yaml
   image:
     tag: "1.4.2"
   replicas: 1
   pdb:
     enabled: false
   ```
4. Secrets the app reads: a Secret with a fixed name in the app's namespace, listed under `envFromSecrets` and in
   `secrets/README.md`. Never in git.
5. `helm dependency update apps/<app>` (commit `Chart.lock`), then add `<app> <namespace>` to `components.txt` (apps at the end).
6. Check and deploy on `single-cluster` first:

   ```bash
   helm lint apps/<app> -f apps/<app>/values.yaml -f clusters/single-cluster/<app>.yaml
   make diff   CLUSTER=single-cluster COMPONENT=<app>
   make deploy CLUSTER=single-cluster COMPONENT=<app>
   curl http://<gateway IP>/<path>
   ```

### Worked example: `apps/nginx` (welcome page at `/api/nginx/v2`)

Do exactly this in VS Code (files) and the terminal (commands). `apps/nginx` is in the repo as the result.

```bash
cd ~/kubespray-k8s-ha-cluster-automation/k8s-gitops
export KUBECONFIG=~/.kube/single-cluster.conf
cp -r apps/_template apps/nginx                                  # 1. copy the skeleton
rm -rf apps/nginx/charts apps/nginx/Chart.lock                   #    (both are generated per app by step 5)
```

2. `apps/nginx/Chart.yaml`: `name: nginx` (the release, Service and HTTPRoute name).
3. `apps/nginx/values.yaml` (same on every cluster):

   ```yaml
   image:
     repository: nginxinc/nginx-unprivileged   # non-root nginx; the stock image runs as root
   port: 8080                                  # the port the container listens on
   healthPath: /                               # must answer 200, or the pod never gets Ready
   route:
     paths:
       - /api/nginx/v2                         # the URL that reaches this app
     stripPrefix: true                         # nginx only knows /, so send it / instead of /api/nginx/v2
   ```
4. `clusters/single-cluster/nginx.yaml` (what differs per cluster; the tag is required). The lab worker is small, so 1 replica:

   ```yaml
   image:
     tag: "1.27-alpine"
   replicas: 1
   pdb:
     enabled: false
   resources:
     requests: {cpu: 10m, memory: 16Mi}
     limits: {memory: 64Mi}
   ```

   `clusters/ha-cluster/nginx.yaml` is only the tag (2 replicas and the PDB are the chart defaults).
5. `helm dependency update apps/nginx`, then the line `nginx web` at the end of `components.txt` (`web` = namespace).
6. Check, deploy, test:

   ```bash
   helm lint apps/nginx -f apps/nginx/values.yaml -f clusters/single-cluster/nginx.yaml
   make diff   CLUSTER=single-cluster COMPONENT=nginx
   make deploy CLUSTER=single-cluster COMPONENT=nginx
   curl -s http://192.168.50.200/api/nginx/v2 | grep title      # <title>Welcome to nginx!</title>
   ```
7. Remove: `helm uninstall nginx -n web && kubectl delete namespace web`, then delete the three files and the `components.txt` line.

Common errors: `image.tag is required` (step 4 file missing or misnamed), `Unknown component` (step 5 line missing),
a pod that never gets Ready (health path not 200, image runs as root, lab out of memory: lower `resources`).

Conventions: one app = one Helm release = one folder, named like its Service; the namespace is per team or product
(`shop`, `billing`), not per environment (a cluster is an environment). Paths are `/api/<service>/...`, unique across apps:
the route of the longest matching path wins, and two apps on one path are a mistake `helm lint` cannot see.
Needs more than a stateless HTTP service (a StatefulSet, a CronJob)? Give that app its own templates next to
`all.yaml`; keep using `charts/service` for the rest.

## Later: Argo CD and External Secrets

- **Argo CD:** one Application per line of `components.txt` (an ApplicationSet over `apps/*` for the apps). Each gets the same name, namespace, chart path, and value
  files (`values.yaml`, then `clusters/<cluster>/<name>.yaml`). Sync waves follow the file order. The Applications
  adopt the existing Helm-installed objects, because names and namespaces do not change. Retries on sync failure
  replace the dry-run wait in `deploy.sh`. Give the Gateway API CRDs (part of `apisix`) no prune,
  so Argo CD never deletes them (Helm's `resource-policy: keep` does that now).
- **External Secrets:** an `ExternalSecret` from OpenBao creates the same Secret names the script creates until then.
  The charts do not change.
