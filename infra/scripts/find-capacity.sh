#!/usr/bin/env bash
# Find a zone with metal capacity BEFORE terraform apply, and hold it.
#
# GCE has no capacity API: metal creates just fail with ZONE_RESOURCE_POOL_EXHAUSTED(_WITH_DETAILS).
# A specific reservation asks the same question in seconds, without booting anything, and then holds
# the capacity. Instances created afterwards consume it automatically (default reservation affinity).
# A reservation bills like the instances it holds, so release it if you don't apply soon:
#   scripts/find-capacity.sh --release <zone>
#
# Usage: scripts/find-capacity.sh <project> <machine-type> <count> <zone> [<zone> ...]
#   e.g. scripts/find-capacity.sh my-proj c3-highcpu-192-metal 2 europe-west1-b europe-west1-c us-central1-a
set -uo pipefail
NAME=hv-capacity

if [ "${1:-}" = --release ]; then
  gcloud compute reservations delete "$NAME" --zone "$2" -q; exit $?
fi
[ $# -ge 4 ] || { sed -n '2,13p' "$0"; exit 2; }
PROJECT=$1 TYPE=$2 COUNT=$3; shift 3

vcpu=$(gcloud compute machine-types describe "$TYPE" --zone "$1" --project "$PROJECT" --format='value(guestCpus)' 2>/dev/null)
family=$(echo "$TYPE" | cut -d- -f1 | tr a-z A-Z)_CPUS

for z in "$@"; do
  r=${z%-*}
  # quota first: e.g. C3_CPUS is 500/region by default => two 192-vCPU metal nodes per region
  q=$(gcloud compute regions describe "$r" --project "$PROJECT" --format=json 2>/dev/null |
      python3 -I -c "import json,sys
d=json.load(sys.stdin)
m=[q for q in d.get('quotas',[]) if q['metric']=='$family']
print('%d %d' % (m[0]['limit'], m[0]['usage']) if m else '')")
  if [ -n "$q" ] && [ -n "$vcpu" ]; then
    read -r lim use <<<"$q"
    need=$((vcpu * COUNT))
    if [ $((lim - use)) -lt "$need" ]; then
      echo "$z: quota $family $use/$lim, need $need more -> skip (request an increase or use another region)"; continue
    fi
  fi
  out=$(gcloud compute reservations create "$NAME" --project "$PROJECT" --zone "$z" \
        --machine-type "$TYPE" --vm-count "$COUNT" 2>&1)
  if [ $? -eq 0 ]; then
    echo "$z: RESERVED $COUNT x $TYPE as '$NAME'"
    echo "next: terraform apply -var zone=$z ; then scripts/find-capacity.sh --release $z"
    exit 0
  fi
  reason=$(echo "$out" | grep -oE "reason: [a-z_]+|ZONE_RESOURCE_POOL_EXHAUSTED[A-Z_]*|Quota '[A-Z0-9_]+' exceeded|does not exist|not supported[^.]*" | head -1)
  echo "$z: no (${reason:-$(echo "$out" | tail -1)})"
done
echo "no zone had capacity"; exit 1
