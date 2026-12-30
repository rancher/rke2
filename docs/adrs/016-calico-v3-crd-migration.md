# Calico CRD migration

## Established

Not yet established.

## Revisit by


## Status

Proposed

## Subject

Define a safe migration from Calico's legacy `crd.projectcalico.org/v1` API to its native `projectcalico.org/v3` CRDs
on RKE2. The operator must first start and become ready against the legacy API. The v3 CRDs must not be installed
before that point because their presence can cause Calico components to select the v3 API before datastore migration
begins.

## Decision

Run Calico's native `DatastoreMigration` workflow automatically from a migration job packaged in the Calico chart; do
not require users to create and run a separate migration pod. The chart migration setting is opt-in. The job is
rendered only when the legacy Calico CRDs are present, waits for the Tigera operator and Calico installation to become
ready, then applies the version-matched v3 CRDs and migration CRD before creating and monitoring a
`DatastoreMigration` resource.

Run the job using a dedicated migration image containing the migration script, `kubectl`, and the
`DatastoreMigration` CRD manifest. The job reads the v3 CRD HelmChart manifest, including its embedded chart content,
from the RKE2 runtime bundle on the server node. It does not download the chart or migration manifest at runtime.

Use RKE2's chart selection logic to choose the appropriate CRD chart manifest based on the installed CRD chart YAML
and HelmChart name. Retain the v1 CRD chart for a cluster that is still on v1, and select the v3 CRD chart after
migration or new installation. The Calico migration job installs v3 CRDs only after the operator is ready, so initial
startup remains on v1.

## Migration sequence

1. At startup, RKE2 checks the installed Calico CRD chart YAML and HelmChart name and selects the matching v1 or v3
   CRD chart manifest. For an existing v1 installation, RKE2 retains the v1 CRD chart.
1. RKE2 installs or upgrades the Calico chart with operator CRD management disabled. While the v1 CRD chart is
   selected, the operator and Calico components start against `crd.projectcalico.org/v1`.
1. The Calico chart's migration setting enables its post-install/post-upgrade migration hook. The hook is rendered
   only when legacy Calico CRDs are present; users do not run a separate migration pod.
1. The hook waits for the `tigera-operator` deployment rollout and for `tigerastatus/calico` to report `Available`.
   It must not install v3 CRDs or create the migration resource before these readiness checks succeed.
1. After readiness, the job applies the bundled `rke2-calico-crd-v3` HelmChart manifest and waits for its install job
   to complete. It uses the original manifest under `<data-dir>/data/<digest>/charts/`, resolving the digest from the
   `<data-dir>/bin` symlink: the copy under `server/manifests/` may have been replaced by a disabled placeholder.
1. The job applies the `DatastoreMigration` CRD manifest embedded in the migration image, built for the corresponding
   Calico version, and waits for the CRD to become established.
1. The job creates `migration.projectcalico.org/v1`, kind `DatastoreMigration`, named `v1-to-v3`, with
   `spec.type: APIServerToCRDs`.
1. The job monitors migration status. `WaitingForConflictResolution` and `Failed` stop the job and leave migration
   state intact for diagnosis. A timeout also leaves the migration resource and CRDs in place; it must not cancel the
   controller's work or trigger cleanup.
1. `Complete` is the success condition. The job reports success and preserves the migration resource and both CRD
   sets. On subsequent RKE2 startup, chart selection uses the installed CRD chart YAML and HelmChart name to select
   the v3 CRD chart for the migrated cluster.

Do not delete the `DatastoreMigration` resource as part of the job. Calico's finalizer on deletion removes the legacy
`crd.projectcalico.org` CRDs, and deleting those CRDs also deletes any remaining custom resources stored under them.
Legacy CRD cleanup is a distinct, deliberate operation after migration and data verification.

## Operational requirements

- The dedicated migration image includes the script, `/bin/sh`, `kubectl`, and the migration CRD manifest. The
  manifest and `kubectl` are obtained at image build time, not by the job at runtime. The image and registry are
  configurable; air-gapped installations must make the image available through their registry or preload it.
- The job must run on a control-plane node and mount the RKE2 data directory read-only. The chart uses
  `global.rke2DataDir` for the host path and mounts it at `/var/lib/rancher/rke2` in the container. It runs as root
  to read the root-owned data directory, with privilege escalation disabled, a read-only root filesystem, and all
  capabilities dropped.
- The job needs access to the Kubernetes API and cluster-scoped permissions to apply the HelmChart and CRDs, monitor
  the chart installation, and manage the `DatastoreMigration` resource. The current chart binds its service account
  to `cluster-admin`.
- Its Helm hook timeout must exceed the job deadline. A timed-out job does not imply the migration controller stopped.
- Migration failures and conflicts require inspecting `kubectl get datastoremigration v1-to-v3 -o yaml` and resolving
  the reported issue before retrying.
- While both CRD groups exist, chart-managed Calico resources must continue using v1 until the migration reaches the
   appropriate completion point; presence of the v3 CRDs alone must not trigger an early API switch.

## Rationale

- The migration uses Tigera's supported `DatastoreMigration` controller rather than implementing resource conversion
  in RKE2.
- Packaging the trigger in the Calico chart makes the documented migration process repeatable without requiring users
  to create and run a separate pod by hand.
- Bundling the script and migration CRD in the image and using the RKE2-packaged chart removes runtime downloads and
  keeps the v3 CRD chart aligned with the running RKE2 release.
- RKE2's CRD chart selection prevents normal startup reconciliation from applying the wrong CRD chart for the
  cluster's selected v1 or v3 release.
- The v1 CRDs remain available while the operator starts and while the migration controller copies resources.

## Consequences

- Existing installations remain on the legacy API until the Calico chart migration setting is enabled and the job
   completes.
- Installing v3 CRDs after operator readiness avoids premature API-group selection during initial startup.
- Migration can take longer than a typical Helm operation; hook deadlines and failure recovery must be configured
  accordingly.
- The migration image must be built and distributed for the Calico version and available to the job, including in
  air-gapped environments.
- RKE2's existing chart selection logic remains responsible for choosing the v1 or v3 CRD chart manifest on startup.

## Context

Calico is moving from its legacy `crd.projectcalico.org/v1` API to native `projectcalico.org/v3` CRDs. Existing RKE2
clusters must keep using the legacy API while the operator starts and reaches readiness. Installing the v3 CRDs too
early can cause Calico components to select the v3 API before the data has been migrated. RKE2 should selects the
appropriate CRD chart manifest based on the installed Calico CRD chart YAML and HelmChart name.

### Strengths of this process

- Uses Tigera's supported `DatastoreMigration` controller.
- Runs the migration from the Calico chart after readiness, without asking users to launch a separate pod.
- Requires no runtime downloads of the migration manifest or CRD chart.
- Keeps v1 and v3 CRDs in separate CRD chart packages.

### Weaknesses of this process

- The migration job needs cluster-scoped permissions, a control-plane node, and read access to its RKE2 data directory.
- A migration failure or timeout requires inspecting and resolving the migration state before retrying.

### Threats involved in not doing this process

- Installing v3 CRDs before the operator is ready can cause components to select v3 prematurely.
- RKE2 may reconcile the wrong CRD chart if startup selection does not track the installed chart YAML / HelmChart name.

### Threats involved in doing this process

- Deleting the `DatastoreMigration` resource invokes Calico cleanup and removes legacy CRDs, which can delete any
   remaining resources stored under those CRDs. Cleanup must remain separate from the migration job.
- A Helm hook timeout does not guarantee that the migration controller has stopped.

### Pros

- The migration is repeatable and integrated with the Calico chart lifecycle.
- RKE2's existing chart selection logic remains responsible for choosing the v1 or v3 CRD package.

### Cons

- The chart hook and RKE2 chart-selection behavior must be coordinated and tested across migration and restart paths.
- Users or operators must resolve conflicts reported by Calico before migration can complete.

