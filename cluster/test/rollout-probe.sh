#!/usr/bin/env bash
# Sample the same URL throughout an immediate Script deployment.
set -euo pipefail

probe_url=$1
work=$2
# Edge propagation is asynchronous. Allow at most 30 seconds of observed
# interruption across the rollout, including the requests that recover.
error_budget=30
settle_timeout=120
unavailable_since=-1
unavailable_seconds=0
failed_samples=0
successful_samples=0
stable=0
finished_at=-1

while true; do
    if [[ -f "$work/upgrade-finished" ]] && (( finished_at < 0 )); then
        finished_at=$SECONDS
    fi
    started_at=$SECONDS
    transfer_result=0
    : > "$work/probe-headers"
    code=$(curl -sS --max-time 8 --dump-header "$work/probe-headers" \
        --output "$work/probe-body" --write-out '%{http_code}' "$probe_url") || transfer_result=$?
    now=$SECONDS
    if (( transfer_result == 0 )) && [[ "$code" == 200 ]]; then
        response=$(<"$work/probe-body")
        case "$response" in
            module-v1|module-v2) ;;
            *)
                echo 'Worker rollout returned an unexpected response (HTTP 200)' >&2
                exit 1
                ;;
        esac
        successful_samples=$((successful_samples + 1))
        if (( unavailable_since >= 0 )); then
            unavailable_seconds=$((unavailable_seconds + now - unavailable_since))
            unavailable_since=-1
            echo "Worker rollout recovered (observed interruption: ${unavailable_seconds}s total)"
        fi
        if (( finished_at >= 0 )) && [[ "$response" == module-v2 ]]; then
            stable=$((stable + 1))
        else
            stable=0
        fi
    else
        stable=0
        failed_samples=$((failed_samples + 1))
        echo "::warning::Worker rollout sample failed (HTTP ${code:-unknown}, curl exit $transfer_result)"
        grep -i '^cf-ray:' "$work/probe-headers" || true
        # Authentication failures, redirects and other unexpected HTTP statuses
        # are not expected during deployment propagation.
        case "$code" in
            ""|000|200|404|5[0-9][0-9]) ;;
            *) exit 1 ;;
        esac
        if (( unavailable_since < 0 )); then
            unavailable_since=$started_at
        fi
    fi

    observed_seconds=$unavailable_seconds
    if (( unavailable_since >= 0 )); then
        observed_seconds=$((observed_seconds + now - unavailable_since))
    fi
    if (( observed_seconds >= error_budget )); then
        echo "Worker rollout exceeded the ${error_budget}s interruption budget" >&2
        exit 1
    fi
    if (( stable >= 3 )); then
        echo "Worker rollout converged: $successful_samples successful and $failed_samples failed samples; observed interruption ${observed_seconds}s"
        exit 0
    fi
    if (( finished_at >= 0 && now - finished_at >= settle_timeout )); then
        echo 'Worker rollout did not stabilize after the deployment completed' >&2
        exit 1
    fi
    sleep 2
done
