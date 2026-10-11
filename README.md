# genie-ai-deploy

GitOps deploy configuration for the [genie-ai](https://opensource.unicc.org/un/itu/genie-ai) Helm chart. This repo is **pure deploy config** — no application code, no chart source. It drives reconciliation of the chart into target clusters via **Flux** (installed by the **GitLab Agent for Kubernetes** `gitops` module).

## What lives here

```
clusters/<cluster>/           Flux Kustomization + bootstrap (GitRepository, etc.)
overlays/<pays>/<env>/        HelmRelease + values (public) + secrets.sops.yaml (encrypted)
sops/<cluster>.age.pub        per-cluster age public key (private half NEVER committed)
.sops.yaml                    SOPS encryption rules per pays
.gitlab/agents/<cluster>/     GitLab Agent config
scripts/                      install-prereqs.sh, sops-genkey.sh, flux-bootstrap.sh, agent-register.sh
docs/                         operator-facing docs (CONTRIBUTING, RUNBOOK)
```

## Topology

- **Per-pays** (one cluster per country / institution): `overlays/<pays>/` subtree.
- **Per-env** within a pays: `overlays/<pays>/<env>/` (dev / staging / prod). Missing envs are intentionally absent (the matrix is asymmetric — sovereign installations may have prod only).
- **Validation target**: local minikube on the developer's laptop (overlays/minikube/dev/ first).
- **Deploy target**: each GitLab Agent watches its own `overlays/<pays>/**` subtree; the Protected Environment gate in GitLab Ultimate controls MR merges to the per-env branches.

## Quickstart (operator bootstrap on minikube)

```bash
# 1. Clone
git clone git@ssh.opensource.unicc.org:un/itu/genie-ai-deploy.git
cd genie-ai-deploy

# 2. Generate a SOPS age keypair for the cluster
./scripts/sops-genkey.sh minikube
./scripts/sops-install-cluster-secret.sh minikube

# 3. Register the GitLab Agent against your minikube
./scripts/agent-register.sh minikube

# 4. Apply the Flux bootstrap
kubectl -n flux-system apply -f clusters/minikube/flux-system/

# 5. Watch
flux get kustomizations -A
flux get helmreleases -A
```

## Layout rationale

The per-pays / per-env layout (NOT env-then-pays) is the only one that handles the asymmetric matrix: el-salvador has dev/staging/prod; a future sovereign install has prod only. The Flux Git directory generator skips missing directories, so the layout auto-discovers what each pays actually has.

## Reference

- Design spec: `docs/superpowers/specs/2026-10-08-genie-ai-helm-charts-design.md` (§19 GitOps)
- Plan: `docs/superpowers/plans/2026-10-08-genie-ai-helm-charts-deploy-repo.md` (in the genie-ai repo)
- Chart: `https://opensource.unicc.org/un/itu/genie-ai` (in the charts/ subdirectory)
