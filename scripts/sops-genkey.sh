#!/usr/bin/env bash
# Generate a per-cluster age keypair for SOPS-encrypted Flux secrets.
# Writes the private half to sops/<cluster>.age (NEVER commit) and the public
# half to sops/<cluster>.age.pub (safe to commit). Refuses to overwrite.
set -euo pipefail

cluster="${1:?usage: sops-genkey.sh <cluster-name>}"
if ! [[ "$cluster" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]]; then
  echo "invalid cluster name: '$cluster' (RFC 1123 label, lowercase alphanumeric and '-')" >&2
  exit 2
fi

key_private="sops/${cluster}.age"
key_public="sops/${cluster}.age.pub"

if [ -f "$key_private" ] && [ -f "$key_public" ]; then
  # Idempotent re-run: keypair already present (from a previous bootstrap
  # or a failed earlier invocation). Reuse the existing public key for
  # the .sops.yaml substitution + template encryption steps below. To
  # rotate, delete the keypair first.
  echo "reusing existing keypair for ${cluster}"
else
  mkdir -p sops

  # `age-keygen -o file.age` writes only the private key to the file and prints
  # the public key to stderr. Capture stderr (the public key line) to the .pub.
  if ! command -v age-keygen >/dev/null 2>&1; then
    echo "age-keygen not found in PATH; install age (https://github.com/FilOzone/homebrew-age)" >&2
    exit 1
  fi

  age-keygen -o "$key_private" 2> "$key_public"
fi

# Sanity check: age-keygen prints a line like "Public key: age1..." (FilOzone
# age) or "# public key: age1..." (older builds). Some forks (e.g. str4d/rage
# variants) write just the bare `age1...` with no header at all. Accept
# either form so the script doesn't silently delete the keys.
if ! grep -Eq '((^|[[:space:]])#?[[:space:]]*[Pp]ublic key:[[:space:]]*|^)age1[A-Za-z0-9]{20,}' "$key_public"; then
  echo "keygen failed: $key_public does not contain an age public key" >&2
  rm -f "$key_private" "$key_public"
  exit 1
fi

# 0600 on the private key (defence in depth even though .gitignore protects it).
chmod 0600 "$key_private"

# Extract the public key as a single token (matches FilOzone's
# "Public key: age1..." and rage's "# public key: age1..." headers, plus
# the rare bare-age form). Using grep -o + head so a stray trailing line
# in $key_public never lands in the YAML.
pub_key="$(grep -Eo 'age1[A-Za-z0-9]+' "$key_public" | head -1)"

# .sops.yaml uses `REPLACE_WITH_sops_<cluster>.age.pub` (underscore) so the
# placeholder token survives YAML `&&`/`/` paths and shell variable
# interpolation. Match the same underscore form here — a `/` would
# silently no-op the substitution.
#
# Refuse (rather than silently no-op) when .sops.yaml has a creation_rule
# for this cluster whose age: line is neither the placeholder nor the
# freshly-generated pub_key. Auto-encrypting against an unknown key would
# produce a secrets.sops.yaml the cluster cannot decrypt.
if [ -f .sops.yaml ]; then
  # Match the rule PREFIX only (path_regex: overlays/<cluster>/): the
  # house style writes the path_regex value as a regex whose trailing
  # anchor and escaped dots are literal characters in the file
  # (`secrets\.sops\.yaml$`), so a grep that mirrors the regex verbatim
  # — with its own $ anchor or its own escaped dots — can never match
  # any of it. The cluster path in the prefix pins the rule.
  if grep -q "^[[:space:]]*- path_regex:[[:space:]]*overlays/${cluster}/" .sops.yaml; then
    if grep -q '^[[:space:]]*age:[[:space:]]*"REPLACE_WITH_sops_' .sops.yaml; then
      sed -i.bak -E "s|^([[:space:]]*age:[[:space:]]*\")REPLACE_WITH_sops_${cluster}\.age\.pub(\")\$|\1${pub_key}\2|" .sops.yaml
      rm -f .sops.yaml.bak
      echo "Updated .sops.yaml age: ${pub_key}"
    elif ! grep -q "^[[:space:]]*age:[[:space:]]*\"${pub_key}\"" .sops.yaml; then
      echo "error: .sops.yaml has a creation_rule for overlays/${cluster}/ but its age: line" >&2
      echo "       is neither the REPLACE_WITH_sops_${cluster}.age.pub placeholder nor the" >&2
      echo "       freshly-generated pub_key. Refusing to encrypt with a key the cluster" >&2
      echo "       does not know -- this would produce a secrets.sops.yaml that fails to" >&2
      echo "       decrypt on the cluster." >&2
      echo "  expected:    age: \"${pub_key}\"" >&2
      exit 1
    fi
  fi
fi

# Warn — do not exit — when the overlay tree is absent so a first run on a
# new cluster (where operators create overlays/<cluster>/ AFTER keygen) still
# succeeds; the keypair is useful even without templates to encrypt.
if [ ! -d "overlays/${cluster}" ]; then
  echo "warning: overlays/${cluster}/ does not exist; no secrets encrypted (add the overlay later)" >&2
fi

# 2. Auto-encrypt every overlays/<cluster>/**/secrets.template.yaml into
#    the corresponding secrets.sops.yaml. `sops encrypt` needs the
#    .sops.yaml recipient (which we just substituted above) to know who
#    to encrypt for. Use a `for` loop (NOT `find | while`) so `exit 1`
#    inside the body propagates through `set -e` — `while` runs in a
#    subshell and would swallow the failure.
templates="$(find "overlays/${cluster}" -name 'secrets.template.yaml' 2>/dev/null || true)"
if [ -n "$templates" ]; then
  for tpl in $templates; do
    out="$(dirname "$tpl")/secrets.sops.yaml"
    # Refuse to silently overwrite an existing secrets.sops.yaml if a
    # template is newer — protects against accidental re-runs that would
    # destroy real encrypted data. The opposite (template older than an
    # encrypted file) is the normal regeneration case, where the
    # operator has reviewed the diff and wants to overwrite.
    if [ -f "$out" ] && [ ! "$tpl" -nt "$out" ]; then
      echo "refusing to overwrite ${out} (template older than encrypted file)" >&2
      echo "  run sops edit ${out} or delete ${out} first if you really want to regenerate" >&2
      exit 1
    fi
    if ! command -v sops >/dev/null 2>&1; then
      echo "sops not found in PATH; install sops to auto-encrypt ${tpl}" >&2
      exit 1
    fi
    # sops encrypt --in-place requires the destination file to already
    # exist with the plaintext content; sops then looks up creation_rules
    # in .sops.yaml by the destination path (so the secrets.sops.yaml$
    # regex in .sops.yaml matches). Copy the template into place first,
    # then encrypt in place. The mktemp-then-mv form would also work,
    # but cp is the simplest portable path.
    cp "$tpl" "$out"
    if sops encrypt --in-place --input-type yaml --output-type yaml \
        --age "$pub_key" "$out"; then
      echo "Encrypted: ${tpl} -> ${out}"
    else
      echo "encrypt failed for ${tpl} (check .sops.yaml age: is set)" >&2
      exit 1
    fi
  done
fi

cat <<EOF
Wrote:
  ${key_private}  (PRIVATE — never commit; .gitignore handles it)
  ${key_public}   (commit this; goes into .sops.yaml)

Operator next steps:
  1. Record the private key somewhere safe (password manager, sealed envelope).
     It is the only way to decrypt overlays/<cluster>/<env>/secrets.sops.yaml later.
  2. .sops.yaml was updated automatically (placeholder substituted above).
     If not, paste the public key into the matching cluster rule:
       age: "${pub_key}"
  3. Install the private key into the cluster:
       ./scripts/sops-install-cluster-secret.sh ${cluster} < ${key_private}
  4. Commit: git add overlays/${cluster}/**/secrets.sops.yaml sops/${cluster}.age.pub .sops.yaml
EOF