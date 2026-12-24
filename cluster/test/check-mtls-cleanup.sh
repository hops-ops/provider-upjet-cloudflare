#!/usr/bin/env bash
set -euo pipefail

run=hops-cf-123-1
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
# shellcheck source=cluster/test/mtls-e2e.sh
source ./cluster/test/mtls-e2e.sh
first_id=0123456789abcdef0123456789abcdef
second_id=abcdef0123456789abcdef0123456789
printf '%s' "$first_id" > "$work/g1.id"
printf '%s' "$second_id" > "$work/g2.id"

delete_remote_worker() {
    [[ "$1" == "$probe" && "$worker_removed" == true ]]
}

certificate_http() {
    local id=$1 method=${2:-GET}
    printf '%s %s\n' "$method" "$id" >> "$work/requests"
    if [[ "$method" == DELETE ]]; then
        touch "$work/deleted-$id"
        echo 200
    elif [[ -e "$work/deleted-$id" ]]; then
        echo 404
    else
        local name=unrelated
        if [[ "$id" == "$first_id" ]]; then name="$run-g1"; fi
        jq -n --arg name "$name" '{success:true,result:{name:$name}}' > "$work/certificate-response"
        echo 200
    fi
}

worker_removed=false
if recover_remote_mtls; then exit 1; fi
[[ ! -e "$work/requests" ]]

worker_removed=true
if recover_remote_mtls 2>/dev/null; then exit 1; fi
[[ "$(cat "$work/requests")" == "$(printf 'GET %s\nDELETE %s\nGET %s\nGET %s' "$first_id" "$first_id" "$first_id" "$second_id")" ]]
[[ ! -e "$work/g1.id" && -s "$work/g2.id" && ! -e "$work/deleted-$second_id" ]]
echo 'mTLS API recovery waits for Worker deletion and verifies certificate ownership'
