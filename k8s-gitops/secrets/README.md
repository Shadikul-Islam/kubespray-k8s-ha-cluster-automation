# Secrets contract

Components read Secrets by a fixed name. The values are never in git.
Now `make secrets CLUSTER=<cluster>` (`scripts/ensure-secrets.sh`) creates each missing Secret with random values.
It never overwrites a Secret and never prints a value. Run it before the first deploy of a component that needs one.
Later External Secrets Operator (ESO) creates the same Secrets from OpenBao. The charts do not change.

| Secret | Namespace | Keys | Created now by | Created later by |
|---|---|---|---|---|
| `apisix-admin-credentials` | `apisix` | `admin`, `viewer`: 64 hex characters (32 random bytes) | `make secrets` | ExternalSecret `apisix-admin-credentials` (namespace `apisix`) from OpenBao `kv/k8s/<cluster>/apisix/admin-credentials`, properties `admin`, `viewer` |

Who reads it: the APISIX pods (Admin API keys, read when a pod starts) and the ingress controller (the `admin` key,
through the GatewayProxy `apisix-config`; it picks up a change by itself).
Rotate a key: change it in the Secret, then `kubectl -n apisix rollout restart deployment/apisix`.

No data-encryption keyring Secret: in standalone mode APISIX keeps its configuration in memory and encrypts nothing at
rest (only its etcd Admin API encrypts fields), and chart 3.1.0 has no value to pass a keyring.

## Switch-over to External Secrets (per Secret, per cluster)

1. Copy the current values into OpenBao at the path in the table (same values, so no client loses access).
2. Apply the ExternalSecret with `target.name` = the Secret name, and wait until it reports `SecretSynced`.
3. Check that the Secret's keys and values are unchanged (`kubectl get secret ... -o yaml`; compare the hashes, not on screen).
4. Remove the Secret from `scripts/ensure-secrets.sh` and `make secrets` from the runbooks.
