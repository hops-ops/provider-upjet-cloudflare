# Hops releases and Worker e2e

## Package releases

After unit checks and the live Worker suite pass on `main`, the shared vnext workflow pushes a version tag with the repository's write-enabled `DEPLOY_KEY`. The tag workflow publishes the complete provider family for Linux amd64 and arm64 and creates the GitHub release with generated notes. The tag points to the tested commit on `main`.

| OCI repository | Content |
| --- | --- |
| `ghcr.io/hops-ops/provider-family-cloudflare` | Shared ProviderConfig APIs |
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

On same-repository PRs, the AWS check pushes the branch's family and Workers xpkgs to private ECR, installs both into an ephemeral kind cluster, and waits for the providers to become Healthy. It uses the Hops AWS test account through the same GitHub OIDC role as the EKS configuration tests.

Apply the `cloudflare-e2e` label to a same-repository PR to run the live Worker lifecycle. The live test is required on `main` before vnext tags a release. The suite reads the installed Worker CRD to select the inputs the branch supports.

The live test creates two Workers and sends a real HTTPS request through the caller to its target. It checks the initial response, changes the target's code, rolls back, then confirms the provider deletes both Workers from Cloudflare. The stock provider uses inline module uploads and a service binding by name. When the installed CRD supports `serviceRef`, the caller uses that reference. When the installed CRD supports `spec.artifact`, the suite publishes OCI bundles to private ECR and also checks multi-module upload, static asset updates, and deletion after removing the registry Secret.

The suite removes its kind cluster and run-specific ECR repositories. Access policies and tunnel traffic are outside this public Worker fixture. For the live phase, grant the dedicated test token Workers Scripts Write.

### Configure the live test

Use the same dedicated Cloudflare account as the [CloudflareWorker configuration](https://github.com/hops-ops/cloudflare-worker#release-and-live-ci). The provider fork's `cloudflare-e2e` GitHub environment uses the same settings.

| Name | Type | Value |
| --- | --- | --- |
| `CLOUDFLARE_TEST_ACCOUNT_ID` | Variable | Cloudflare test account ID |
| `CLOUDFLARE_TEST_WORKERS_SUBDOMAIN` | Variable | The account label in `<label>.workers.dev` |
| `CLOUDFLARE_TEST_API_TOKEN` | Secret | A token for that account with **Workers Scripts Write** |

The default AWS account is `034489662075` in `us-east-2`. The repository variables `AWS_ACCOUNT_ID` and `AWS_REGION` can select a different Hops test account or region. The `hops-github-actions` role must trust `repo:hops-ops/provider-upjet-cloudflare:environment:cloudflare-e2e`. The suite needs ECR authentication, repository create/delete, and image pull/push under `hops-e2e/provider-upjet-cloudflare/`.

Use the `<run-id>-<run-attempt>` suffix from the workflow to find the ECR repositories and the matching Cloudflare Workers if the runner terminates before cleanup. The job reports failure if Crossplane leaves a Worker behind, even when fallback cleanup removes it.
