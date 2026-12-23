<a href="https://opsd.io/">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://opsd.io/logo_white.svg">
    <img src="https://opsd.io/logo_dark.svg" alt="OPSd" width="136" height="44">
  </picture>
</a>

# OPSd integration tests

Test changes to the CLI and provider modules against the same
[scenario definitions](ci/public-compatibility.yaml) that CI uses.

## Run a local check

Use the Ruby version in [`.ruby-version`](.ruby-version), Git and a
[CLI checkout](https://github.com/opsd-io/opsd-cli) at `../opsd-cli`.
Run this from the integration-tests root with access to the public
module repositories. No cloud credentials are required.

```bash
OPSD_CLI_ROOT=../opsd-cli \
OPSD_EXECUTION_MODE=plan \
OPSD_PUBLIC_SCENARIO=digitalocean-gateway-public \
OPSD_PUBLIC_MODULES_REF=v0.3.0 \
OPSD_PUBLIC_IAC_TOOL=render-only \
ruby scripts/run_scenario.rb
```

Look for `Scenario passed: digitalocean-gateway-public`. This checks
generated files. It does not create a gateway or check live traffic.

## Select a scenario

Check `execution_modes` and `iac_tools` together before running a scenario.

| Mode | What runs |
| --- | --- |
| `plan` with `render-only` | Checks generated resources without running an infrastructure engine. Some scenarios support only this combination. |
| `plan` with Terraform or OpenTofu | Validates and plans supported scenarios without cloud credentials. |
| `apply` | Creates billable infrastructure, exercises the scenario and runs teardown. Verify the cleanup report. |

The [monitoring persistence](#monitoring-persistence) scenario requires
the private GitOps profile.

The full DigitalOcean lifecycle scenario creates the
Kubernetes foundation, applies incremental changes for supported components,
removes a component again, verifies the final plan, and destroys the
environment. Each IaC tool gets its own state file and executes the complete
lifecycle independently. Each job derives a name from the repository, run,
attempt, scenario, tool, matrix index and full revisions. The workspace,
rendered stages, local backend and saved plan share a fresh job directory.
Only stages of that job reuse its state.

### DOKS region for cloud tests

The full lifecycle and release smoke matrices advertise the expected worker
size as `doks_node_size`. The credentialed workflow can select one region for
the entire matrix and pass its slug in `OPSD_DOKS_REGION`. The scenario checks
the generated manifest against the selected region and worker size before
allocating networks or applying changes. A mismatch stops the run.

Plan, GitOps and standalone runs without a selection keep the original
`fra1` profile. A failed apply still follows the usual teardown and audit
path. Region selection never starts another apply.

### Choosing a DOKS upgrade

The full lifecycle uses the catalog to select the initial version and the
target major/minor series. It requires two distinct catalog versions. Before
planning the upgrade, the runner reads the cluster identified by the local
`cluster_id` output and its [available upgrades](https://docs.digitalocean.com/reference/pydo/reference/kubernetes/get_available_upgrades/).
It selects the highest newer version offered in the intended series. Each
read-only check allows four attempts within 45 seconds, with delays of 2, 4
and 8 seconds. Missing upgrade coverage fails the scenario.

Before applying the saved plan, the runner checks the path again and requires
an in-place change on the same cluster from the verified source to the selected
target. If the path changes, it discards the plan, renders again and repeats
all checks once. Another change or a rejected apply stops the upgrade and
triggers normal cleanup and audit. Database versions are selected separately.
The short release profile keeps its automatic-upgrade setting check.

### Parallel DOKS jobs

The workflow serializes separate apply runs and passes `OPSD_MATRIX_INDEX`
to distinguish matrix entries. For the full Terraform and OpenTofu pair
it can opt into `OPSD_DOKS_PARALLEL=true`. Each job must create a dedicated
VPC and provide `OPSD_DOKS_LEASE_DIR`, an existing persistent directory
shared by both agents with atomic directory creation.

Before provisioning, the allocator checks live VPC and DOKS networks and
claims an unused /15 by creating a directory under the lease root. Terraform
uses 10.128.0.0/11 and OpenTofu uses 10.160.0.0/11 in parallel mode. Each
claim contains separate pod /16, service /19 and VPC /20 ranges. Allocation
stops if inventory is unavailable or no suitable block can be claimed.

A failed plan before the first apply returns its unused reservation. Once
apply begins, successful destruction and the tracked-resource audit must
both complete before the job removes its own marker and reservation.
Interrupted jobs can leave reservations behind. Never expire them by age.
Check the owning run, cloud inventory and cleanup evidence before manual
recovery. Keep the directory configured when switching back to serial
execution so abandoned reservations remain excluded.

### Recovering from transient provider errors

During the first stage of a parallel DOKS lifecycle, DigitalOcean can reject
cluster creation with HTTP 422 and \`overlay create contention, retry later\`.
The runner allows two retries for this specific response from the cluster
creation endpoint, waiting 10–15 seconds and then 20–25 seconds. Each retry
keeps the original lease, captures the partially created resources for the
teardown audit and discards the used plan. It requires a saved VPC and no
cluster in local state. A fresh plan must pass the normal checks, leave the
same VPC unchanged and still create the cluster. Other errors, mixed
diagnostics and later stages follow the existing failure and cleanup path.

In apply mode, a provider refresh can briefly lose sight of a database or user
created in the preceding stage. If only those resources disappear, the runner
discards the plan and checks their exact identities through the DigitalOcean
API. It waits 2, 4, 8 and 16 seconds between checks within a shared 45-second
retry window. Once all reads succeed, the runner generates a fresh plan and
repeats the safety checks. This database recovery runs only during planning.

During these checks, a DOKS cluster upgraded in place by this run may switch
between `running` and `upgrading`. Only its status may change. The cluster
address, ID and target version must match the applied upgrade, and every
plan in the retry window must show a `no-op` for that cluster. Any other
drift, persistent database absence or failed safety check stops the scenario
and triggers recovery and teardown audit.

The lifecycle is declared in `ci/public-compatibility.yaml`. Its steps contain
OPSd commands and a `covers` list. The required module list is checked both for
declared step coverage and against the rendered Terraform configuration, so
adding a module without adding real integration coverage fails CI.

Gateway and TLS render-only scenarios also live in the compatibility matrix.
They verify generated Gateway profiles, cert-manager resources, the DigitalOcean
DNS-01 solver, and the TLS Secret reference without requiring a live cluster or
publishing DNS credentials.

The ExternalDNS render-only scenario checks the pinned chart, Gateway API route
and Service sources, domain filters, TXT ownership policy, and Secret-backed
DigitalOcean webhook configuration. It does not contact DigitalOcean or verify
a live DNS record.

The External Secrets render-only scenario checks the pinned operator chart,
CRD installation, namespace creation, and Argo CD project source permission. It
does not contact DigitalOcean Secrets Manager or validate a live bootstrap
token; the webhook endpoint used by the documented spike has no published
DigitalOcean API contract.

Apply-mode scenarios may declare `metadata.version_upgrade`. The runner then
resolves provider versions from the provider API, creates resources with the
previous available version, and adds upgrade stages targeting the latest
available version. The resolved pair is written to the temporary
`version-resolution.yaml` file for diagnostics. The token is supplied by the
workflow and is never written to that file.

Scenario runs should pin the CLI, provider module, and this repository to
explicit refs when reproducibility matters.

## Monitoring persistence

The private GitOps `apply` matrix runs `digitalocean-monitoring-persistence`
with OpenTofu. It provisions an isolated DOKS cluster and uses the CLI to
synchronize modules, validate and render the platform, and bootstrap Argo CD.
The runner validates the generated bastion guide, opens a loopback SSH
tunnel, and verifies API access before Argo CD bootstrap. The kubeconfig
stays on the runner for the duration of the checks and cluster cleanup.
Use a CLI revision supporting `opsd bootstrap --context` (0.4.0 or later).
The runner passes the context from the new cluster's private kubeconfig
explicitly. A missing or mismatched context must stop the installation.
The runner publishes generated GitOps layers to a run-specific branch in a
private GitHub repository. After Argo CD has read that commit using its
read-only SSH credential and reconciled the applications produced by the
render, the runner waits for the `hello-web` rollout and checks its HTTP
response through the Kubernetes Service. It pushes a second Git commit,
waits for Argo CD to sync that exact revision, and checks the updated
response. Both commit SHAs and responses appear in the job log.
The runner also checks that the enabled monitoring claims use bound DOKS
CSI volumes, the private Gateway has a matching internal LoadBalancer, and
External Secrets synchronizes a synthetic value through a Kubernetes
SecretStore. DNS and TLS checks also run when an HTTPS hostname is configured.
The DNS record must resolve to the test Gateway from the runner. The TLS
check compares the served certificate with the leaf certificate provisioned
in the cluster and verifies its hostname and validity dates.

The runner checks kubelet scrape targets, queries Prometheus through Grafana,
and finds fresh Kubernetes pod and Event markers in Loki and through Grafana,
with Alloy collecting both markers. It then verifies that monitoring data
survives pod restarts. When the scenario has a public Grafana route and an
operator Secret owned by External Secrets, the runner verifies operator login
over HTTPS with a trusted certificate. When the rendered Alertmanager values
specify email or Slack test receivers, it checks that the OPSd test alert
routes to them and Alertmanager reports successful notification requests.
End-recipient confirmation requires access to the test mailbox or Slack
channel. The default scenario uses an internal Grafana and no email or Slack
destinations.

On failure the runner reports Kubernetes, Argo CD, and DOKS status before teardown. Cleanup
removes the test Gateway, monitoring volumes, cluster, and run branch.
The private workflow supplies the GitHub and DigitalOcean credentials.

Every DigitalOcean apply run records managed resource IDs across its stages.
Before Kubernetes cleanup it also records associated load balancers, volumes,
snapshots, and the DOKS node Droplets. After Terraform or OpenTofu destroys the
environment, the runner checks the recorded IDs with DigitalOcean's read API.
Resources that remain after the retry window fail the run and are listed in
the job log. A separately managed DNS record remains the operator's
responsibility. The verification reads the local state without including its
contents in logs.

### Run again on a test cluster

Run this check against an isolated DOKS test cluster with the OPSd monitoring
charts already deployed at their default release names. It restarts the
single Grafana, Prometheus, and Loki pods in the selected namespace. Supply a
short-lived Grafana service-account token for the default organization
through `OPSD_GRAFANA_TOKEN`. Use a token with permission to create, read,
and delete dashboards in the root folder. The test was verified with the
Grafana Admin role.

```sh
ruby scripts/verify_monitoring_persistence.rb \
  --context opsd-doks-test \
  --namespace monitoring
```

The test requires each replacement pod to reuse its original bound PVC and
volume. It reads a temporary Grafana dashboard, a historical Prometheus
sample, and a uniquely marked Loki log before and after the respective
restarts. The dashboard is deleted after the test. The test log expires under
Loki's configured retention. The script can be rerun and exits non-zero if
any check fails. Use `--timeout` to adjust the wait for each restart.

See the [central OPSd contribution guide](https://github.com/opsd-io/.github/blob/main/CONTRIBUTING.md)
for scenario conventions, local checks, and the public-plan/private-apply test
flow.

## CLI release smoke profile

Use `ci/cli-release-compatibility.yaml` for the short OpenTofu release scenario.
It creates a fresh DOKS cluster, enables automatic patch upgrades through an
in-place update, verifies the same cluster ID is running with the new setting,
and destroys the infrastructure with the existing DigitalOcean teardown audit.
The scenario checks the saved plan before applying the update and rejects any
plan that destroys a resource. The full Terraform and OpenTofu lifecycle remains
in `ci/public-compatibility.yaml`.

### Reading a failed lifecycle run

Compare the Terraform and OpenTofu step summaries for the same CLI, test
and module commits. The stage number starts at one. A failed `destroy` can
trigger a second attempt (`recovery_destroy`) during exit. Successful recovery
does not turn a failed scenario green. Read `audit` separately. Only `passed`
confirms deletion of the tracked inventory. A failed or missing audit leaves
cleanup unverified, even if the command printed `Destroy complete`.

For an intermittent failure, retain the first failing phase, tool version,
commits and the three cleanup outcomes. Check the run-owned inventory before
an authorized repeat on the same pair. Keep state, resource IDs, credentials
and raw provider output out of public reports.
