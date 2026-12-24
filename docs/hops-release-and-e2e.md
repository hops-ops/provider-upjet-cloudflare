# Hops releases and Worker e2e

## Package releases

After unit checks and the live resource suites pass on `main`, the shared vnext workflow pushes a version tag with the repository's write-enabled `DEPLOY_KEY`. The tag workflow publishes the complete provider family for Linux amd64 and arm64 and creates the GitHub release with generated notes. The tag points to the tested commit on `main`.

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

The Worker suite waits for a stable baseline and samples HTTP availability throughout an update. Since Script uses the immediate-deploy API, Cloudflare edge routing can return transient errors while propagating the deployment. Every failed sample is logged, and the test fails at 30 seconds of observed interruption, on unexpected successful content, or if the new version cannot stabilize. It also restarts the Workers controller before rolling back, and verifies placement changes and removal through the Cloudflare API when the installed Script supports placement targets. The suite removes its kind cluster and run-specific ECR repositories. The Worker-only phase requires Workers Scripts Write.

## Kubernetes fixtures

The [YAML fixtures](../cluster/test/fixtures/) declare the providers, ProviderConfig, managed resources, Usage, and in-cluster workloads. For example, the [private Worker](../cluster/test/fixtures/private/worker.yaml) references the [Access application](../cluster/test/fixtures/private/application.yaml) and [DirectoryService](../cluster/test/fixtures/private/directory-service.yaml). The [Usage](../cluster/test/fixtures/private/usage.yaml) protects the application during teardown.

The runners render placeholders such as `${namespace}` after parsing YAML, then pipe the resulting objects to `kubectl apply -f -`. They supply generated secrets at runtime, patch resources during lifecycle tests, and set the external name when adopting a retained bucket or route. CI installs PyYAML. To preview a fixture locally without contacting Kubernetes or Cloudflare, run the following from the repository root in a Python virtual environment.

```sh
python3 -m pip install PyYAML==6.0.3
python3 cluster/test/render.py r2/bucket namespace=example account=00000000000000000000000000000000 | jq .
```

## Expanded resource tests

Apply the `cloudflare-resource-e2e` label to a PR in this repository to build and install the family, Workers, Zero Trust, Connectivity, R2, DNS, Cloudflare, and Account packages from the PR commit. The main workflow runs this suite before tagging. The public Worker lifecycle and expanded resource cases run in separate jobs with isolated kind clusters, packages and fixtures. Rerun the failed job to reuse its successful package builds. Both jobs must pass before tagging. The expanded suite continues to independent cases when one fails and verifies Cloudflare deletion.

| Test | Live verification |
| --- | --- |
| Account | Observe the test account and compare its name with the API |
| KV | Create a namespace and key, then read, update and delete the key |
| R2 | Create a Standard bucket, retain and adopt it, write/read a tiny object through the R2 API and read it from a Worker binding, enable and disable the managed domain, and test a custom domain when a zone is configured |
| Zero Trust and Connectivity | Create a tunnel and run a connector in kind, resolve a DirectoryService, require a ready Access application before upload, reject unauthenticated HTTPS requests, reach a private origin with a service token and rotate that token |
| DNS and Routes | Create and update a TXT record and check public DNS, send HTTPS through a Worker Route, retain the route and adopt its zone-qualified ID |
| Rulesets | Verify redirect and block rules through HTTPS in a previously unused phase entrypoint |

The private Worker test fails immediately on any unauthenticated HTTP 2xx response. A namespaced Crossplane Usage protects the Access application while the Script exists. Cleanup also checks Kubernetes and Cloudflare before removing Access because the fallback API delete bypasses Crossplane. If cleanup cannot confirm Worker deletion, verify that the Worker is gone before manually removing the retained Access application.

The suite needs only a few temporary Workers, a small HTTP origin and connector in kind, a Standard R2 bucket and one KV namespace. Every data operation uses fixed small content. No external origin server or paid infrastructure is provisioned. The zone cases use unique first-level hostnames beginning with `e2e-` so Universal SSL can cover them. They check that the zone belongs to the test account and the hostname is unused. Existing zone phase entrypoint rulesets are left alone, and the corresponding case reports a skip. Expanded runs queue together so that only one run uses the singleton rulesets at a time. A new PR run can queue behind a pending main release.

### Additional test configuration

Set `CLOUDFLARE_TEST_ZONE_NAME` (or `CLOUDFLARE_TEST_ZONE_ID`) as an environment variable in `cloudflare-e2e` for a delegated, active test zone. The test reports skipped zone cases when neither variable is configured. Enable R2 and Zero Trust Free in the dedicated account before running cases that use them. Keep the fixtures within the account's included usage.

For expanded runs, grant `CLOUDFLARE_TEST_API_TOKEN` these permissions in addition to Workers Scripts Write:

- Account Settings Read, Workers KV Storage Write, Workers R2 Storage Write.
- Access: Apps and Policies Write, Access: Service Tokens Write, Cloudflare Tunnel Write (or Cloudflare One Connectors Write), Connectivity Directory Admin.
- For the selected test zone: Zone Read, DNS Write, Workers Routes Write, Dynamic URL Redirects Write, and Zone WAF Write.

Use `cloudflare-e2e` when only the Worker lifecycle is needed. Use `cloudflare-resource-e2e` to exercise additional families. If a case fails, consult the job's reported API status codes and fixture cleanup results.

### Certificate lifecycle

Every same-repository PR installs cert-manager in kind. A disposable CA signs
a server certificate and two distinct client certificates. The suite tests
inline and Secret-backed inputs against the installed CRD using server-side
dry runs and checks that mixed inputs fail admission. The suite installs the
[origin chart](../cluster/test/mtls-origin) as a private ClusterIP Service.
A client Pod checks anonymous rejection, both leaf fingerprints, cache
headers, and rejection of other paths and methods. The server mounts only its
own TLS key pair. The client mounts both client key pairs and the public CA.

To exercise Cloudflare mTLS, apply `cloudflare-mtls-e2e` to a same-repository PR.
It includes the ordinary live Worker test. This requires **SSL and Certificates Edit** in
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
Withdraw the DNS record and confirm it is gone before removing the release,
load balancer and test namespace. With ExternalDNS set to `upsert-only`,
remove the record and its ownership entry explicitly after disabling its
source. CI never enables public mode itself.

The extra Worker calls only that fixed destination. The test checks the
inline generation, switches `certificateIdRef` to a Secret-backed generation
with `resolve: Always`, checks the second fingerprint, retires the first
certificate and checks the second fingerprint again. Cleanup deletes the
Worker before its active certificate and checks Cloudflare for deletion.
When managed cleanup fails, CI removes kind, retries Worker deletion through
the Cloudflare API, then deletes certificates whose IDs and names match the
run. If an ID is missing, CI checks the run-specific name and leaf fingerprint
before accepting a match from inventory. The job still fails. If recovery is
incomplete, the log lists the Worker and certificate names and any captured
certificate IDs. Confirm the Worker is absent before removing its certificates.

The ordinary Worker suite and main release run include the kind test.
The live mTLS check fails if its dedicated label is present and its origin is missing.

### Configure the live test

Use the same dedicated Cloudflare account as the [CloudflareWorker configuration](https://github.com/hops-ops/cloudflare-worker#release-and-live-ci). The provider fork's `cloudflare-e2e` GitHub environment uses the same settings.

| Name | Type | Value |
| --- | --- | --- |
| `CLOUDFLARE_TEST_ACCOUNT_ID` | Variable | Cloudflare test account ID |
| `CLOUDFLARE_TEST_WORKERS_SUBDOMAIN` | Variable | The account label in `<label>.workers.dev` |
| `CLOUDFLARE_TEST_API_TOKEN` | Secret | Shared live test token with Workers Scripts Write and the additional permissions above for expanded tests |

All live suites use the same token and receive its full permissions. Use a dedicated test account and zone. Package-only checks receive no Cloudflare token.

The default AWS account is `034489662075` in `us-east-2`. The repository variables `AWS_ACCOUNT_ID` and `AWS_REGION` can select a different Hops test account or region. The `hops-github-actions` role must trust `repo:hops-ops/provider-upjet-cloudflare:environment:cloudflare-e2e`. The suite needs ECR authentication, repository create/delete, and image pull/push under `hops-e2e/provider-upjet-cloudflare/`.

Use the `<run-id>-<run-attempt>` suffix for public Worker runs and `<run-id>-<run-attempt>-resources` for expanded runs to find ECR repositories and matching Cloudflare fixtures if the runner terminates before cleanup. The job reports failure if Crossplane leaves a Worker behind, even when fallback cleanup removes it.

### Recover an interrupted run

Search the live job log for `Applying`, `Recovery for`, and `Verified remote deletion`. Match the resource name to the run ID and attempt. Recovery entries give the Cloudflare API paths for resources with known IDs. If a run stopped before ID capture, find the matching name or hostname in the test account and zone. Verify ownership before removing anything. For rulesets, check the run-specific name and rule hostname before deleting by ID. Never delete a phase entrypoint by phase alone.

Check outstanding resources in reverse creation order. Disable the endpoint and confirm the private Worker is gone before removing its Access application and token. Remove the directory service and connector before the tunnel. A tunnel with a `deleted_at` timestamp is already deleted. For R2, remove the domains and probe object before the bucket. Check the original run even if a later attempt passed.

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
   `cloudflare-mtls-e2e`. A stale SHA fails closed. The SHA is reusable by
   subsequent runs of that head, so clear it and remove the label after
   the run. A normal PR build or main release cannot activate this path.

The job installs the branch DNS package and Crossplane AWS EC2 provider
in kind. It creates a security group with TCP 443 ingress and egress, then
a single instance with no key pair or instance profile. User data contains
only the run's public CA and hostname. Caddy verifies clients against that
CA. The Worker must observe both expected fingerprints and the second one
again after the first certificate is retired.

#### Cleanup and interruptions

The job removes the Worker and client certificates. If it attempted DNS
publication, it deletes the record through Crossplane, verifies absence
through the Cloudflare API, and waits one TTL before requesting instance
termination. It then deletes the firewall rules and group and checks AWS
by run tag. If cleanup fails, use the DNS name, zone and AWS tag printed
before provisioning to recover the resources, starting with DNS.

The guest schedules shutdown after 55 minutes to bound instance cost.
It depends on user data starting and can release the address while a stale
DNS record still points to it. After a runner interruption, check DNS,
the instance, volumes, security group, two certificates and test Workers.

The hostname `mtls-<run-id>-<attempt>.<test-zone>` uses the current attempt.
On a failed-job rerun, GitHub can reuse the registry from the successful
prepare job, so the AWS `TestRun` tag and Worker and certificate names
can use an earlier attempt. Use the exact hostname and tag logged by the
failed job. Reruns leave recovery of earlier attempts to the operator.
