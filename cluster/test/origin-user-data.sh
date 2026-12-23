#!/bin/bash
# Rendered with the test hostname and public CA only. No AWS role, SSH key,
# Cloudflare token, ACME account key or client private key is supplied.
set -euo pipefail
shutdown -h +55
install -d -o nobody -g nobody -m 0700 /var/lib/mtls-test
cd /var/lib/mtls-test
curl -fsSL --retry 3 --max-time 60 https://github.com/caddyserver/caddy/releases/download/v2.11.9/caddy_2.11.9_linux_amd64.tar.gz -o caddy.tgz
echo '5b8cb7faf8726a2028ad96a66e54e6e81e8f361bc6175e5d22bbd997cc5177fb  caddy.tgz' | sha256sum -c -
tar -xzf caddy.tgz -C /usr/local/bin caddy
echo '@ROOT_B64@' | base64 -d > ca.pem
cat > Caddyfile <<'CADDY'
{
    admin off
    auto_https disable_redirects
    persist_config off
    servers {
        protocols h1 h2
    }
}
https://@HOST@ {
    tls {
        issuer acme https://acme-v02.api.letsencrypt.org/directory {
            disable_http_challenge
        }
        client_auth {
            mode require_and_verify
            trust_pool file /var/lib/mtls-test/ca.pem
        }
    }
    header Cache-Control "no-store"
    @probe {
        method GET
        path /peer-sha256
    }
    respond @probe "{http.request.tls.client.fingerprint}" 200
    respond 404
}
CADDY
# Wait until the DNS-only record exists before starting TLS-ALPN-01.
for _ in {1..90}; do
    if getent ahostsv4 '@HOST@' >/dev/null; then
        exec systemd-run --unit=mtls-test --uid=nobody --setenv=HOME=/var/lib/mtls-test \
            --property=AmbientCapabilities=CAP_NET_BIND_SERVICE --property=NoNewPrivileges=yes \
            /usr/local/bin/caddy run --config /var/lib/mtls-test/Caddyfile
    fi
    sleep 5
done
exit 1
