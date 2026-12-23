# Hops releases and Worker e2e

## Package releases

After unit checks and the live Worker suite pass on `main`, the shared vnext workflow pushes a version tag with the repository's write-enabled `DEPLOY_KEY`. The tag workflow publishes the complete provider family for Linux amd64 and arm64 and creates the GitHub release with generated notes. The tag points to the tested commit on `main`.

| OCI repository | Content |
| --- | --- |
| `ghcr.io/hops-ops/provider-family-cloudflare` | Shared ProviderConfig APIs |
| `ghcr.io/hops-ops/provider-cloudflare-mtls` | Client certificates |
| `ghcr.io/hops-ops/provider-cloudflare-workers` | Worker Scripts, routes, and endpoints |
| `ghcr.io/hops-ops/provider-cloudflare-zero` | Cloudflare Zero Trust |
| `ghcr.io/hops-ops/provider-cloudflare-connectivity` | Private origin connectivity |
| `ghcr.io/hops-ops/provider-cloudflare-dns` | DNS |
| `ghcr.io/hops-ops/provider-cloudflare-r2` | R2 buckets |
| `ghcr.io/hops-ops/provider-cloudflare-<group>` | All other generated provider groups |

Use the same tag for the family and each sub-provider. Run `make print.family.groups` for the complete release inventory. Each sub-provider declares a dependency on the Hops family package. When moving from another Cloudflare provider registry, switch the family and sub-provider references together because the APIs and CRD ownership are shared. The workflow summary lists digest-pinned refs for GitOps. Set each first-time GHCR package's visibility to public in its GitHub package settings to allow anonymous Crossplane pulls.

## Existing test coverage

- The original Uptest entry point, `make e2e`, installs the local provider into kind and applies selected examples. It requires `UPTEST_EXAMPLE_LIST`, Cloudflare credentials in `UPTEST_CLOUD_CREDENTIALS` and any example substitutions in `UPTEST_DATASOURCE_PATH`. The hand-written live resource examples cover DNS records and zones. The generated examples provide API samples.
- Provider CI builds and installs the package into an ephemeral control plane. Go tests cover Worker bundle verification, cache recovery, references, Access readiness, connection outputs, tunnel import IDs, and placement.
- GitKB PR #1 records manual kind and Cloudflare staging runs for the Worker bundle lifecycle and the private Access and tunnel path. Those staging installations demonstrate the private path. The Hops CloudflareWorker configuration also runs a public Worker lifecycle test in kind and verifies initial and updated HTTPS responses and Cloudflare deletion. [Existing Hops live run](https://github.com/hops-ops/cloudflare-worker/actions/runs/44221608984)

## Live Worker suite on Hops

On same-repository PRs, the AWS check pushes the branch's family, Workers and mTLS xpkgs to private ECR, installs them into an ephemeral kind cluster, and waits for the providers to become Healthy. It uses the Hops AWS test account through the same GitHub OIDC role as the EKS configuration tests.

Apply the `cloudflare-e2e` label to a same-repository PR to run the live Worker lifecycle. The live test is required on `main` before vnext tags a release. The suite reads the installed Worker CRD to select the inputs the branch supports.

The live test creates two Workers and sends a real HTTPS request through the caller to its target. It checks the initial response, changes the target's code, rolls back, then confirms the provider deletes both Workers from Cloudflare. The stock provider uses inline module uploads and a service binding by name. When the installed CRD supports `serviceRef`, the caller uses that reference. When the installed CRD supports `spec.artifact`, the suite publishes OCI bundles to private ECR and also checks multi-module upload, static asset updates, and deletion after removing the registry Secret.

The suite removes its kind cluster and run-specific ECR repositories. Access policies and tunnel traffic are outside this public Worker fixture. For the live phase, grant the dedicated test token Workers Scripts Write.

### Certificate lifecycle

Every same-repository PR installs cert-manager in kind. A disposable CA signs
a server certificate and two distinct client certificates. The suite tests
inline and Secret-backed inputs against the installed CRD using server-side
dry runs and checks that mixed inputs fail admission. The suite installs the
[origin chart](../cluster/test/mtls-origin) as a private ClusterIP Service.
A client Pod checks anonymous rejection, both leaf fingerprints, cache
headers, and rejection of other paths and methods. The server mounts only its
own TLS key pair. The client mounts both client key pairs and the public CA.

To exercise Cloudflare, apply both `cloudflare-e2e` and `cloudflare-resource-e2e`
on a same-repository PR. This requires **SSL and Certificates Edit** in
addition to Workers permissions. Set the `cloudflare-e2e` environment variable
`CLOUDFLARE_TEST_MTLS_HOST` to a dedicated, DNS-only HTTPS hostname with
a publicly trusted server certificate. The origin must request a client
certificate, require proof of the corresponding private key and return the
lowercase SHA-256 hex digest of the presented DER leaf on `GET /peer-sha256`.
It must accommodate a new ephemeral issuer per run. Use an isolated test
endpoint that grants no access based on these certificates.

The same chart can supply this endpoint for a short test window on an
isolated AWS test cluster. Its public mode requires an AWS Load Balancer
Controller, ExternalDNS with Cloudflare access, and a cert-manager
ClusterIssuer for publicly trusted certificates using DNS-01. In that
cluster's GitOps release, use a dedicated namespace and values like these.

```yaml
public:
  enabled: true
  hostname: mtls-test.example.invalid
  clusterIssuer: public-dns01
```

Use a unique test hostname in the managed zone. Confirm DNS resolves
directly to the TCP load balancer, verify server certificate readiness,
then point the workflow variable at that hostname. The TLS server requires
proof of key possession from any client issuer. It returns only the peer
fingerprint. The test checks this against its own expected identity. Never
use this endpoint for authorization or put an application behind it.
Remove the public release after the run and confirm the DNS record, load
balancer and test namespace are gone. CI never enables public mode itself.

The extra Worker calls only that fixed destination. The test checks the
inline generation, switches `certificateIdRef` to a Secret-backed generation
with `resolve: Always`, checks the second fingerprint, retires the first
certificate and checks the second fingerprint again. Cleanup deletes the
Worker before its active certificate and checks Cloudflare for deletion.
After an interrupted run, look for `hops-cf-<run-id>-<run-attempt>-mtls`
and the corresponding `-g1` and `-g2` certificates.

The ordinary Worker suite and main release run include the kind test.
The live mTLS check requires both PR labels and fails if its host is missing.

### Configure the live test

Use the same dedicated Cloudflare account as the [CloudflareWorker configuration](https://github.com/hops-ops/cloudflare-worker#release-and-live-ci). The provider fork's `cloudflare-e2e` GitHub environment uses the same settings.

| Name | Type | Value |
| --- | --- | --- |
| `CLOUDFLARE_TEST_ACCOUNT_ID` | Variable | Cloudflare test account ID |
| `CLOUDFLARE_TEST_WORKERS_SUBDOMAIN` | Variable | The account label in `<label>.workers.dev` |
| `CLOUDFLARE_TEST_API_TOKEN` | Secret | A token for that account with **Workers Scripts Write** |

The default AWS account is `034489662075` in `us-east-2`. The repository variables `AWS_ACCOUNT_ID` and `AWS_REGION` can select a different Hops test account or region. The `hops-github-actions` role must trust `repo:hops-ops/provider-upjet-cloudflare:environment:cloudflare-e2e`. The suite needs ECR authentication, repository create/delete, and image pull/push under `hops-e2e/provider-upjet-cloudflare/`.

Use the `<run-id>-<run-attempt>` suffix from the workflow to find the ECR repositories and the matching Cloudflare Workers if the runner terminates before cleanup. The job reports failure if Crossplane leaves a Worker behind, even when fallback cleanup removes it.

### Temporary EC2 origin for the live mTLS test

Use this opt-in when the test account has no Kubernetes cluster reachable
from Cloudflare. The default kind test still runs privately. The existing
fixed-host option still works when `MTLS_EC2_APPROVED_SHA` is unset.

The temporary path uses one on-demand `t3.micro`, its encrypted root disk,
one public IPv4 address, one security group and a short-lived DNS-only
record. AWS bills for these resources. Certificate issuance uses Let's
Encrypt TLS-ALPN-01 on port 443 and puts the generated test hostname into
public certificate transparency logs. Each attempt uses a new name and
counts against CA issuance limits. Use a dedicated test zone.

#### Before an approved run

1. Review the exact PR head and the base it will run against. Use a trusted
   same-repository branch. The existing runner role also handles ECR and
   read-only discovery. The EC2 controller receives a separate OIDC session
   restricted by region, instance type and run tags. Do not grant AWS
   credentials to the instance.
2. Verify the Hops test account in Ohio has the `hops-test` VPC and one
   `hops-test-public-a` subnet with internet access. The runner needs the
   public Amazon Linux 2023 AMI parameter. Confirm the configured
   `CLOUDFLARE_TEST_ZONE_NAME` is an active test zone in the test account,
   permits Let's Encrypt, and the test token has Zone Read and DNS Edit
   there alongside the Worker and certificate permissions above.
3. Only after approval, set the `cloudflare-e2e` environment variable
   `MTLS_EC2_APPROVED_SHA` to the full lowercase PR head SHA and apply
   both live test labels. A stale SHA fails closed. The SHA is reusable by
   subsequent runs of that head, so clear it and remove the labels after
   the run. A normal PR build or main release cannot activate this path.

The job installs the branch DNS package and Crossplane AWS EC2 provider
in kind. It creates a security group with TCP 443 ingress and egress, then
a single instance with no key pair or instance profile. User data contains
only the run's public CA and hostname. Caddy verifies clients against that
CA. The Worker must observe both expected fingerprints and the second one
again after the first certificate is retired.

#### Cleanup and interruptions

The job removes the Worker and client certificates, deletes the DNS record
through Crossplane and verifies absence through the Cloudflare API before
requesting instance termination. It then deletes the firewall rules and
group and checks AWS by run tag. On failure, inspect the job and preserve
the run ID and attempt. If the runner disappears, the guest schedules a
shutdown after 55 minutes with instance-initiated termination configured.
That fallback depends on user data starting. It cannot clean DNS or the
security group. A hard cancellation can leave billable resources or a
dangling record.

Check `mtls-<run-id>-<attempt>.<test-zone>` and the AWS `TestRun` tag
`hops-cf-<run-id>-<attempt>`. Check volumes, the two certificate names
and the test Workers as well. Recover any leftovers through the approved
Crossplane cleanup process, starting with DNS. A rerun uses a fresh suffix
and does not clean the previous attempt.
