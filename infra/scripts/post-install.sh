#!/usr/bin/env bash
# Post-install, run from the terraform directory after `terraform apply`:
#   1. wait for the UI on node 1, fetch a kubeconfig (./kubeconfig.yaml)
#   2. claim the admin account (password = terraform output ui_password), disable the bootstrap password
#   3. pin server-url to the VIP (joins break on anything else)
#   4. wait for every node to be Ready
#   5. remove the served install configs of joined nodes (they contain the cluster token) from the boot server
#   6. enable Kube-OVN, give its operator 512Mi (harvester#12193), add a 2-replica StorageClass on 2-node clusters
# Safe to re-run.
set -euo pipefail
cd "$(dirname "$0")/.."

say() { printf '%s %s\n' "$(date -u +%H:%M:%S)" "$*"; }
tfo() { terraform output -raw "$1"; }

UI=$(tfo ui_url); VIP=$(tfo vip); USER_=$(tfo ssh_user); PW=$(tfo ui_password)
NODE1=${UI#https://}
BOOT=$(terraform output -json boot_server | python3 -I -c 'import json,sys;print(json.load(sys.stdin)["public_ip"])')
BOOTPATH=$(terraform output -json boot_server | python3 -I -c 'import json,sys;print(json.load(sys.stdin)["base_url"].rsplit("/",1)[1])')
NODES=$(terraform output -json nodes | python3 -I -c 'import json,sys;print(len(json.load(sys.stdin)))')
KNOWN=$(mktemp); trap 'rm -f "$KNOWN"' EXIT
SSHO=(-o UserKnownHostsFile="$KNOWN" -o StrictHostKeyChecking=accept-new -o BatchMode=yes -o ConnectTimeout=10)
export KUBECONFIG=$PWD/kubeconfig.yaml

say "waiting for $UI/ping (kexec -> UI is ~17 min on c3 metal)"
for i in $(seq 1 90); do [ "$(curl -sk -m 5 "$UI/ping" || true)" = pong ] && break; sleep 20; done
[ "$(curl -sk -m 5 "$UI/ping" || true)" = pong ] || { say "UI not up after 30 min; check: terraform output watch"; exit 1; }

say "fetching kubeconfig"
ssh "${SSHO[@]}" "rancher@$NODE1" sudo cat /etc/rancher/rke2/rke2.yaml |
  sed -e "s#server: https://127.0.0.1:6443#server: https://$NODE1:6443#" \
      -e '/certificate-authority-data/d' -e 's#^\(    server: .*\)#\1\n    insecure-skip-tls-verify: true#' > kubeconfig.yaml
chmod 600 kubeconfig.yaml
until kubectl get settings.management.cattle.io server-url >/dev/null 2>&1; do sleep 10; done

login() {
  curl -sk "$UI/v3-public/localProviders/local?action=login" -H 'Content-Type: application/json' \
    -d "{\"username\":\"admin\",\"password\":\"$1\",\"responseType\":\"json\"}" |
    python3 -I -c 'import json,sys
try: print(json.load(sys.stdin).get("token") or "")
except Exception: print("")'
}
if [ -n "$(login "$PW")" ]; then
  say "admin already claimed"
else
  say "claiming admin"
  until kubectl -n cattle-system get secret bootstrap-secret >/dev/null 2>&1; do sleep 10; done
  BP=$(kubectl -n cattle-system get secret bootstrap-secret -o jsonpath='{.data.bootstrapPassword}' | base64 -d)
  TOK=$(login "$BP")
  [ -n "$TOK" ] || { say "bootstrap login failed: someone else may have claimed the UI. Investigate before continuing."; exit 1; }
  curl -sk -o /dev/null -w '  changepassword HTTP %{http_code}\n' -H "Authorization: Bearer $TOK" -H 'Content-Type: application/json' \
    "$UI/v3/users?action=changepassword" -d "{\"currentPassword\":\"$BP\",\"newPassword\":\"$PW\"}"
  [ -n "$(login "$PW")" ] || { say "new admin password does not work"; exit 1; }
  [ -z "$(login "$BP")" ] || say "WARNING: bootstrap password still works"
fi
kubectl patch settings.management.cattle.io first-login --type merge -p '{"value":"false"}' >/dev/null
kubectl patch settings.management.cattle.io server-url --type merge -p "{\"value\":\"https://$VIP\"}" >/dev/null
say "server-url = https://$VIP"

say "waiting for $NODES Ready node(s) (each joiner takes ~20 min after the first node is up)"
for i in $(seq 1 120); do
  R=$(kubectl get nodes --no-headers 2>/dev/null | awk '$2=="Ready"' | wc -l | tr -d ' ')
  [ "$R" -ge "$NODES" ] && break; sleep 30
done
kubectl get nodes -o wide

# Only configs of nodes that have joined; a node added later keeps its config until it is Ready too.
READY_NODES=$(kubectl get nodes --no-headers | awk '$2=="Ready"{print $1}' | tr '\n' ' ')
say "removing served install configs of joined nodes from the boot server: $READY_NODES"
ssh "${SSHO[@]}" "$USER_@$BOOT" "sudo sh -c 'cd \$(cat /etc/hv-boot-dir 2>/dev/null || echo /var/www/html/$BOOTPATH) && for n in $READY_NODES; do touch \$n.joined; rm -f \$n.yaml; done; ls'"

say "enabling Kube-OVN"
kubectl -n kube-system patch addons.harvesterhci.io kubeovn-operator --type merge -p '{"spec":{"enabled":true}}' >/dev/null
for i in $(seq 1 60); do kubectl -n kube-system get deploy kubeovn-operator-controller-manager >/dev/null 2>&1 && break; sleep 10; done
LIM=$(kubectl -n kube-system get deploy kubeovn-operator-controller-manager -o jsonpath='{.spec.template.spec.containers[0].resources.limits.memory}' 2>/dev/null || true)
if [ "$LIM" = 128Mi ]; then
  say "raising kubeovn-operator memory limit 128Mi -> 512Mi (harvester#12193)"
  kubectl -n kube-system patch deploy kubeovn-operator-controller-manager --type json \
    -p '[{"op":"replace","path":"/spec/template/spec/containers/0/resources/limits/memory","value":"512Mi"}]' >/dev/null
fi

if [ "$NODES" -eq 2 ]; then
  say "2 nodes: adding StorageClass tworeplicas"
  kubectl apply -f - >/dev/null <<'EOF'
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: tworeplicas
provisioner: driver.longhorn.io
allowVolumeExpansion: true
reclaimPolicy: Delete
volumeBindingMode: Immediate
parameters:
  numberOfReplicas: "2"
  staleReplicaTimeout: "30"
  migratable: "true"
EOF
fi

say "done. UI $UI (admin / terraform output -raw ui_password), KUBECONFIG=$KUBECONFIG, overlay MTU $(tfo overlay_mtu)"
