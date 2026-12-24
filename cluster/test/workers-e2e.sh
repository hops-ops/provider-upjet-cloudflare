#!/usr/bin/env bash
# Use a disposable kind cluster and a dedicated Cloudflare account for live tests.
set -euo pipefail

: "${AWS_ACCOUNT_ID:?}" "${AWS_REGION:?}" "${PACKAGE_REGISTRY:?}" "${VERSION:?}"
: "${GITHUB_RUN_ID:?}"
run_worker_lifecycle=${RUN_WORKER_LIFECYCLE:-true}
[[ "$run_worker_lifecycle" == true || "$run_worker_lifecycle" == false ]]
run_resource_lifecycle=${RUN_RESOURCE_LIFECYCLE:-false}
[[ "$run_resource_lifecycle" == true || "$run_resource_lifecycle" == false ]]
groups=(config workers)
if $run_resource_lifecycle; then
    groups+=(zero connectivity r2 dns cloudflare account)
else
    # Certificate coverage belongs to the Worker suite.
    groups+=(mtls)
fi
package_name() {
    if [[ "$1" == config ]]; then
        echo provider-family-cloudflare
    else
        echo "provider-cloudflare-$1"
    fi
}

run_mtls_lifecycle=${RUN_MTLS_LIFECYCLE:-false}
[[ "$run_mtls_lifecycle" == true || "$run_mtls_lifecycle" == false ]]
# shellcheck source=cluster/test/ec2-origin.sh
source ./cluster/test/ec2-origin.sh
provision_origin=false
manage_origin=false
if $run_mtls_lifecycle; then
    [[ "$run_worker_lifecycle" == true && "$run_resource_lifecycle" == false ]]
    select_origin || { echo "Configure a test host or approve this exact head for temporary EC2" >&2; exit 1; }
fi
if $provision_origin; then groups+=(dns); fi

host="$AWS_ACCOUNT_ID.dkr.ecr.$AWS_REGION.amazonaws.com"
prefix="${PACKAGE_REGISTRY#"$host/"}"
[[ "$prefix" =~ ^hops-e2e/provider-upjet-cloudflare/$GITHUB_RUN_ID-[1-9][0-9]*(-resources)?$ ]]
run="hops-cf-${prefix##*/}"
artifact_suffix=""
if [[ "$prefix" == *-resources ]]; then
    artifact_suffix="-resources"
fi
target="$run-target"
caller="$run-caller"

work=$(mktemp -d)
chmod 700 "$work"
export AWS_PAGER="" AWS_REGION DOCKER_CONFIG="$work/docker" KUBECONFIG="$work/kubeconfig"
mkdir -p "$DOCKER_CONFIG"
repositories=()
cluster_created=false
manage_workers=false
manage_mtls=false
# shellcheck source=cluster/test/mtls-e2e.sh
source ./cluster/test/mtls-e2e.sh

cloudflare_request() {
    local method=$1 path=$2
    curl --silent --show-error --max-time 15 --config "$work/cloudflare-curl" \
        --request "$method" --output "$work/cloudflare-response" --write-out '%{http_code}' \
        "$cloudflare_api${path:+/$path}"
}

remote_absent() {
    local code
    code=$(cloudflare_request GET "$1/settings") || return 1
    [[ "$code" == 404 ]] ||
        { [[ "$code" == 400 ]] && jq -e 'any(.errors[]?; .code == 10007)' "$work/cloudflare-response" >/dev/null; }
}

wait_remote_absent() {
    local name=$1
    for _ in {1..12}; do
        if remote_absent "$name"; then
            return 0
        fi
        sleep 5
    done
    echo "Cloudflare did not confirm deletion of $name" >&2
    return 1
}

# Used by the EXIT trap and its mTLS recovery path.
# shellcheck disable=SC2329
delete_remote_worker() {
    local name=$1 code
    if remote_absent "$name"; then return 0; fi
    code=$(cloudflare_request DELETE "$name") || return 1
    if [[ "$code" != 200 && "$code" != 202 && "$code" != 204 && "$code" != 404 ]]; then
        echo "Fallback deletion of $name returned HTTP $code" >&2
    fi
    wait_remote_absent "$name"
}

delete_managed_workers() {
    # Disable the test endpoints before deleting the callers and their target.
    kubectl -n "$run" delete "$endpoints" "$caller" "$target" --ignore-not-found --timeout=2m &&
        kubectl -n "$run" delete "$scripts" "$caller" --ignore-not-found --timeout=2m &&
        kubectl -n "$run" delete "$scripts" "$target" --ignore-not-found --timeout=2m
}

# Invoked by the parent shell EXIT trap.
# shellcheck disable=SC2329
cleanup() {
    local result=$? name repo recover_mtls=false
    trap - EXIT
    set +e
    if [[ -n "${worker_test_pid:-}" ]]; then
        kill "$worker_test_pid" 2>/dev/null
        wait "$worker_test_pid" 2>/dev/null
    fi
    if $manage_mtls && ! delete_mtls_resources; then
        result=1
        recover_mtls=true
    fi
    if $manage_origin; then
        delete_origin || { echo "Recover test DNS $MTLS_TEST_HOST in zone $zone_id before releasing the AWS origin tagged TestRun=$run" >&2; result=1; }
    fi
    if $manage_workers; then
        if (( result != 0 )); then
            kubectl get providers
            kubectl -n "$run" get "$scripts,$endpoints"
            delete_managed_workers
        fi
        for name in "$caller" "$target"; do
            if ! remote_absent "$name"; then
                # The suite still fails if Crossplane leaves an orphan. Restrict
                # fallback cleanup to names confirmed absent before testing.
                result=1
                delete_remote_worker "$name"
            fi
        done
    fi
    if $cluster_created && kind delete cluster --name "$run"; then
        cluster_created=false
    fi
    if $cluster_created; then result=1; fi
    if $recover_mtls; then
        if $cluster_created || ! recover_remote_mtls; then
            report_mtls_recovery
        fi
    fi
    for repo in "${repositories[@]}"; do
        aws ecr delete-repository --repository-name "$repo" --force >/dev/null || result=1
    done
    rm -rf "$work"
    exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

for group in "${groups[@]}"; do
    package=$(package_name "$group")
    repo="$prefix/$package"
    aws ecr create-repository --repository-name "$repo" --image-tag-mutability IMMUTABLE >/dev/null
    repositories+=("$repo")
done
aws ecr get-login-password | jq -Rs --arg host "$host"     '{auths: {($host): {auth: ("AWS:" + rtrimstr("\n") | @base64)}}}' > "$DOCKER_CONFIG/config.json"
for group in "${groups[@]}"; do
    package=$(package_name "$group")
    crossplane xpkg push -f "packages/xpkg-$group-amd64$artifact_suffix/$package-$VERSION.xpkg" \
        "$PACKAGE_REGISTRY/$package:$VERSION"
done

publish_bundle() (
    set -euo pipefail
    local release=$1
    mkdir -p "$work/$release/public"
    cd "$work/$release"
    if [[ "$release" == caller ]]; then
        cat > worker.js <<'JS'
export default {
  fetch(request, env) {
    return env.CALLBACK.fetch(request)
  }
}
JS
        printf '%s\n' '{"schemaVersion":1,"mainModule":"worker.js","modules":[{"name":"worker.js","contentType":"application/javascript+module"}]}' > worker-artifact.json
        tar -czf bundle.tgz worker-artifact.json worker.js
    else
        printf 'export const version = "%s"\n' "$release" > version.js
        cat > worker.js <<'JS'
import { version } from "./version.js"
export default {
  fetch() {
    return new Response("module-" + version, { headers: { "Cache-Control": "no-store" } })
  }
}
JS
        printf 'asset-%s' "$release" > public/test.txt
        printf '%s\n' '{"schemaVersion":1,"mainModule":"worker.js","modules":[{"name":"worker.js","contentType":"application/javascript+module"},{"name":"version.js","contentType":"application/javascript+module"}],"assets":"public"}' > worker-artifact.json
        tar -czf bundle.tgz worker-artifact.json worker.js version.js public
    fi
    oras push --artifact-type application/vnd.gitkb.cloudflare.worker.v1 \
        "$PACKAGE_REGISTRY/bundles:$release" \
        bundle.tgz:application/vnd.gitkb.cloudflare.worker.bundle.v1.tar+gzip >&2
    local digest
    digest=$(oras resolve "$PACKAGE_REGISTRY/bundles:$release")
    [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]]
    printf '%s@%s\n' "$PACKAGE_REGISTRY/bundles" "$digest"
)

cluster_created=true
kind create cluster --name "$run" --wait 3m
helm install crossplane crossplane --repo https://charts.crossplane.io/stable --version 2.4.3 \
    --namespace crossplane-system --create-namespace --wait --timeout 5m
kubectl wait --for=condition=Established --timeout=60s crd/providers.pkg.crossplane.io

create_registry_secret() {
    kubectl -n "$1" create secret generic ecr-pull \
        --type=kubernetes.io/dockerconfigjson \
        --from-file=.dockerconfigjson="$DOCKER_CONFIG/config.json"
}

render() {
    python3 "$(dirname "$0")/render.py" "$@"
}

install_provider() {
    local package=$1
    render provider "package=$package" "image=$PACKAGE_REGISTRY/$package:$VERSION" | kubectl apply -f -
    kubectl wait "provider.pkg/hops-ops-$package" --for=condition=Healthy --timeout=5m
}

create_registry_secret crossplane-system
for group in "${groups[@]}"; do
    install_provider "$(package_name "$group")"
done
kubectl create namespace "$run"
if ! $run_resource_lifecycle; then
    prepare_mtls
fi

if ! $run_worker_lifecycle && ! $run_resource_lifecycle; then
    echo 'Verified family, Workers and mTLS packages plus local certificate issuance.'
    exit 0
fi

: "${CLOUDFLARE_TEST_ACCOUNT_ID:?}" "${CLOUDFLARE_TEST_WORKERS_SUBDOMAIN:?}"
# Keep credentials on disk with restrictive permissions and out of command
# arguments, environment exports, and diagnostic output.
umask 077
account="$CLOUDFLARE_TEST_ACCOUNT_ID"
subdomain="$CLOUDFLARE_TEST_WORKERS_SUBDOMAIN"
[[ "$account" =~ ^[a-f0-9]{32}$ ]]
[[ "$subdomain" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]]
if [[ ! "${CLOUDFLARE_TEST_API_TOKEN:-}" =~ ^[a-zA-Z0-9_-]+$ ]]; then
    echo 'Configure CLOUDFLARE_TEST_API_TOKEN in the cloudflare-e2e environment' >&2
    exit 1
fi
cloudflare_api="https://api.cloudflare.com/client/v4/accounts/$account/workers/scripts"
jq -nc '{api_token: env.CLOUDFLARE_TEST_API_TOKEN}' > "$work/credentials.json"
printf 'header = "Authorization: Bearer %s"\n' "$CLOUDFLARE_TEST_API_TOKEN" > "$work/cloudflare-curl"
unset CLOUDFLARE_TEST_API_TOKEN
[[ "$(cloudflare_request GET '')" == 200 ]]
jq -e '.success == true' "$work/cloudflare-response" >/dev/null
if $run_worker_lifecycle && { ! remote_absent "$target" || ! remote_absent "$caller"; }; then
    echo "Could not confirm both test Worker names are unused" >&2
    exit 1
fi

create_registry_secret "$run"
kubectl -n "$run" create secret generic cloudflare --from-file=credentials="$work/credentials.json"
render provider-config "namespace=$run" | kubectl apply -f -

if ! $run_worker_lifecycle; then
    python3 "$(dirname "$0")/resources-e2e.py" "$run" "$work/credentials.json" "$account" "$subdomain"
    exit 0
fi

scripts=scripts.workers.upjet-cloudflare.m.upbound.io
endpoints=scriptsubdomains.workers.upjet-cloudflare.m.upbound.io
manage_workers=true

schema=$(kubectl get crd "$scripts" -o json | jq -ce '
    .spec.versions[] | select(.name == "v1alpha1") |
    .schema.openAPIV3Schema.properties.spec.properties
')
artifact_enabled=false
service_ref_enabled=false
if jq -e 'has("artifact")' <<< "$schema" >/dev/null; then
    artifact_enabled=true
    repo="$prefix/bundles"
    aws ecr create-repository --repository-name "$repo" --image-tag-mutability IMMUTABLE >/dev/null
    repositories+=("$repo")
    bundle_v1=$(publish_bundle v1)
    bundle_v2=$(publish_bundle v2)
    bundle_caller=$(publish_bundle caller)
    [[ "$bundle_v1" != "$bundle_v2" ]]
fi
if jq -e '.forProvider.properties.bindings.items.properties | has("serviceRef")' <<< "$schema" >/dev/null; then
    service_ref_enabled=true
fi
echo "Worker test capabilities: artifact=$artifact_enabled serviceRef=$service_ref_enabled"

apply_script() {
    local name=$1 release=$2 ref="" source=""
    if $artifact_enabled; then
        case "$release" in
            v1) ref=$bundle_v1 ;;
            v2) ref=$bundle_v2 ;;
            caller) ref=$bundle_caller ;;
        esac
    elif [[ "$name" == "$caller" ]]; then
        source='export default { fetch(request, env) { return env.CALLBACK.fetch(request) } }'
    else
        source=$(printf 'export default { fetch() { return new Response("module-%s", { headers: { "Cache-Control": "no-store" } }) } }' "$release")
    fi

    # Older provider versions use inline source or a literal service name.
    render "workers/${name#"$run-"}" "namespace=$run" "account=$account" "ref=$ref" |
        jq --arg source "$source" --argjson serviceRef "$service_ref_enabled" '
            if .spec.artifact.ref == "" then
                del(.spec.artifact) |
                .spec.forProvider += {
                    content: $source, mainModule: "worker.js", contentType: "application/javascript+module"
                }
            else . end |
            if ($serviceRef | not) and .spec.forProvider.bindings then
                .spec.forProvider.bindings[0] |= (.service = .serviceRef.name | del(.serviceRef))
            else . end
        ' | kubectl apply -f -
    if $artifact_enabled; then
        kubectl -n "$run" wait "$scripts/$name" \
            --for="jsonpath={.status.resolvedArtifactDigest}=${ref##*@}" --timeout=4m
    fi
    kubectl -n "$run" wait "$scripts/$name" --for=condition=Ready --timeout=4m
    kubectl -n "$run" wait "$scripts/$name" --for=condition=Synced --timeout=4m
}

enable_endpoint() {
    local name=$1
    render workers/subdomain "namespace=$run" "account=$account" "name=$name" | kubectl apply -f -
    kubectl -n "$run" wait "$endpoints/$name" --for=condition=Ready --timeout=4m
    kubectl -n "$run" wait "$endpoints/$name" --for=condition=Synced --timeout=4m
}

expect_http() {
    local name=$1 path=$2 expected=$3 actual
    for _ in {1..24}; do
        # Cloudflare's edge can lag the API and uses URL-based cache keys.
        actual=$(curl -fsS --max-time 8 "https://$name.$subdomain.workers.dev$path?e2e=$RANDOM") || actual=""
        if [[ "$actual" == "$expected" ]]; then
            echo "Verified $name$path returned $expected"
            return 0
        fi
        sleep 5
    done
    echo "Expected $name$path to return $expected" >&2
    return 1
}

check_release() {
    local release=$1
    expect_http "$caller" /module "module-$release"
    expect_http "$target" /module "module-$release"
    if $artifact_enabled; then
        expect_http "$target" /test.txt "asset-$release"
    fi
}

# Run the public Worker fixture in a separate shell so a failed assertion
# still allows independent resource cases to report their results.
(
    trap - EXIT INT TERM
    trap 'if [[ -n "${probe_pid:-}" ]]; then kill "$probe_pid" 2>/dev/null || true; wait "$probe_pid" 2>/dev/null || true; fi' EXIT
    apply_script "$target" v1
    apply_script "$caller" caller
    enable_endpoint "$target"
    enable_endpoint "$caller"
    check_release v1

    # Wait for a stable endpoint before measuring availability during the upgrade.
    # Use a fixed URL and a no-store response to avoid measuring first-use edge
    # propagation or a cached response as a deployment outage.
    probe_url="https://$caller.$subdomain.workers.dev/module?e2e=availability-$run"
    stable=0
    for _ in {1..30}; do
        response=$(curl -fsS --max-time 8 "$probe_url") || response=""
        if [[ "$response" == module-v1 ]]; then
            stable=$((stable + 1))
            if (( stable >= 3 )); then
                break
            fi
        else
            stable=0
        fi
        sleep 3
    done
    if (( stable < 3 )); then
        echo 'Caller did not reach a stable baseline for the rollout probe' >&2
        exit 1
    fi
    # Both versions are valid while the edge converges. Sample continuously
    # and require bounded recovery followed by stable v2 responses.
    bash "$(dirname "$0")/rollout-probe.sh" "$probe_url" "$work" &
    probe_pid=$!
    apply_script "$target" v2
    check_release v2
    touch "$work/upgrade-finished"
    probe_result=0
    wait "$probe_pid" || probe_result=$?
    unset probe_pid

    echo 'Restarting the Workers controller before rollback'
    controller=$(kubectl -n crossplane-system get deployments -o json | jq -er '
        [.items[] | select(any(.metadata.ownerReferences[]?; .kind == "ProviderRevision" and
          (.name | startswith("hops-ops-provider-cloudflare-workers-")))) | .metadata.name]
        | if length == 1 then .[0] else error("Expected one Workers controller deployment") end
    ')
    kubectl -n crossplane-system rollout restart "deployment/$controller"
    kubectl -n crossplane-system rollout status "deployment/$controller" --timeout=3m
    check_release v2
    apply_script "$target" v1
    check_release v1

    if jq -e '.forProvider.properties.placement.properties | has("target")' <<< "$schema" >/dev/null; then
        wait_placement() {
            local expected=$1
            for _ in {1..30}; do
                if [[ "$(cloudflare_request GET "$target/settings")" == 200 ]] &&
                    jq -e --arg expected "$expected" '
                        (.result.placement.mode // "") == $expected and
                        ($expected == "" or any(.result.placement.target[]?; .region == "aws:us-east-1") or
                          .result.placement.region == "aws:us-east-1")
                    ' "$work/cloudflare-response" >/dev/null; then
                    echo "Verified Worker placement mode '${expected:-off}'"
                    return 0
                fi
                sleep 5
            done
            echo "Worker placement did not converge to '$expected'" >&2
            jq -c '{placement: .result.placement, errors: [.errors[]? | .code]}' "$work/cloudflare-response" >&2
            return 1
        }
        kubectl -n "$run" patch "$scripts" "$target" --type merge -p \
            '{"spec":{"forProvider":{"placement":{"mode":"targeted","target":[{"region":"aws:us-east-1"}]}}}}'
        wait_placement targeted
        check_release v1
        kubectl -n "$run" patch "$scripts" "$target" --type merge -p \
            '{"spec":{"forProvider":{"placement":null}}}'
        wait_placement ""
        check_release v1
    fi
    exit "$probe_result"

) &
worker_test_pid=$!
worker_result=0
wait "$worker_test_pid" || worker_result=$?
unset worker_test_pid
if (( worker_result != 0 )); then
    echo "Public Worker lifecycle failed (exit $worker_result)" >&2
fi

if ! $run_mtls_lifecycle; then
    echo 'Live Cloudflare mTLS rotation was not requested.'
elif (( worker_result != 0 )); then
    echo 'Skipped live Cloudflare mTLS rotation after the Worker lifecycle failure.' >&2
else
    if $provision_origin; then create_origin; fi
    test_mtls_rotation
    if $manage_origin; then delete_origin; fi
fi

# Artifact deletion must work after the upload credentials have been removed.
if $artifact_enabled; then
    kubectl -n "$run" delete secret ecr-pull || worker_result=1
fi
delete_managed_workers || worker_result=1
wait_remote_absent "$caller" || worker_result=1
wait_remote_absent "$target" || worker_result=1

if $run_resource_lifecycle; then
    resource_result=0
    python3 "$(dirname "$0")/resources-e2e.py" "$run" "$work/credentials.json" "$account" "$subdomain" || resource_result=$?
    if (( resource_result != 0 )); then
        exit "$resource_result"
    fi
fi
exit "$worker_result"
