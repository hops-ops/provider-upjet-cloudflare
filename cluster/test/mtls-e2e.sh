#!/usr/bin/env bash
# Sourced by workers-e2e.sh. All Kubernetes operations use its disposable kind cluster.
certificates=certificates.mtls.upjet-cloudflare.m.upbound.io
probe="$run-mtls"

issue_certificate() {
    local name=$1 issuer=$2 usage=$3 is_ca=false dns='[]'
    if [[ "$name" == root ]]; then is_ca=true; fi
    if [[ "$name" == server ]]; then dns='[mtls-origin]'; fi
    kubectl -n "$run" create -f - <<YAML
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: $name
spec:
  secretName: $name
  commonName: $name
  isCA: $is_ca
  dnsNames: $dns
  duration: 24h
  renewBefore: 1h
  privateKey:
    algorithm: RSA
    size: 2048
    encoding: PKCS8
  usages: [$usage]
  issuerRef:
    name: $issuer
    kind: Issuer
YAML
    kubectl -n "$run" wait "certificates.cert-manager.io/$name" --for=condition=Ready --timeout=2m
    kubectl -n "$run" get secret "$name" -o jsonpath='{.data.tls\.crt}' | base64 -d > "$work/$name.pem"
}

# The public chain may be inline. The corresponding key always stays in the Secret.
certificate_manifest() {
    local generation=$1 account_id=$2
    jq -n --arg ns "$run" --arg generation "$generation" --arg account "$account_id" \
        --rawfile pem "$work/$generation.pem" '
        {apiVersion:"mtls.upjet-cloudflare.m.upbound.io/v1alpha1",kind:"Certificate",
         metadata:{namespace:$ns,name:$generation},
         spec:{providerConfigRef:{kind:"ProviderConfig",name:"e2e"},
               forProvider:{accountId:$account, name:($ns+"-"+$generation), ca:false,
                            privateKeySecretRef:{name:$generation,key:"tls.key"}}}} |
        .spec.forProvider += (if $generation=="g1" then {certificates:$pem}
                              else {certificatesSecretRef:{name:$generation,key:"tls.crt"}} end)'
}

prepare_mtls() {
    helm install cert-manager oci://quay.io/jetstack/charts/cert-manager --version v1.22.0 \
        --namespace cert-manager --create-namespace --set crds.enabled=true --wait --wait-for-jobs --timeout 5m
    kubectl wait "crd/$certificates" --for=condition=Established --timeout=60s
    kubectl -n "$run" create -f - <<'YAML'
apiVersion: cert-manager.io/v1
kind: Issuer
metadata:
  name: bootstrap
spec:
  selfSigned: {}
YAML
    issue_certificate root bootstrap 'cert sign, crl sign'
    kubectl -n "$run" create -f - <<'YAML'
apiVersion: cert-manager.io/v1
kind: Issuer
metadata:
  name: signing
spec:
  ca:
    secretName: root
YAML
    local generation
    for generation in g1 g2; do
        issue_certificate "$generation" signing 'digital signature, client auth'
        openssl verify -purpose sslclient -CAfile "$work/root.pem" "$work/$generation.pem"
        # Use server admission on the installed branch CRD without a Cloudflare credential.
        certificate_manifest "$generation" 00000000000000000000000000000000 |
            kubectl create --dry-run=server -f - -o json |
            jq -e --arg gen "$generation" '.spec.forProvider |
              if $gen=="g1" then has("certificates") else .certificatesSecretRef.key=="tls.crt" end' >/dev/null
    done
    if certificate_manifest g2 00000000000000000000000000000000 |
        jq '.spec.forProvider.certificates="conflicting"' |
        kubectl create --dry-run=server -f - >"$work/admission" 2>&1; then
        echo 'Conflicting chain sources passed admission' >&2
        return 1
    fi
    grep -q 'certificatesSecretRef conflicts with inline certificates' "$work/admission"
    [[ "$(leaf_digest g1)" != "$(leaf_digest g2)" ]]
    issue_certificate server signing 'digital signature, server auth'
    helm install mtls-origin ./cluster/test/mtls-origin --namespace "$run" --wait --timeout 3m
    kubectl -n "$run" create configmap handshake --from-file=cluster/test/mtls-handshake.py
    kubectl -n "$run" create -f - <<'YAML'
apiVersion: v1
kind: Pod
metadata:
  name: handshake
spec:
  automountServiceAccountToken: false
  restartPolicy: Never
  activeDeadlineSeconds: 120
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: handshake
      image: python:3.13-alpine@sha256:2dafa4c95926379dcc636436837cce19e084c7c42cf65f141e011529febca06e
      command: [python, /test/mtls-handshake.py]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: [ALL]}
      volumeMounts:
        - {name: test, mountPath: /test, readOnly: true}
        - {name: tls, mountPath: /tls, readOnly: true}
  volumes:
    - name: test
      configMap: {name: handshake}
    - name: tls
      projected:
        sources:
          - secret:
              name: server
              items:
                - {key: ca.crt, path: ca/ca.crt}
          - secret:
              name: g1
              items:
                - {key: tls.crt, path: g1/tls.crt}
                - {key: tls.key, path: g1/tls.key}
          - secret:
              name: g2
              items:
                - {key: tls.crt, path: g2/tls.crt}
                - {key: tls.key, path: g2/tls.key}
YAML
    kubectl -n "$run" wait pod/handshake --for=jsonpath='{.status.phase}'=Succeeded --timeout=150s ||
        { kubectl -n "$run" logs handshake; return 1; }
    kubectl -n "$run" logs handshake
}

leaf_digest() {
    openssl x509 -in "$work/$1.pem" -outform DER | openssl dgst -sha256 -r | cut -d' ' -f1
}

# Use direct deletion only in recovery after the provider is stopped.
certificate_http() {
    local id=$1 method=${2:-GET}
    [[ "$id" =~ ^[a-fA-F0-9-]{32,36}$ ]] || return 1
    certificate_request "$method" "/$id"
}

certificate_request() {
    local method=$1 suffix=$2
    curl --silent --show-error --max-time 15 --config "$work/cloudflare-curl" \
        --request "$method" --output "$work/certificate-response" --write-out '%{http_code}' \
        "https://api.cloudflare.com/client/v4/accounts/$account/mtls_certificates$suffix"
}

certificate_inventory() {
    local key=$1 value=$2 code page count pages
    for page in {1..10}; do
        code=$(certificate_request GET "?page=$page&per_page=1000") || return 1
        if [[ "$code" != 200 ]]; then
            echo "Could not list mTLS certificates (HTTP $code)" >&2
            return 1
        fi
        count=$(jq -er '
            select(.success == true and (.result | type) == "array") |
            select(all(.result[]; (.id | type) == "string")) |
            .result | length' "$work/certificate-response") || return 1
        jq -c --arg key "$key" --arg value "$value" \
            '.result[] | select(.[$key] == $value)' "$work/certificate-response" || return 1
        pages=$(jq -r '.result_info.total_pages // empty' "$work/certificate-response") || return 1
        if [[ "$pages" =~ ^[0-9]+$ ]]; then
            if (( page >= pages )); then return 0; fi
        elif (( count < 1000 )); then
            return 0
        fi
    done
    echo 'Could not verify mTLS certificate absence within 10 inventory pages' >&2
    return 1
}

certificate_absent() {
    local id=$1 code matches
    code=$(certificate_http "$id") || return 1
    if [[ "$code" == 404 ]]; then return 0; fi
    if [[ "$code" == 200 ]] && jq -e --arg id "$id" \
        '.success == true and .result.id == $id' "$work/certificate-response" >/dev/null; then
        return 1
    fi
    # The detail endpoint can return other responses after deletion. Require a
    # successful inventory lookup before treating such a response as absence.
    matches=$(certificate_inventory id "$id") || return 1
    [[ -z "$matches" ]]
}

capture_certificate_id() {
    local generation=$1 id
    id=$(kubectl -n "$run" get "$certificates/$generation" --ignore-not-found -o json |
        jq -r '.metadata.annotations["crossplane.io/external-name"] // empty') || return 1
    [[ "$id" =~ ^[a-fA-F0-9-]{32,36}$ ]] || return 1
    printf '%s' "$id" > "$work/$generation.id"
}

wait_certificate_absent() {
    local generation=$1 id
    id=$(cat "$work/$generation.id") || return 1
    for _ in {1..12}; do
        if certificate_absent "$id"; then
            rm -f "$work/$generation.id" "$work/$generation.pending"
            return
        fi
        sleep 5
    done
    echo "Could not confirm deletion of $run-$generation ($id)" >&2
    return 1
}

delete_certificate() {
    local generation=$1
    kubectl -n "$run" delete "$certificates" "$generation" --ignore-not-found --timeout=3m || return 1
    if [[ -s "$work/$generation.id" ]]; then
        wait_certificate_absent "$generation"
    else
        [[ ! -e "$work/$generation.pending" ]]
    fi
}

delete_mtls_resources() {
    local generation result=0
    for generation in g1 g2; do
        if [[ ! -s "$work/$generation.id" ]]; then
            capture_certificate_id "$generation" || true
        fi
    done
    kubectl -n "$run" delete "$endpoints" "$probe" --ignore-not-found --timeout=2m &&
        kubectl -n "$run" delete "$scripts" "$probe" --ignore-not-found --timeout=2m &&
        wait_remote_absent "$probe" || return 1
    delete_certificate g1 || result=1
    delete_certificate g2 || result=1
    return "$result"
}

recover_certificate_id() {
    local generation=$1 records expected digest record id match=""
    records=$(certificate_inventory name "$run-$generation") || return 1
    if [[ -z "$records" ]]; then
        rm -f "$work/$generation.pending"
        return
    fi
    expected=$(leaf_digest "$generation") || return 1
    while IFS= read -r record; do
        digest=$(jq -r '.certificates // empty' <<< "$record" |
            openssl x509 -outform DER 2>/dev/null | openssl dgst -sha256 -r | cut -d' ' -f1) || continue
        [[ "$digest" == "$expected" ]] || continue
        id=$(jq -er '.id | select(test("^[a-fA-F0-9-]{32,36}$"))' <<< "$record") || return 1
        [[ -z "$match" ]] || return 1
        match=$id
    done <<< "$records"
    # An earlier job attempt can reuse this name, so require the current leaf too.
    [[ -n "$match" ]] || return 1
    printf '%s' "$match" > "$work/$generation.id"
}

recover_remote_mtls() {
    # The probe name was confirmed unused before this run created it.
    delete_remote_worker "$probe" || return 1
    local generation id code result=0
    for generation in g1 g2; do
        [[ -e "$work/$generation.pending" || -s "$work/$generation.id" ]] || continue
        if [[ ! -s "$work/$generation.id" ]] && ! recover_certificate_id "$generation"; then
            result=1
            continue
        fi
        [[ -s "$work/$generation.id" ]] || continue
        id=$(cat "$work/$generation.id")
        if certificate_absent "$id"; then
            rm -f "$work/$generation.id" "$work/$generation.pending"
            continue
        fi
        code=$(certificate_http "$id")
        if [[ "$code" != 200 ]] || ! jq -e --arg name "$run-$generation" --arg id "$id" \
            '.success and .result.name == $name and .result.id == $id' "$work/certificate-response" >/dev/null; then
            echo "Could not verify ownership of certificate $run-$generation ($id)" >&2
            result=1
            continue
        fi
        certificate_http "$id" DELETE >/dev/null
        wait_certificate_absent "$generation" || result=1
    done
    return "$result"
}

report_mtls_recovery() {
    local generation
    echo "Verify removal of test Worker $probe before deleting its certificates." >&2
    for generation in g1 g2; do
        if [[ -s "$work/$generation.id" ]]; then
            echo "Check test certificate $run-$generation ($(cat "$work/$generation.id"))" >&2
        else
            echo "Check test certificate $run-$generation by name" >&2
        fi
    done
}

bind_certificate() {
    local generation=$1 id
    touch "$work/$generation.pending"
    certificate_manifest "$generation" "$account" | kubectl create -f -
    kubectl -n "$run" wait "$certificates/$generation" --for=condition=Ready --timeout=4m
    kubectl -n "$run" wait "$certificates/$generation" --for=condition=Synced --timeout=1m
    capture_certificate_id "$generation"
    id=$(cat "$work/$generation.id")
    [[ "$(certificate_http "$id")" == 200 ]]
    jq -e --arg name "$run-$generation" '.success and .result.name==$name' "$work/certificate-response" >/dev/null
    if [[ "$generation" == g2 ]]; then
        kubectl -n "$run" get "$certificates/g2" -o json |
            jq -e '.spec.forProvider.certificates == null and .status.atProvider.certificates == null' >/dev/null
    fi
    # A fixed destination and path prevent callers from selecting where the
    # Worker presents the client identity. Never forward user headers or follow redirects.
    kubectl -n "$run" apply -f - <<YAML
apiVersion: workers.upjet-cloudflare.m.upbound.io/v1alpha1
kind: Script
metadata:
  name: $probe
spec:
  providerConfigRef: {kind: ProviderConfig, name: e2e}
  forProvider:
    accountId: "$account"
    scriptName: $probe
    compatibilityDate: "2025-02-14"
    mainModule: worker.js
    contentType: application/javascript+module
    content: |
      export default {
        async fetch(request, env) {
          const url = "https://$MTLS_TEST_HOST/peer-sha256?nonce=" + crypto.randomUUID()
          const result = await env.CLIENT.fetch(url, {redirect: "manual"})
          const digest = (await result.text()).trim()
          if (result.status !== 200 || !/^[a-f0-9]{64}$/.test(digest)) return new Response(null, {status: 502})
          return new Response(digest, {headers: {"Cache-Control": "no-store"}})
        }
      }
    bindings:
      - name: CLIENT
        type: mtls_certificate
        certificateIdRef:
          name: $generation
          policy: {resolve: Always}
YAML
    # Readiness from the previous generation can still be true after apply.
    kubectl -n "$run" wait "$scripts/$probe" --for="jsonpath={.spec.forProvider.bindings[0].certificateId}=$id" --timeout=4m
    kubectl -n "$run" wait "$scripts/$probe" --for=condition=Ready --timeout=4m
    kubectl -n "$run" wait "$scripts/$probe" --for=condition=Synced --timeout=1m
}

test_mtls_rotation() {
    remote_absent "$probe" || { echo 'Test Worker name unavailable' >&2; return 1; }
    echo "Live mTLS fixtures in account $account: Worker $probe and certificates $run-g1 and $run-g2"
    manage_mtls=true
    bind_certificate g1
    enable_endpoint "$probe"
    expect_http "$probe" / "$(leaf_digest g1)"
    bind_certificate g2
    expect_http "$probe" / "$(leaf_digest g2)"
    delete_certificate g1
    expect_http "$probe" / "$(leaf_digest g2)"
    delete_mtls_resources
    manage_mtls=false
}
