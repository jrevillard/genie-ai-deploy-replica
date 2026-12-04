#!/usr/bin/env bash
set -euo pipefail
# `exit 1` inside a `find | while read` pipeline runs in a SUBSHELL —
# the parent script's `set -e` does NOT trip. Use process substitution
# (or a for-loop) so the script's main shell sees the failure.
fail=0

# 1. Every overlay/<cluster>/<env>/ contains a helmrelease.yaml and a
#    secrets template (plaintext seed of secrets.sops.yaml).
while read -r envdir; do
  test -f "${envdir}/helmrelease.yaml" || {
    echo "missing: ${envdir}/helmrelease.yaml"
    fail=1
  }
  # Accept either the plaintext seed (secrets.template.yaml) or the encrypted
  # output (secrets.sops.yaml). After sops-genkey.sh runs, the plaintext
  # seed is removed and only the .sops.yaml remains — a missing template is
  # legitimate, not a regression. Warn (not fail) when both are absent so a
  # brand-new cluster with no secrets yet does not block dev iteration.
  if [ ! -f "${envdir}/secrets.template.yaml" ] && [ ! -f "${envdir}/secrets.sops.yaml" ]; then
    echo "warning: ${envdir} has neither secrets.template.yaml nor secrets.sops.yaml (no secrets seeded yet)"
  elif [ ! -f "${envdir}/secrets.template.yaml" ]; then
    : # encrypted form present, plaintext seed removed — expected post-sops-genkey state
  fi
done < <(find overlays -mindepth 2 -maxdepth 2 -type d)

# 2. Every GitRepository points to opensource.unicc.org (no external URLs).
#    Skip commented `# url:` entries so a placeholder comment above the
#    real url: cannot bypass the allowlist.
while read -r f; do
  url=$(grep -v '^[[:space:]]*#' "$f" | grep '^[[:space:]]*url:' | head -1 | awk '{print $2}')
  case "$url" in
    https://opensource.unicc.org/*|git@ssh.opensource.unicc.org:*) ;;
    https://gitlab.com/international-telecommunications-union/*) ;;
    *) echo "forbidden external URL in $f: $url"; fail=1 ;;
  esac
done < <(find overlays clusters -name 'gitrepository*.yaml' -exec grep -l '^[[:space:]]*url:' {} \;)

# 3. Every .gitlab/agents/<cluster>/config.yaml has gitops.manifest_projects
#    with paths scoped to overlays/<cluster>/**. Parse the YAML block from
#    `manifest_projects:` to the next top-level key (not a fixed -A N
#    window — a longer file can silently pass with the wrong scope).
while read -r cfg; do
  cluster=$(basename "$(dirname "$cfg")")
  block=$(awk '
    /manifest_projects:/ { in_block = 1; next }
    in_block && /^[^[:space:]]/ { exit }          # next top-level key
    in_block { print }
  ' "$cfg")
  if ! printf '%s\n' "$block" | grep -q "overlays/${cluster}/"; then
    echo "Agent ${cluster} does not scope paths to overlays/${cluster}/**"
    fail=1
  fi
done < <(find .gitlab/agents -name config.yaml)

# 4. .sops.yaml must NOT contain an unsubstituted `REPLACE_WITH_sops_<cluster>.age.pub`
#    placeholder. The placeholder is the bootstrap-time sentinel that
#    sops-genkey.sh substitutes with the operator's per-cluster pub key.
#    A cluster added to .sops.yaml but never bootstrapped (sops-genkey.sh
#    not run, or run with a different cluster name) leaves the
#    placeholder in place; sops encrypt then either fails (empty age:)
#    or encrypts against the placeholder string, producing a file the
#    cluster cannot decrypt. Fail CI in that case.
if [ -f .sops.yaml ] && grep -E -q '^[[:space:]]*age:[[:space:]]*"REPLACE_WITH_sops_' .sops.yaml; then
  echo ".sops.yaml still contains an unsubstituted REPLACE_WITH_sops_<cluster>.age.pub placeholder"
  echo "Run ./scripts/sops-genkey.sh <cluster> to generate + substitute the per-cluster pub key."
  fail=1
fi

if [ "$fail" -ne 0 ]; then
  echo "lint FAILED"
  exit 1
fi
echo "lint OK"