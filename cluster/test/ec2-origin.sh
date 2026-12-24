#!/usr/bin/env bash
# Sourced by workers-e2e.sh. Crossplane owns all AWS and DNS writes.
ec2_group=securitygroups.ec2.aws.m.upbound.io
ec2_rule=securitygrouprules.ec2.aws.m.upbound.io
ec2_instance=instances.ec2.aws.m.upbound.io
dns_record=records.dns.upjet-cloudflare.m.upbound.io

select_origin() {
    provision_origin=false
    if [[ -n "${MTLS_EC2_APPROVED_SHA:-}" ]]; then
        [[ "$MTLS_EC2_APPROVED_SHA" =~ ^[a-f0-9]{40}$ && "$MTLS_EC2_APPROVED_SHA" == "$PR_HEAD_SHA" ]] || return 1
        [[ "$AWS_ACCOUNT_ID" == 034489662075 && "$AWS_REGION" == us-east-2 ]] || return 1
        [[ "$CLOUDFLARE_TEST_ZONE_NAME" =~ ^[a-z0-9][a-z0-9.-]+[.][a-z]+$ ]] || return 1
        [[ "$GITHUB_RUN_ID" =~ ^[0-9]+$ && "$GITHUB_RUN_ATTEMPT" =~ ^[1-9][0-9]*$ ]] || return 1
        MTLS_TEST_HOST="mtls-$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT.$CLOUDFLARE_TEST_ZONE_NAME"
        provision_origin=true
    fi
    [[ "${MTLS_TEST_HOST:-}" =~ ^[a-z0-9][a-z0-9.-]+[.][a-z]+$ ]]
}

origin_network() {
    cat <<YAML
apiVersion: ec2.aws.m.upbound.io/v1beta1
kind: SecurityGroup
metadata: {name: origin}
spec:
  providerConfigRef: {kind: ProviderConfig, name: origin}
  forProvider:
    region: us-east-2
    vpcId: $vpc
    name: $run
    description: Temporary client certificate check
    tags: {Name: $run, TestRun: $run}
YAML
    local direction
    for direction in ingress egress; do
        cat <<YAML
---
apiVersion: ec2.aws.m.upbound.io/v1beta1
kind: SecurityGroupRule
metadata: {name: $direction}
spec:
  providerConfigRef: {kind: ProviderConfig, name: origin}
  forProvider:
    region: us-east-2
    type: $direction
    securityGroupIdRef: {name: origin}
    protocol: tcp
    fromPort: 443
    toPort: 443
    cidrBlocks: ["0.0.0.0/0"]
YAML
    done
}

origin_machine() {
    local ca data
    ca=$(openssl base64 -A -in "$work/root.pem") || return 1
    data=$(sed "s|@ROOT_B64@|$ca|g; s|@HOST@|$MTLS_TEST_HOST|g" cluster/test/origin-user-data.sh | openssl base64 -A) || return 1
    cat <<YAML
apiVersion: ec2.aws.m.upbound.io/v1beta1
kind: Instance
metadata: {name: origin}
spec:
  providerConfigRef: {kind: ProviderConfig, name: origin}
  forProvider:
    region: us-east-2
    subnetId: $subnet
    ami: $ami
    instanceType: t3.micro
    associatePublicIpAddress: true
    instanceInitiatedShutdownBehavior: terminate
    vpcSecurityGroupIdRefs: [{name: origin}]
    metadataOptions: {httpEndpoint: enabled, httpTokens: required, httpPutResponseHopLimit: 1}
    rootBlockDevice: {encrypted: true, deleteOnTermination: true, volumeType: gp3}
    tags: {Name: $run, TestRun: $run}
    volumeTags: {TestRun: $run}
    userDataBase64: "$data"
YAML
}

origin_dns() {
    cat <<YAML
apiVersion: dns.upjet-cloudflare.m.upbound.io/v1alpha1
kind: Record
metadata: {name: origin}
spec:
  providerConfigRef: {kind: ProviderConfig, name: e2e}
  forProvider:
    zoneId: "$zone_id"
    name: "$MTLS_TEST_HOST"
    type: A
    content: "$ip"
    ttl: 60
    proxied: false
YAML
}

origin_ready() {
    kubectl -n "$run" wait "$1" --for=condition=Ready --timeout=5m
    kubectl -n "$run" wait "$1" --for=condition=Synced --timeout=1m
}

origin_records() {
    curl -fsS --max-time 15 --config "$work/cloudflare-curl" \
        "https://api.cloudflare.com/client/v4/zones/$zone_id/dns_records?name=$MTLS_TEST_HOST" |
        jq -ce 'select(.success == true) | .result'
}

wait_origin_tls() {
    # Verify the public server chain and hostname, then require the server
    # to reject a request with no client certificate.
    python3 - "$MTLS_TEST_HOST" <<'PY'
import http.client
import ssl
import sys
import time

for attempt in range(60):
    conn = http.client.HTTPSConnection(sys.argv[1], timeout=5)
    try:
        conn.request("GET", "/peer-sha256")
        conn.getresponse()
        sys.exit("Origin accepted an anonymous request")
    except ssl.SSLError as err:
        if err.reason == "TLSV13_ALERT_CERTIFICATE_REQUIRED":
            break
    except OSError:
        pass
    finally:
        conn.close()
    time.sleep(5)
else:
    sys.exit("Origin did not present a valid public certificate and require mTLS")
PY
}

create_origin() {
    local region=us-east-2
    [[ "$(aws sts get-caller-identity --query Account --output text)" == "$AWS_ACCOUNT_ID" ]]
    vpc=$(aws ec2 describe-vpcs --filters Name=tag:Name,Values=hops-test --query 'Vpcs[].VpcId' --output json |
        jq -er 'select(length==1) | .[0]')
    subnet=$(aws ec2 describe-subnets --filters "Name=vpc-id,Values=$vpc" Name=tag:Name,Values=hops-test-public-a \
        --query 'Subnets[?MapPublicIpOnLaunch].SubnetId' --output json | jq -er 'select(length==1) | .[0]')
    ami=$(aws ssm get-parameter --region "$region" --name /aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64 \
        --query Parameter.Value --output text)
    [[ "$ami" =~ ^ami-[0-9a-f]+$ && "$subnet" =~ ^subnet-[0-9a-f]+$ && "$vpc" =~ ^vpc-[0-9a-f]+$ ]]
    zone_id=$(curl -fsS --max-time 15 --config "$work/cloudflare-curl" \
        "https://api.cloudflare.com/client/v4/zones?account.id=$account&name=$CLOUDFLARE_TEST_ZONE_NAME" |
        jq -er --arg zone "$CLOUDFLARE_TEST_ZONE_NAME" --arg account "$account" '
          select(.success and (.result|length)==1) | .result[0] |
          select(.name==$zone and .account.id==$account and .status=="active") | .id')
    [[ "$zone_id" =~ ^[a-f0-9]{32}$ ]]
    [[ "$(origin_records)" == '[]' ]] || { echo 'Test DNS name already in use' >&2; return 1; }
    echo "Temporary origin: DNS $MTLS_TEST_HOST in zone $zone_id and AWS tag TestRun=$run"

    install_provider provider-cloudflare-dns
    kubectl create -f - <<'YAML'
apiVersion: pkg.crossplane.io/v1
kind: Provider
metadata: {name: origin-ec2}
spec:
  package: xpkg.crossplane.io/crossplane-contrib/provider-aws-ec2:v2.10.0
YAML
    kubectl wait provider.pkg/origin-ec2 --for=condition=Healthy --timeout=5m
    kubectl wait "crd/$ec2_instance" "crd/$ec2_group" "crd/$ec2_rule" "crd/$dns_record" --for=condition=Established --timeout=2m
    # Only the restricted OIDC session is passed to the test controller.
    : "${ORIGIN_ACCESS_KEY_ID:?}" "${ORIGIN_SECRET_ACCESS_KEY:?}" "${ORIGIN_SESSION_TOKEN:?}"
    printf '[default]\naws_access_key_id = %s\naws_secret_access_key = %s\naws_session_token = %s\n' \
        "$ORIGIN_ACCESS_KEY_ID" "$ORIGIN_SECRET_ACCESS_KEY" "$ORIGIN_SESSION_TOKEN" |
        kubectl -n "$run" create secret generic origin-aws --from-file=creds=/dev/stdin
    unset ORIGIN_ACCESS_KEY_ID ORIGIN_SECRET_ACCESS_KEY ORIGIN_SESSION_TOKEN
    kubectl -n "$run" create -f - <<YAML
apiVersion: aws.m.upbound.io/v1beta1
kind: ProviderConfig
metadata: {name: origin}
spec:
  credentials:
    source: Secret
    secretRef: {namespace: $run, name: origin-aws, key: creds}
YAML
    published_origin=false
    manage_origin=true
    origin_network | kubectl -n "$run" create -f -
    origin_ready "$ec2_group/origin"
    origin_ready "$ec2_rule/egress"
    origin_ready "$ec2_rule/ingress"
    origin_machine | kubectl -n "$run" create -f -
    origin_ready "$ec2_instance/origin"
    ip=$(kubectl -n "$run" get "$ec2_instance/origin" -o json |
        jq -er '.status.atProvider.publicIp | select(type=="string" and length>0)')
    python3 -c 'import ipaddress,sys; sys.exit(not ipaddress.IPv4Address(sys.argv[1]).is_global)' "$ip"
    published_origin=true
    origin_dns | kubectl -n "$run" create -f -
    origin_ready "$dns_record/origin"
    origin_records | jq -e --arg ip "$ip" 'length==1 and .[0].type=="A" and .[0].proxied==false and .[0].content==$ip' >/dev/null
    wait_origin_tls
}

delete_origin() {
    if $published_origin; then
        # Allow cached answers to expire while this host still owns its IP.
        kubectl -n "$run" delete "$dns_record" origin --ignore-not-found --timeout=2m || return 1
        [[ "$(origin_records)" == '[]' ]] || { echo "Check DNS for $MTLS_TEST_HOST" >&2; return 1; }
        sleep 60
    fi
    kubectl -n "$run" delete "$ec2_instance" origin --ignore-not-found --timeout=4m || return 1
    kubectl -n "$run" delete "$ec2_rule" ingress egress --ignore-not-found --timeout=2m || return 1
    kubectl -n "$run" delete "$ec2_group" origin --ignore-not-found --timeout=2m || return 1
    local remaining
    remaining=$(aws ec2 describe-instances --filters "Name=tag:TestRun,Values=$run" \
        --query 'Reservations[].Instances[?State.Name!=`terminated`].InstanceId[]' --output json) || return 1
    [[ "$(jq length <<< "$remaining")" == 0 ]] || return 1
    remaining=$(aws ec2 describe-security-groups --filters "Name=tag:TestRun,Values=$run" \
        --query 'SecurityGroups[].GroupId' --output json) || return 1
    [[ "$(jq length <<< "$remaining")" == 0 ]] || return 1
    manage_origin=false
}
