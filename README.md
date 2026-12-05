# genie-ai-deploy

GitOps deploy configuration for the [genie-ai](https://gitlab.com/international-telecommunications-union/genie-ai) Helm chart. This repo is **pure deploy config** — no application code, no chart source. It drives reconciliation of the chart into target clusters via **Flux** (installed by the **GitLab Agent for Kubernetes** `gitops` module).

Maintained by the ITU team for a handful of internal environments. Not a per-country deployment tool.

## What lives here

```
clusters/<cluster>/           Flux Kustomization + bootstrap (GitRepository, etc.)
overlays/<cluster>/<env>/        HelmRelease + values (public) + secrets/ (SealedSecrets; SOPS pair on valuesFrom venues)
sops/<cluster>.age.pub        per-cluster age public key (private half NEVER committed)
.sops.yaml                    SOPS encryption rules per cluster
.gitlab/agents/<cluster>/     GitLab Agent config
scripts/                      sops-genkey.sh, sops-install-cluster-secret.sh, flux-verify.sh, ci-lint.sh
```

## Topology

- **Per-cluster** (one cluster per environment we maintain): `overlays/<cluster>/`.
- **Per-env** within a cluster: `overlays/<cluster>/<env>/` (dev / staging / prod). Missing envs are intentionally absent.
- **Validation target**: local minikube on the developer's laptop. Two overlays
  exist today: `overlays/jrevillard-laptop/dev/` is the one the live
  laptop cluster reconciles, and `overlays/jrevillard-forge/dev/` targets
  jrevillard's single-node CPU-only k3s (forge). A new cluster starts by
  copying one of these (see "Add a new environment" below). The laptop overlay adds a **mail sink**
  (mailpit) — the chart's realm flags match Compose and a realm that
  verifies addresses needs a mail server, so a validation cluster points
  `data.keycloak.smtp.host` at the sink and reads the message on :8025
  instead of sending it to a real address. A deployment that owns a
  mailbox names its own relay and drops the sink.
- **Reconcile path**: each GitLab Agent watches its own `overlays/<cluster>/**` subtree and installs Flux locally; Flux applies the HelmRelease.

## Quickstart (operator bootstrap on a new cluster)

```bash
# 1. Clone
git clone git@gitlab.com:international-telecommunications-union/genie-ai-deploy.git
cd genie-ai-deploy

# 2. Install Flux FIRST. It creates the flux-system namespace and the
#    Flux CRDs — nothing below can be applied before that.
flux install --namespace=flux-system

# 3. Credentials for the source-controller. The GitRepository reads
#    this repo, the chart GitRepository reads genie-ai; both need a
#    Personal Access Token with read_repository.
kubectl -n flux-system create secret generic flux-git-auth \
  --from-literal=username=oauth2 --from-literal=password=<token>

# 4. Register the GitLab Agent against your cluster (optional). The
#    token is from Project > Infrastructure > Kubernetes clusters >
#    Connect a cluster (Agent tab) in the GitLab UI. Skipping it means
#    the source-controller uses the PAT from step 3 instead.
helm repo add gitlab https://charts.gitlab.io
helm repo update
helm upgrade --install <cluster> gitlab/gitlab-agent \
  --namespace gitlab-agent-<cluster> --create-namespace \
  --set image.tag=v18.5.0 \
  --set config.token=<token-from-gitlab> \
  --set config.kasAddress=grpcs://kas.gitlab.com

# 5. Verify the Flux manifests render (dry-run; nothing applied)
./scripts/flux-verify.sh <cluster>

# 6. Apply the Flux bootstrap. Two Kustomizations, both in the repo:
#    one drives clusters/<cluster> (the GitRepository), the other drives
#    overlays/<cluster>/<env> (the chart source, the HelmRelease and the
#    SealedSecrets).
kubectl apply -f clusters/<cluster>/flux-kustomization.yaml
kubectl apply -k clusters/<cluster>/flux-system/

# 7. Watch
flux get kustomizations -A
flux get helmreleases -A
```

### SOPS (optional, per cluster)

Only needed by a cluster whose secret manager feeds the chart's VALUES
(the `valuesFrom` path). The laptop overlay does not use it: its
secrets are the SealedSecrets under `overlays/<cluster>/<env>/secrets/`,
encrypted against the cluster's sealed-secrets key, and the public
values ride a plain ConfigMap.

```bash
# Generate the SOPS age keypair, replace the .sops.yaml placeholder,
# and auto-encrypt overlays/<cluster>/**/secrets.template.yaml into
# secrets.sops.yaml. Commit secrets.sops.yaml + sops/<cluster>.age.pub.
./scripts/sops-genkey.sh <cluster>
./scripts/sops-install-cluster-secret.sh <cluster> < sops/<cluster>.age
```

### The sealed-secrets key

The SealedSecret manifests in `overlays/<cluster>/<env>/secrets/` are
encrypted against the key the sealed-secrets controller generated on
the cluster. Rebuilding a cluster means restoring that key — the same
Secret, same name, same `tls.crt`/`tls.key` — otherwise every
committed SealedSecret fails with `no key could decrypt secret`. The
controller selects its keys by the
`sealedsecrets.bitnami.com/sealed-secrets-key=active` LABEL, so a
restored key without that label is invisible to it. The full procedure
is in the chart repo:
`docs/charts/laptop-cluster-bootstrap.md`.

The `kasAddress` value depends on your Cloudflare setup. If `kas.gitlab.com` is behind Cloudflare proxy and the WAF blocks gRPC/WebSocket upgrades, either:
- Set the Cloudflare DNS record for `kas` to **DNS only** (no proxy), or
- Add `kas.gitlab.com` to the Bypass List in Cloudflare WAF settings.

The chart default (`grpcs://kas.gitlab.com`) is for GitLab SaaS, not self-hosted — always override.

## Add a new environment to an existing cluster

```bash
cp -r overlays/jrevillard-laptop/dev overlays/jrevillard-laptop/staging
```

Edit the copies (HelmRelease values, secrets reference, hostnames). Open an MR. Flux picks up the change on the next reconcile interval (default 10m, or `flux reconcile hr genieai -n flux-system` to force).

## Update the chart the overlay installs

The chart's GitRepository (`overlays/<cluster>/<env>/gitrepository-chart.yaml`)
tracks a BRANCH (`ref.branch`), not a commit pin: the pin required a manual
bump after every chart push, the bump routinely got forgotten, and Flux kept
rendering an old chart. To move the overlay to another branch, edit
`ref.branch`; to pin a commit instead, replace it with `ref.commit`:

```bash
git ls-remote https://gitlab.com/international-telecommunications-union/genie-ai.git refs/heads/<branch>
```

The chart's own `version` in the overlay (`spec.chart.spec.version`) is a
LABEL of what is deployed — Flux ignores it for a Git-path source (the
HelmRelease CRD: "ignored for charts from v1.GitRepository"), and the
install decision is the source's artifact digest. Bump it with the chart, so
the overlay never names a release the cluster is not running.

**Bump EVERY overlay that installs the chart**, not only the one you are
testing on — an overlay left at the old number names a chart the cluster is
not running. The order is chart repo first (the overlay must never name a
version that does not exist yet), then this repo, then
`flux reconcile hr genieai -n flux-system`.

The chart's own release workflow — when the bump is mandatory, the gate
that enforces it (`scripts/ci/chart-version-check.py` in the chart repo),
the verification and the rollback — lives in the chart repo:
`.claude/rules/K8s-WORKFLOW.md` § *Chart version bump*.

## Validate a change on the validation cluster

```bash
# 1. Reconcile the overlay. The chart's GitRepository polls the chart
#    branch every MINUTE, so a chart push reaches the cluster on its
#    own; force it when you want it now.
flux reconcile helmrelease genieai -n flux-system
flux get hr genieai -n flux-system

# 2. A new image build does NOT reach the running pods on its own. The
#    overlay names the images by TAG (`:main`), and the chart derives
#    the pullPolicy from the tag: a MUTABLE tag resolves to Always, an
#    immutable one to IfNotPresent. Always is applied when the kubelet
#    CREATES a pod, never while one runs — so a rebuilt tag changes
#    nothing until a pod is recreated.
for d in backend frontend documentrepository chatqna dataprep embedding reranker retriever; do
  kubectl -n genieai rollout restart deploy/genieai-genieai-umbrella-$d
done
kubectl -n genieai rollout status deploy/genieai-genieai-umbrella-backend --timeout=300s

# 3. The chart's own test suites. The release Secret lives in the
#    namespace helm-controller stores it in (flux-system), NOT in the
#    app namespace — `helm test -n genieai` answers "release: not
#    found".
helm test genieai -n flux-system --timeout 10m
```

The full local E2E run lives in the chart repo
(`docs/e2e-tests/local-run.md`). Two things about it that this repo's
overlays decide:

- **The edge path.** The suite must reach the cluster through the
  Envoy Service's nodePort, never through a `kubectl port-forward`: a
  forwarded connection negotiates an SPDY stream through the API
  server, and under the suite's own connection churn that negotiation
  times out mid-run — every later navigation then fails in a cascade
  that looks like a product defect. The relay is the adapter
  (`scripts/laptop-edge-relay.py` in the chart repo): it listens on
  the loopback and forwards to the nodePort, whose NUMBER changes with
  every install. The venue's name must resolve to it
  (`E2E_VENUE_IP=127.0.0.1`, and `/etc/hosts` maps the venue's name to
  127.0.0.1).

  ```bash
  python3 <chart-repo>/scripts/laptop-edge-relay.py &
  BASE_URL=https://genieai.local:4443 E2E_VENUE_IP=127.0.0.1 \
    <chart-repo>/tests/e2e/run/run-local-e2e.sh
  ```

- **The admin credentials.** The runner resolves them from the
  environment (`KEYCLOAK_ADMIN_PASSWORD`, or `ADMIN_TOKEN`). Its
  secret auto-read serves the DEFAULT venue only
  (`https://genieai-forge.local:4443`) — a password belongs to one
  stack. Point the run at another venue (the laptop's
  `https://genieai.local:4443`) and pass the credential explicitly:

  ```bash
  export KEYCLOAK_ADMIN_PASSWORD="$(kubectl -n genieai get secret \
    keycloak-admin-credentials -o jsonpath='{.data.password}' | base64 -d)"
  ```

## Onboard a new cluster

1. Add `.gitlab/agents/<cluster>/config.yaml` with `gitops.manifest_projects` scoped to `overlays/<cluster>/**`.
2. Generate a SOPS keypair: `./scripts/sops-genkey.sh <cluster>`. Store the private key in the cluster and the public key in `.sops.yaml`.
3. Add a `creation_rule` for the cluster path in `.sops.yaml`, with the
   placeholder `REPLACE_WITH_sops_<cluster>.age.pub` as its `age:` value.
   The script from step 2 substitutes that placeholder with the public half
   it generated; it does not create the rule itself.
4. Create the overlay tree under `overlays/<cluster>/<env>/`.
5. Create the Agent token in the GitLab UI (Project > Infrastructure > Kubernetes clusters > Connect a cluster, Agent tab) and install the Agent via the helm command in the Quickstart above.

## Rotate a SOPS key

```bash
# 1. Generate the new keypair (refuses if one already exists; delete
#    sops/<cluster>.age* manually first if regenerating).
./scripts/sops-genkey.sh <cluster>

# 2. Re-encrypt every secrets file in place with BOTH recipients. This
#    uses `sops -r --add-age` so the old key is removed in the same
#    operation; the old private key is NOT needed. The `#?` accepts
#    both FilOzone's `# public key:` and the bare `Public key:` form.
NEW_RECIPIENT="$(awk '/^#?[[:space:]]*[Pp]ublic key:/{print $NF; exit}' sops/<cluster>.age.pub)"
find overlays/<cluster> -name '*.sops.yaml' -exec sops --encrypt --in-place \
  --add-age "$NEW_RECIPIENT" \
  --rm-age "$(awk -v p="overlays/${cluster}/" \
    '$0 ~ p { in_block = 1; next }
     in_block && /^[[:space:]]*- path_regex:/ { in_block = 0 }
     in_block && /^[[:space:]]*age:[[:space:]]*"/ {
       gsub(/.*age:[[:space:]]*"|"/, ""); print; exit
     }' .sops.yaml)" \
  {} \;

# 3. Commit the re-encrypted secrets + .sops.yaml + sops/<cluster>.age.pub.
# 4. Distribute the new private key to the cluster:
./scripts/sops-install-cluster-secret.sh <cluster> < sops/<cluster>.age
```

If the OLD private key IS available, `sops updatekeys overlays/<cluster>/**/secrets.sops.yaml` still works and is the shorter form — but never assume it; use the `--add-age`/`--rm-age` recipe above when in doubt.

## Roll back a HelmRelease

```bash
flux suspend helmrelease genieai -n flux-system
# Inspect / revert / edit as needed
flux resume helmrelease genieai -n flux-system
```

`suspend` pauses reconciliation so you can investigate or revert. `resume` puts the resource back under Flux control.

## Reference

- Migration status map and design of record: `docs/charts/migration-status.md` and `docs/charts/helm-charts-design.md` (in the genie-ai repo)
- Chart: `https://gitlab.com/international-telecommunications-union/genie-ai` (in the `charts/` subdirectory)
