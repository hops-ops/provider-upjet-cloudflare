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
        echo 400
    else
        local name=unrelated
        if [[ "$id" == "$first_id" ]]; then name="$run-g1"; fi
        jq -n --arg name "$name" --arg id "$id" '{success:true,result:{name:$name,id:$id}}' > "$work/certificate-response"
        echo 200
    fi
}

inventory_case=empty
certificate_request() {
    printf 'LIST %s\n' "$2" >> "$work/requests"
    case "$inventory_case" in
        denied) echo 403; return ;;
        present) jq -n --arg id "$first_id" '{success:true,result:[{id:$id}]}' > "$work/certificate-response" ;;
        previous|rotation)
            jq -n --arg name "$run-g1" --arg old_id "$first_id" --arg new_id "$second_id" \
                --rawfile old "$work/previous.pem" --rawfile current "$work/g1.pem" --arg mode "$inventory_case" '
                {success:true,result:[{id:$old_id,name:$name,certificates:$old}]} |
                if $mode=="rotation" then .result += [{id:$new_id,name:$name,certificates:$current}] else . end' \
                > "$work/certificate-response"
            ;;
        empty) echo '{"success":true,"result":[]}' > "$work/certificate-response" ;;
    esac
    echo 200
}

worker_removed=false
if recover_remote_mtls; then exit 1; fi
[[ ! -e "$work/requests" ]]

worker_removed=true
if recover_remote_mtls 2>/dev/null; then exit 1; fi
expected=$(printf 'GET %s\nGET %s\nDELETE %s\nGET %s\nLIST ?page=1&per_page=1000\nGET %s\nGET %s' \
    "$first_id" "$first_id" "$first_id" "$first_id" "$second_id" "$second_id")
[[ "$(cat "$work/requests")" == "$expected" ]]
[[ ! -e "$work/g1.id" && -s "$work/g2.id" && ! -e "$work/deleted-$second_id" ]]
inventory_case=present
if certificate_absent "$first_id"; then exit 1; fi
inventory_case=denied
if certificate_absent "$first_id" 2>/dev/null; then exit 1; fi

for generation in previous g1; do
    openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=$generation" \
        -keyout "$work/$generation.key" -out "$work/$generation.pem" >/dev/null 2>&1
done
inventory_case=previous
if recover_certificate_id g1; then exit 1; fi
[[ ! -e "$work/g1.id" ]]
inventory_case=rotation
recover_certificate_id g1
[[ "$(cat "$work/g1.id")" == "$second_id" ]]
echo 'mTLS API recovery waits for Worker deletion and verifies certificate ownership'
