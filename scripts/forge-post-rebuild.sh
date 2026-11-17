#!/usr/bin/env bash
# Forge post-rebuild recovery.
#
# The forge node's rebuilds keep the cluster API state (etcd) but lose
# the node itself: the containerd image cache and the fuse-overlayfs
# tmpmounts. The ramdisk that backs the data-tier claims is now a
# persistent ext4 device — it survives nested pod recreations and only
# a host reboot wipes it (restored from a 15-min-old copy) — and the
# infra re-applies the ramdisk PersistentVolumes itself, so storage no
# longer needs manual care here. What still needs the script:
#
#   - CNPG's instance manager finds an empty PGDATA behind its PVC and
#     crashloops on pg_controldata — only a fresh bootstrap recovers;
#   - a fresh arango rocksdb bootstrap can leave root's password
#     out of sync with arango-root-secret, and the backend then
#     crashloops on 401 forever;
#   - interrupted image extractions leave the node's ephemeral storage
#     exhausted (the bulk re-pull unpacks tens of GB), and the kubelet
#     then evicts pods in a loop while every image is pulled again;
#   - pods caught mid-roll stay Terminating or ContainerCreating for
#     hours; the Keycloak operator keeps its pre-#1597 CPU ceiling on
#     the node's own copy of the Deployment.
#
# This script walks the known recovery in order. It is forge-dev only:
# the CNPG step throws the test database away on purpose (the data
# already died with the node).
#
# Usage: bash scripts/forge-post-rebuild.sh [node-name]
#   node-name defaults to the single node in the cluster.
set -euo pipefail

NODE="${1:-$(kubectl get node -o jsonpath='{.items[0].metadata.name}' --request-timeout=60s)}"
HR=genieai

echo "== node: $NODE =="

# --- 0. a privileged pod with the node's mounts, for the host-level steps ---
kubectl -n default delete pod forge-recover --ignore-not-found --wait=false --request-timeout=60s >/dev/null 2>&1 || true
kubectl apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata: {name: forge-recover, namespace: default}
spec:
  nodeName: $NODE
  hostPID: true
  restartPolicy: Never
  containers:
  - name: peek
    image: busybox:1.36
    command: ["sleep", "5400"]
    volumeMounts:
    - {name: k3s, mountPath: /var/lib/rancher/k3s}
    - {name: ram, mountPath: /ramdisk}
    securityContext: {privileged: true}
  volumes:
  - {name: k3s, hostPath: {path: /var/lib/rancher/k3s}}
  - {name: ram, hostPath: {path: /ramdisk}}
  tolerations:
  - {operator: Exists}
EOF
kubectl -n default wait --for=condition=Ready pod/forge-recover --timeout=180s >/dev/null
echo "[0] recovery pod ready"

# --- 1. fuse-overlayfs snapshot mounts: MEASURE, never purge ---
# A mount under the snapshotter's snapshots/*/fs is transient: one per
# layer being extracted, unmounted by the snapshotter when the layer
# lands. Sampling it during a pull shows a live mount, not a leak, and
# unmounting it breaks the extraction in progress (which is what turned
# a slow pull into an endless retry loop). The count that matters is
# the one that stays above zero AFTER the pulls have settled: that is a
# real leak, and it belongs to the infra (cleanup of orphaned mounts,
# not a blind umount).
kubectl -n default exec forge-recover -c peek -- sh -c '
  CID=$(pgrep -x containerd | head -1)
  N=$(grep -c "fuse-overlayfs/snapshots/.*/fs" /proc/$CID/mountinfo 2>/dev/null || echo 0)
  echo "[1] fuse-overlayfs snapshot mounts live: $N"
  if [ "$N" -gt 0 ]; then
    echo "     non-zero with no pull running = real leak, report to infra"
  fi
'

# --- 2. containerd disk: the bulk re-pull unpacks tens of GB, and a
#        full node makes the kubelet evict pods in a loop while every
#        image is pulled again. Prune what nothing references. ---
kubectl -n default exec forge-recover -c peek -- nsenter -t 1 -m -- sh -c '
  CTD_DIR=/var/lib/rancher/k3s/agent/containerd
  CRICTL=/var/lib/rancher/k3s/data/current/bin/crictl
  AVAIL_KB=$(df -k "$CTD_DIR" | awk "NR==2 {print \$4}")
  echo "[2] containerd disk free: $((AVAIL_KB / 1024 / 1024)) GiB"
  if [ "$AVAIL_KB" -lt 8388608 ]; then
    export CONTAINER_RUNTIME_ENDPOINT=unix:///run/k3s/containerd/containerd.sock
    "$CRICTL" rmi --prune >/dev/null 2>&1
    AVAIL_KB=$(df -k "$CTD_DIR" | awk "NR==2 {print \$4}")
    echo "[2] pruned unused images, free now: $((AVAIL_KB / 1024 / 1024)) GiB"
  fi
'

# --- 3. keycloak-operator CPU headroom (idempotent; no-op once the
#        prereqs carry the post-#1597 sizing) ---
kubectl -n keycloak-system patch deploy keycloak-operator --type=strategic -p \
  '{"spec":{"template":{"spec":{"containers":[{"name":"keycloak-operator","resources":{"requests":{"cpu":"1","memory":"1Gi"},"limits":{"cpu":"2","memory":"2Gi"}}}]}}}}' \
  --request-timeout=90s >/dev/null && echo "[3] keycloak-operator CPU patched"

# --- 4. CNPG: a wiped PGDATA only recovers through a fresh bootstrap.
#        The delete MUST fully complete (the CNPG finalizer tears the
#        instance down) BEFORE the flux re-apply: helm-controller
#        patches whatever object it sees, so a half-deleted Cluster CR
#        gets patched instead of recreated, and the finalizer erases it
#        right after — leaving no database and a quiet release. ---
if kubectl -n genieai get pod keycloak-db-1 --no-headers --request-timeout=60s 2>/dev/null | grep -qE "CrashLoopBackOff|Error" \
   || [ "$(kubectl -n genieai get cluster keycloak-db -o jsonpath='{.status.phase}' --request-timeout=60s 2>/dev/null)" \
        = "Unable to create required cluster objects" ]; then
  kubectl -n genieai delete cluster keycloak-db --wait=true --request-timeout=300s >/dev/null 2>&1 || true
  kubectl -n genieai delete pvc keycloak-db-1 --wait=true --request-timeout=300s >/dev/null 2>&1 || true
  echo "[4] CNPG cluster + PVC gone: flux re-bootstraps a fresh instance"
else
  echo "[4] CNPG healthy enough — left alone"
fi

# --- 5. arango: a fresh rocksdb bootstrap does not always leave root's
#        password matching arango-root-secret (the bootstrap can
#        complete with the apiserver too saturated to answer, and the
#        user ends up with whatever the operator set last). Verify, and
#        reset via the cluster JWT, which works regardless. ---
PW=$(kubectl -n genieai get secret arango-root-secret -o jsonpath='{.data.password}' --request-timeout=60s | base64 -d)
JWT=$(kubectl -n genieai get secret arango-jwt-secret -o jsonpath='{.data.token}' --request-timeout=60s | base64 -d)
kubectl -n genieai run forge-recover-arango --rm -i --quiet --restart=Never \
  --image=python:3.12-alpine --overrides="{\"spec\":{\"nodeName\":\"$NODE\"}}" -- python3 - "$PW" "$JWT" <<'PYEOF'
import base64, hashlib, hmac, json, socket, sys, time, urllib.request

pw, jwt_secret = sys.argv[1], sys.argv[2]

def b64(x): return base64.urlsafe_b64encode(x).rstrip(b"=").decode()

hdr = b64(json.dumps({"typ": "JWT", "alg": "HS256"}).encode())
pl = b64(json.dumps({"iss": "arangodb", "exp": int(time.time()) + 600, "server_id": "post-rebuild"}).encode())
sig = b64(hmac.new(jwt_secret.encode(), f"{hdr}.{pl}".encode(), hashlib.sha256).digest())
jwt = f"{hdr}.{pl}.{sig}"

def root_auth_ok(ip):
    req = urllib.request.Request(f"http://{ip}:8529/_api/version",
        headers={"Authorization": "Basic " + base64.b64encode(f"root:{pw}".encode()).decode()})
    try:
        urllib.request.urlopen(req, timeout=10)
        return True
    except Exception:
        return False

try:
    ip = socket.gethostbyname("arangodb-single.genieai.svc.cluster.local")
except Exception as e:
    sys.exit(f"[5] no arango endpoint yet yet: {e}")

if root_auth_ok(ip):
    print("[4] arango root auth OK")
    sys.exit(0)

req = urllib.request.Request(f"http://{ip}:8529/_api/user/root",
    data=json.dumps({"passwd": pw}).encode(), method="PUT",
    headers={"Authorization": f"Bearer {jwt}", "Content-Type": "application/json"})
r = urllib.request.urlopen(req, timeout=10)
if r.status != 200:
    sys.exit(f"[5] WARNING: root password reset returned {r.status}")
print("[4] arango root password reset via JWT" + (", verified" if root_auth_ok(ip) else " — verification FAILED, check operator"))
PYEOF
# arango may still be bootstrapping at this point; its absence must not
# kill the run — a later invocation of this script fixes the auth then.
[ $? -eq 0 ] || echo "[5] arango step did not complete — rerun this script once arango serves"

# --- 6. pods stuck mid-roll: force out so their owners recreate them ---
STUCK=$(kubectl -n genieai get pods --no-headers --request-timeout=60s 2>/dev/null \
  | awk '$3 == "Terminating" || $3 == "ContainerCreating" {print $1}' || true)
for p in $STUCK; do
  kubectl -n genieai delete pod "$p" --force --grace-period=0 --wait=false --request-timeout=60s >/dev/null 2>&1 \
    && echo "[6] force-deleted $p" || true
done

# --- 7. flux re-applies the release and waits for Ready. The plain
#        annotation alone is not enough: the controller's in-sync fast
#        path can skip the re-apply entirely, so `flux --force` (a real
#        upgrade run) is the reliable trigger for recreating
#        out-of-band deleted objects ---
if command -v flux >/dev/null 2>&1; then
  flux reconcile helmrelease $HR -n flux-system --force >/dev/null 2>&1 || true
else
  kubectl -n flux-system annotate helmrelease $HR reconcile.fluxcd.io/force="$(date -Iseconds)" --overwrite --request-timeout=60s >/dev/null
fi
echo "[7] waiting for HelmRelease $HR to go Ready (bounded 30 min) ..."
kubectl -n flux-system wait --for=condition=Ready helmrelease/$HR --timeout=30m --request-timeout=60s \
  && echo "CONVERGED" || echo "NOT CONVERGED after 30m — check: kubectl -n flux-system get helmrelease $HR"

# --- 8. the new node IP, for the venue's /etc/hosts line ---
IP=$(kubectl get node "$NODE" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}' --request-timeout=60s)
echo "== /etc/hosts line: $IP genieai-forge.local =="
echo "== cleanup: kubectl -n default delete pod forge-recover =="
