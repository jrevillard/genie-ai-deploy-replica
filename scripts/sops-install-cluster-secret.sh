#!/usr/bin/env bash
# Install the per-cluster SOPS age private key as a Kubernetes Secret in
# flux-system. Flux kustomize-controller mounts this Secret and uses it to
# decrypt overlays/<cluster>/<env>/secrets.sops.yaml. The private key is read
# from stdin (operator pipes from sops/<cluster>.age or pastes it).
set -euo pipefail

cluster="${1:?usage: sops-install-cluster-secret.sh <cluster-name>}"
shift

if [ "$#" -gt 0 ]; then
  echo "unexpected positional arguments: $*" >&2
  echo "usage: sops-install-cluster-secret.sh <cluster-name>  (private key on stdin)" >&2
  exit 2
fi

# RFC 1123 label: reject path-traversal / shell-metacharacter names before
# the private key gets bundled into a Secret whose name is derived from it.
if ! [[ "$cluster" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]]; then
  echo "invalid cluster name: '$cluster' (RFC 1123 label, lowercase alphanumeric and '-')" >&2
  exit 2
fi

if ! command -v kubectl >/dev/null 2>&1; then
  echo "kubectl not found in PATH" >&2
  exit 1
fi

# Reject an empty stdin up front. An empty pipe (e.g. accidental TTY or
# empty heredoc) would create a Secret with an empty age.age field,
# which kustomize-controller then silently fails to decrypt SOPS with.
if [ ! -s /dev/stdin ]; then
  echo "stdin is empty — paste or pipe the per-cluster age private key from sops/<cluster>.age" >&2
  echo "usage: cat sops/<cluster>.age | $0 <cluster-name>" >&2
  exit 2
fi

# Idempotent render: dry-run on the client side, pipe the manifest, apply it.
# `kubectl create ... --dry-run=client -o yaml` produces the Secret manifest
# without contacting the apiserver; `kubectl apply -f -` creates-or-updates.
tmp_manifest="$(mktemp)"
trap 'rm -f "$tmp_manifest"' EXIT

kubectl create namespace flux-system --dry-run=client -o yaml | kubectl apply -f - >/dev/null

kubectl -n flux-system create secret generic sops-age \
  --from-file=age.age=/dev/stdin \
  --dry-run=client -o yaml > "$tmp_manifest"

kubectl apply -f "$tmp_manifest"

# Verify the Secret was actually created.
if ! kubectl -n flux-system get secret sops-age >/dev/null 2>&1; then
  echo "secret sops-age not found in flux-system after apply" >&2
  exit 1
fi

cat <<EOF
Installed secret flux-system/sops-age for cluster '${cluster}'.
Verify with:
  kubectl -n flux-system get secret sops-age -o jsonpath='{.data.age.age}' | base64 -d
should print the age private key.
EOF
