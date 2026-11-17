#!/usr/bin/env bash
# Verify that the Flux manifests for a cluster render cleanly.
# DRY-RUN ONLY — the script NEVER applies anything to the cluster.
# Reconciling happens asynchronously after a merge, via the GitLab
# Agent's gitops module; the operator does not need to kubectl-apply here.
#
# The flux-system subtree holds a kustomize-style kustomization (NOT a
# Flux Kustomization CR) — `kustomize build` is the right tool. flux
# CLI's own `build kustomization <name> --path <dir>` requires API
# access to a live cluster, which contradicts the dry-run intent.
set -euo pipefail

cluster="${1:?usage: flux-verify.sh <cluster-name>}"
# RFC 1123 label: lowercase alphanumeric + '-'; reject path-traversal /
# shell-metacharacter cluster names that would render into cryptic Flux
# errors below.
if ! [[ "$cluster" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]]; then
  echo "invalid cluster name: '$cluster' (RFC 1123 label, lowercase alphanumeric and '-')" >&2
  exit 2
fi

if ! command -v kustomize >/dev/null 2>&1; then
  echo "kustomize not found in PATH; install from https://github.com/kubernetes-sigs/kustomize/releases" >&2
  exit 1
fi

kustomize build "clusters/${cluster}/flux-system" 2>&1 | head -30
echo
echo "(dry-run only; nothing applied — Flux reconciles after merge via the GitLab Agent gitops module)"