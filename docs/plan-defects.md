# Plan defects — defer queue

Polish findings from the wave-5 review of `feat/deploy-repo` that were
explicitly deferred from the 5C + 10I commit. Captured here so the findings
do not get lost between review waves.

Format: `<file>:<line>: <severity>: <one-line problem>. <suggested fix>.`
Severities: `nit` (cosmetic), `minor` (worth a follow-up), `info`
(observation, no action).

> NOTE: these were spot-derived from code observation during the wave-5
> commit (the originating review reports were not packaged with the brief).
> Cross-check against the upstream security + UX review trackers before
> scheduling the next fix wave.

## Findings

### P1
scripts/sops-genkey.sh:7: nit: usage line does not mention the RFC 1123
constraint that line 8 enforces, so an operator who skips the regex gets
a clearer error than the usage hint suggests. Add "(RFC 1123 label)" to
the usage string.

### P2
scripts/sops-genkey.sh:38: minor: regex combines the header detection
(`Public key:`) and the bare-age fallback into one alternation that is
hard to read. Split into a header check + a separate `age1[A-Za-z0-9]{20,}`
line check so the intent ("either header form OR bare age1 token") is
explicit at a glance.

### P3
scripts/sops-genkey.sh:51: minor: `pub_key` is captured but never sanity-
checked against the format regex used at line 38; a partial grep match
would silently corrupt .sops.yaml. Add a `[ -n "$pub_key" ] && [[
"$pub_key" =~ ^age1[A-Za-z0-9]+$ ]] || { echo "could not extract pub key"
>&2; exit 1; }` guard right after the extraction.

### P4
scripts/agent-register.sh:28: nit: default namespace `gitlab-agent-<cluster>`
is unbounded in length — Kubernetes namespace names are capped at 63 chars
and a long cluster name silently produces an invalid apply. Add a length
check (e.g. `if [ ${#namespace} -gt 63 ]; then echo "namespace '${namespace}'
exceeds 63 chars" >&2; exit 2; fi`).

### P5
scripts/agent-register.sh:165: minor: 5-minute `kubectl wait` timeout is
hardcoded; operators on slow connections have no override. Promote to a
`WAIT_TIMEOUT` env var that defaults to `5m` (matches today's behaviour).

### P6
scripts/ci-lint.sh:4: nit: comment claims "use process substitution (or a
for-loop)" but the script already uses process substitution throughout;
the comment is now stale guidance. Either remove the comment or rewrite
as "this script uses process substitution so `fail=1` propagates — never
regress to `find | while`".

### P7
scripts/ci-lint.sh: nit: does not validate that every
`clusters/<cluster>/flux-system/` contains a Kustomization manifest. An
overlay tree without a cluster bootstrap silently passes the lint. Add a
check that `clusters/*/flux-system/kustomization.yaml` exists for every
`clusters/*` directory.

### P8
README.md:28: info: clone command uses `git@…` SSH form with no note
that the operator must have an SSH key registered with the GitLab account
that owns the project. Add a one-line prerequisite.

### P9
README.md: nit: missing the `flux` CLI as a prerequisite (the verify
script and post-merge watch commands require it locally). Add `brew
install fluxcd/tap/flux` or the equivalent in the prerequisites list.

### P10
.sops.yaml:26: nit: comment says "REPLACE WITH sops/minikube.age.pub"
(slash) but the actual placeholder value on line 30 uses
`REPLACE_WITH_sops_minikube.age.pub` (underscore). The comment is
inconsistent with the value it describes and historically caused the
C1 bug. Change the comment to underscore to match.

**Resolved.** The minikube venue is gone, so its creation rule is gone with
it — and the guard that was supposed to catch an unsubstituted placeholder
had a slash where the value has an underscore, so it never matched. The
pattern is fixed (`REPLACE_WITH_sops_`) and the guard now fails the lint.

### P11
docs/deploy/CONTRIBUTING.md:11: nit: "Edit the copies (HelmRelease values,
secrets reference, hostnames)" does not enumerate the fields that MUST
change (cluster hostname, namespace, gitrepository-chart ref). List them
explicitly so a new cluster cannot ship with a copy of minikube's hostnames.

### P12
scripts/flux-verify.sh: nit: the script pipes through `head -20` but does
not use `set -o pipefail` explicitly; if `flux build` fails after the
20th line the script still exits 0. Add `set -o pipefail` (already in
the `set -euo pipefail` line — verify on next edit that pipefail survives
the rewrite).

### P13
.gitlab-ci.yml:67: info: `apk add --no-cache bash` does not pin a bash
version; reproducible builds benefit from `bash=5.2.21-r0` (Alpine 3.20
default). Pin for reproducibility, or add a Renovate rule.
### P14
overlays/minikube/dev/helmrelease.yaml:46: minor: the `valuesFrom` Secret
`genieai-dev-secrets` is declared in namespace `genieai`
(secrets.template.yaml:15) while the HelmRelease lives in `flux-system`,
and `valuesFrom[].namespace` is unset — Flux resolves it in the
HelmRelease's own namespace, so the HelmRelease can never read it and the
release never installs, with no message naming a namespace. Put the
values Secret in `flux-system` (next to the HelmRelease that reads it,
like the laptop overlay's ConfigMap).

**Obsolete — the subject is gone.** The generic minikube venue was
deleted (commit `298762b`); the files this finding names no longer
exist, so there is nothing left to fix here.

### P15
clusters/minikube/flux-system/kustomization.yaml:16: minor: the minikube
cluster subtree renders only `gitrepository.yaml` — unlike the laptop
cluster it has no `flux-kustomization.yaml` driving
`./overlays/minikube/dev`, and the overlay has no `kustomization.yaml` of
its own. The bootstrap in the README (`kubectl apply -k
clusters/<cluster>/flux-system/`) therefore installs Flux and the
GitRepository and nothing else. CI's `dry-run:minikube/dev` job renders
`clusters/minikube` only, so no pipeline ever parses the overlay. Add
the Flux Kustomization (mirroring
`clusters/jrevillard-laptop/flux-system/flux-kustomization.yaml`), the
overlay's `kustomization.yaml`, and a `kustomize build
overlays/minikube/dev` step to the dry-run job — after P16 and P17, so
the overlay is not wired while it carries placeholder secrets.

**Obsolete — the subject is gone.** The generic minikube venue was
deleted (commit `298762b`); the files this finding names no longer
exist, so there is nothing left to fix here.

### P16
overlays/minikube/dev/secrets.template.yaml:1: minor: the plaintext seed
is committed next to the encrypted `secrets.sops.yaml` that
`scripts/sops-genkey.sh` produces (it copies the template, it does not
remove it), and the Agent's gitops glob (`overlays/<cluster>/**/*.{yaml,yml}`)
matches BOTH. The cluster therefore gets the plaintext Secret with
`REPLACE_ME_*` values under the same name as the encrypted one — last
apply wins, so the release can silently read placeholder credentials.
Keep the plaintext seed out of the apply path: exclude it from the
Agent's glob, or have the script delete it once encrypted (the ci-lint
comment already assumes it is gone).

**Obsolete — the subject is gone.** The generic minikube venue was
deleted (commit `298762b`); the files this finding names no longer
exist, so there is nothing left to fix here.

### P17
overlays/minikube/dev/secrets.template.yaml:26: minor: the values Secret
sets `data.keycloak.clientSecret` (singular) — the chart reads
`data.keycloak.clientSecrets.proxyClient` / `.dataprep` / `.grafana`, and
the placeholder guard checks those. The template's key is read by
nothing. Rename it to the keys the chart reads.

**Obsolete — the subject is gone.** The generic minikube venue was
deleted (commit `298762b`); the files this finding names no longer
exist, so there is nothing left to fix here.

### P18
overlays/minikube/dev/helmrelease.yaml:66: info: the template overlay
switches the chart's placeholder guard off
(`data.keycloak.failOnPlaceholderSecrets: false`) while carrying
placeholder secrets — the one configuration where the guard would say
something. The laptop overlay no longer needs the switch (its render
passes with the guard on). Decide what a template overlay should do with
placeholders: either keep the guard on and let the render fail until the
operator fills the secrets in, or state why the guard may not.

**Obsolete — the subject is gone.** The generic minikube venue was
deleted (commit `298762b`); the files this finding names no longer
exist, so there is nothing left to fix here.
