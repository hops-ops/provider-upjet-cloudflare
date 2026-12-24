# Provider Cloudflare

`provider-cloudflare` is a [Crossplane](https://crossplane.io/) provider built using [Upjet](https://github.com/crossplane/upjet) that exposes XRM-conformant managed resources for the [Cloudflare API](https://developers.cloudflare.com/api/).

## Getting Started

This provider uses the **family** distribution model: install only the sub-providers you need. The first sub-provider you install automatically pulls in `provider-family-cloudflare`, which manages the shared `ProviderConfig`.

> For provider families background, see [Scalable Provider Families](https://blog.crossplane.io/crd-scaling-provider-families/) and the [Upbound Provider Families docs](https://docs.upbound.io/manuals/packages/providers/provider-families/).

### Install

Install only the Cloudflare services you need:

```yaml
apiVersion: pkg.crossplane.io/v1
kind: Provider
metadata:
  name: provider-cloudflare-dns
spec:
  package: xpkg.upbound.io/wildbitca/provider-cloudflare-dns:v1.0.0
```

Need more services? Add more sub-providers:

```yaml
apiVersion: pkg.crossplane.io/v1
kind: Provider
metadata:
  name: provider-cloudflare-zone
spec:
  package: xpkg.upbound.io/wildbitca/provider-cloudflare-zone:v1.0.0
---
apiVersion: pkg.crossplane.io/v1
kind: Provider
metadata:
  name: provider-cloudflare-workers
spec:
  package: xpkg.upbound.io/wildbitca/provider-cloudflare-workers:v1.0.0
```

### Available sub-providers

| Sub-provider | Resources |
|-------------|-----------|
| `provider-cloudflare-dns` | DNS records, firewall, zone transfers |
| `provider-cloudflare-zone` | Zone settings, DNSSEC, cache variants, subscriptions |
| `provider-cloudflare-cloudflare` | Rulesets, healthchecks, filters, lists |
| `provider-cloudflare-workers` | Workers scripts, KV namespaces, routes, cron triggers |
| `provider-cloudflare-r2` | R2 buckets, CORS, lifecycle, custom domains |
| `provider-cloudflare-bot` | Bot management |
| `provider-cloudflare-managed` | Managed transforms |
| `provider-cloudflare-leaked` | Leaked credential checks |
| `provider-cloudflare-tiered` | Tiered caching |
| `provider-cloudflare-universal` | Universal SSL settings |
| `provider-cloudflare-url` | URL normalization |
| `provider-cloudflare-web` | Web analytics |
| `provider-cloudflare-notification` | Notification policies |
| And 47 more... | See full list in `cmd/provider/` |

### ProviderConfig

Create a Secret with Cloudflare credentials (API token recommended):

```yaml
apiVersion: v1
kind: Secret
metadata:
  name: cloudflare-creds
  namespace: crossplane-system
type: Opaque
stringData:
  credentials: |
    {
      "api_token": "YOUR_CLOUDFLARE_API_TOKEN"
    }
```

Create a ProviderConfig:

```yaml
apiVersion: upjet-cloudflare.upbound.io/v1beta1
kind: ProviderConfig
metadata:
  name: default
spec:
  credentials:
    source: Secret
    secretRef:
      name: cloudflare-creds
      namespace: crossplane-system
      key: credentials
```

Supported credential keys: `api_token`, `api_key`, `email`, `api_user_service_key`, `account_id`, `api_hostname`, `api_base_path`, `api_client_logging`.

### Rate limiting

Cloudflare's API allows about **1,200 requests per five minutes**. For large deployments, use a `DeploymentRuntimeConfig` to throttle:

```yaml
apiVersion: pkg.crossplane.io/v1beta1
kind: DeploymentRuntimeConfig
metadata:
  name: cloudflare-throttled
spec:
  deploymentTemplate:
    spec:
      selector: {}
      template:
        spec:
          containers:
            - name: package-runtime
              args:
                - --poll=30m
                - --max-reconcile-rate=1
                - --sync=4h
```

## Developing

```bash
make submodules
go install golang.org/x/tools/cmd/goimports@latest
export PATH="$(go env GOPATH)/bin:$PATH"
make generate
```

Run against a Kubernetes cluster:

```bash
make run
```

Build family sub-providers:

```bash
make build.family
make build.family FAMILY_SUBPACKAGES="config dns zone"
```

## Supported resources

This provider exposes 198 managed resources from the [Cloudflare Terraform Provider v5.18.0](https://registry.terraform.io/providers/cloudflare/cloudflare/5.18.0/docs).

API reference: [doc.crds.dev](https://doc.crds.dev/github.com/wildbitca/provider-upjet-cloudflare)

## Prebuilt Worker artifacts

Worker `Script` resources can select digest-pinned OCI bundles of
prebuilt modules and static assets with `spec.artifact`. See the
[bundle format, examples and lifecycle](docs/worker-artifacts.md).

## Worker mTLS certificate bindings

Install the `mtls` sub-provider to upload a certificate and the `workers`
sub-provider to bind it to a Worker. A namespaced `Certificate`
(`mtls.upjet-cloudflare.m.upbound.io/v1alpha1`) can use the certificate
chain and matching private key from a TLS Secret in its namespace:

```yaml
spec:
  forProvider:
    accountId: YOUR_ACCOUNT_ID
    ca: false
    certificatesSecretRef:
      name: client-tls
      key: tls.crt
    privateKeySecretRef:
      name: client-tls
      key: tls.key
```

After the certificate is Ready, set a namespaced `Script` binding:

```yaml
spec:
  forProvider:
    bindings:
    - name: ORIGIN_TLS
      type: mtls_certificate
      certificateIdRef:
        name: client-certificate
        namespace: certificates
        policy:
          resolve: Always
```

The explicit namespace is optional for references within the Script's
namespace. A `certificateIdSelector` can select a Certificate by labels.
An existing literal `certificateId` remains supported without the mTLS
sub-provider. The Workers controller must have permission to read
Certificate resources when resolving references.

**Shared clusters** — A reference or selector can name a Certificate in
another namespace. The Workers controller resolves it with its own
permissions and does not check that the Script's author can read that
Certificate. A literal `certificateId` can likewise name any certificate
on the Cloudflare account. Treat permission to create or update Scripts
as permission to use every mTLS certificate that the Script's Cloudflare
credentials can reach. Tenants that must not share certificates need
separate Cloudflare accounts and credentials.

**Compatibility** — Existing inline `forProvider.certificates` and
`initProvider.certificates` values continue to work without migration.
Inline users retain `status.atProvider.certificates`. To use a Secret,
set `forProvider.certificatesSecretRef` and omit both inline fields.
The provider keeps the referenced chain out of spec and status.
Observe-only Certificates can omit both sources.

**Rotation:** changing the certificate chain or private key can require
replacement in the underlying Cloudflare resource. Upjet protects an
active resource from destruction during reconciliation. Create a new
Certificate and Secret for each generation, wait until it is Ready,
switch the binding to the new Certificate, verify the Worker, then
retire the old generation. Use `policy.resolve: Always` so the reference
is resolved again even if the previous certificate ID is already present.
With `policy.resolution: Optional`, the binding keeps its reference and last
resolved ID when the Certificate is missing or has no external ID. Use
`Required` to block reconciliation while the Certificate cannot be resolved.

## Report a Bug

Open an [issue](https://github.com/wildbitca/provider-upjet-cloudflare/issues).
