#!/usr/bin/env bash
# Exercise activation, manifests, bootstrap and teardown with no cloud calls.
set -euo pipefail
source ./cluster/test/ec2-origin.sh
AWS_ACCOUNT_ID=034489662075
AWS_REGION=us-east-2
GITHUB_RUN_ID=123
GITHUB_RUN_ATTEMPT=4
PR_HEAD_SHA=0123456789abcdef0123456789abcdef01234567
CLOUDFLARE_TEST_ZONE_NAME=example.invalid
MTLS_TEST_HOST=existing.example.invalid
MTLS_EC2_APPROVED_SHA=''
select_origin
[[ "$provision_origin" == false ]]
MTLS_EC2_APPROVED_SHA=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
if select_origin; then exit 1; fi
MTLS_EC2_APPROVED_SHA=$PR_HEAD_SHA
if AWS_REGION=us-west-2 select_origin; then exit 1; fi
if CLOUDFLARE_TEST_ZONE_NAME='bad;input' select_origin; then exit 1; fi
select_origin
[[ "$provision_origin" == true && "$MTLS_TEST_HOST" == mtls-123-4.example.invalid ]]

work=$(mktemp -d)
trap 'rm "$work/root.pem" "$work/bootstrap" "$work/deletes" 2>/dev/null || true; rmdir "$work"' EXIT
run=hops-cf-123-4
vpc='vpc-123'
subnet='subnet-123'
ami='ami-123'
ip=192.0.2.1
zone_id=0123456789abcdef0123456789abcdef
echo 'test-public-ca' > "$work/root.pem"
origin_network | yq -o=json | jq -se '
    length == 3 and .[0].spec.forProvider.vpcId == "vpc-123" and
    (.[1:] | map(.spec.forProvider.type) == ["ingress","egress"]) and
    all(.[1:][].spec.forProvider; .fromPort == 443 and .toPort == 443 and .protocol == "tcp")' >/dev/null
machine=$(origin_machine | yq -o=json)
jq -e '.spec.forProvider |
    .instanceType=="t3.micro" and .metadataOptions.httpTokens=="required" and
    .instanceInitiatedShutdownBehavior=="terminate" and .rootBlockDevice.deleteOnTermination and
    .rootBlockDevice.encrypted and .keyName==null and .iamInstanceProfile==null and
    .vpcSecurityGroupIdRefs==[{"name":"origin"}]' <<< "$machine" >/dev/null
jq -r '.spec.forProvider.userDataBase64' <<< "$machine" | openssl base64 -d -A > "$work/bootstrap"
bash -n "$work/bootstrap"
grep -q '^shutdown -h +55$' "$work/bootstrap"
grep -q '^https://mtls-123-4.example.invalid {' "$work/bootstrap"
grep -q 'mode require_and_verify' "$work/bootstrap"
if grep -Eq '@HOST@|@ROOT_B64@|PRIVATE KEY|aws_secret_access_key' "$work/bootstrap"; then exit 1; fi
origin_dns | yq -o=json | jq -e '.spec.forProvider |
    .type=="A" and .content=="192.0.2.1" and .name=="mtls-123-4.example.invalid" and .proxied==false' >/dev/null

# Replace the CLI calls in this test process only.
kubectl() { echo "$4" >> "$work/deletes"; }
aws() { echo '[]'; }
origin_records() { echo "$records"; }
published_origin=true
sleep() { echo "ttl-$1" >> "$work/deletes"; }
records='[{}]'
if delete_origin 2>/dev/null; then exit 1; fi
[[ "$(cat "$work/deletes")" == "$dns_record" ]]
: > "$work/deletes"
records='[]'
delete_origin
[[ "$(cat "$work/deletes")" == "$(printf '%s\n' "$dns_record" ttl-60 "$ec2_instance" "$ec2_rule" "$ec2_group")" ]]
: > "$work/deletes"
published_origin=false
origin_records() { echo 'unexpected DNS call' >> "$work/deletes"; return 1; }
delete_origin
[[ "$(cat "$work/deletes")" == "$(printf '%s\n' "$ec2_instance" "$ec2_rule" "$ec2_group")" ]]
echo 'Origin opt-in, manifests and cleanup order passed'
