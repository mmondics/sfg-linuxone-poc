# CLAUDE.md

Context for Claude Code working in this repo.

## What this is

A proof-of-concept deployment of IBM Sterling File Gateway (SFG) certified containers on Red Hat OpenShift running on IBM LinuxONE (s390x). It uses Helm chart `ibm-sfg-prod` 3.2.5 (SFG 6.2.2.2_1) and an in-cluster Db2 Community Edition. README.md is the runbook; keep it in step with any change to scripts or values.

The target platform is LinuxONE running Linux (RHEL / OpenShift on s390x), not z/OS. Answers and changes should assume Linux on s390x.

## Layout

- `sfg/override.yaml`: Helm values layered on the chart's `values.yaml`. `CLUSTER_DOMAIN` is a placeholder that the scripts replace into `build/override.yaml`.
- `sfg/rbac.yaml`, `db2/db2.yaml`, `db2/create-sfgdb.sql`: manifests and SQL.
- `scripts/NN-*.sh`: ordered steps; `common.sh` loads `.env` and defines `require`, `need_cmd`, `log`, and the REST helpers `api_init`, `api`, `fail`, `urlenc` used by 06 and 07.
- `ibm-sfg-prod/` (chart) and `build/` are git-ignored and regenerated.

## Rules

- Never commit `.env`, entitlement keys, passwords or rendered secrets. Secrets are created with `oc create secret ... --from-literal` from `.env`, never written to YAML in the repo.
- Namespaces are fixed: `sfg` and `db2`. `sfg/rbac.yaml` and `setupCfg.dbHost` (`db2.db2.svc.cluster.local`) depend on them.
- Do not use `helm upgrade --install`. The DB setup job is a pre-install/pre-upgrade hook. First install = `04-install-sfg.sh` with `dataSetup.enabled: true`. Every later change = `05-upgrade-sfg.sh`, which forces `dataSetup.enabled=false` so factory data is not reloaded.
- A version upgrade of SFG is different: it needs `dataSetup.enabled=true`, `dataSetup.upgrade=true` and `env.upgradeCompatibilityVerified=true` per the chart README (prerequisite 15). Read the new chart's README before changing `CHART_VERSION`.
- Validate any values change with `helm template sfg ./ibm-sfg-prod -n sfg -f build/override.yaml -f build/k8s-api-egress.yaml >/dev/null` before applying (`04`/`05` generate both files; the second works around the chart's empty API-server egress policy). The chart's `templates/validation.tpl` and `values.schema.json` are the source of truth for allowed values.
- Run `shellcheck -x scripts/*.sh` after editing scripts.
- Ask before running anything that deletes a namespace, PVC, release or the SFGDB database.
- Do not `oc patch`/`oc edit` resources the release owns. Helm 4 uses server-side apply, so the next `05-upgrade-sfg.sh` fails with a field-manager conflict (recover with `05-upgrade-sfg.sh --force-conflicts`). Change `sfg/override.yaml` instead.

## Chart facts that matter here (from the 3.2.5 chart itself)

- Supported databases: Db2, Oracle, MSSQL only (`setupCfg.dbVendor`). No PostgreSQL.
- `resourcesInit.enabled` and `appResourcesPVC.enabled` are mutually exclusive. The default `sfg-resources` init image supplies the JDBC drivers.
- Images are pinned by digest. If a digest is not a multi-arch index, s390x pulls fail; blank `digest` to fall back to the tag. `scripts/01-check-images.sh` checks this.
- Pull secret: the chart auto-uses a secret named `ibm-entitlement-key` in the release namespace.
- Backend services: with type `NodePort` the template sets `nodePort` equal to `port`, so adapter ports must be in 30000-32767 and unique across services.
- Network policies are deny-by-default. Routes are allowed in through the `network.openshift.io/policy-group: ingress` namespace selector. Egress to any in-cluster namespace is allowed. Adapter ports and off-cluster endpoints need `*.networkPolicies.*.customPolicies`.
- ITXA integration images are tagged `x86_64`; do not enable `integrations.itxaIntegration` on s390x.
- Default pod requests: ASI 2 CPU / 4 Gi, AC 2 / 4 Gi, API 2 / 2 Gi, db-setup job 2 / 4 Gi.
- `env.tz` must stay `UTC`: File Gateway stores Activity times in UTC, and with any zone west of UTC the default Activity search misses recent files.
- `api.env.extraEnvs` sets `user.allowSuperUserAccess=true` so `06-configure-demo.sh` can run as `admin`. POC only: remove it first when hardening or adapting for a real environment (README step 06).
- File Gateway takes the producer from the user who adds a file, not from the mailbox. Files added through the mailbox API by an admin or API user fail with `"producer" is null`, so the demo upload stays manual.
- The B2B REST API (`/B2BAPIs/svc`) has no routing channel template resource; templates go through the SFG REST API (`/sfgapis/routingchanneltemplates/`). See README step 06 for its field values.
- The B2B REST API has no SSH host identity key resource; a key uploaded with `sshuseridentitykeys` works as the SFTP adapter's host key (same `SSH_KEY_PAIR` table). The `serviceinstances` API has quirks (type name in `definitionName`, no spaces in `description`, full body on update, delete by numeric id); see README step 07.

## Useful commands

```bash
scripts/status.sh
oc logs -f -n sfg $(oc get pods -n sfg -o name | grep db-setup | head -1)
oc logs -n sfg $(oc get pods -n sfg -o name | grep asi-server | head -1) --tail=200
oc exec -it db2-0 -n db2 -- su - db2inst1 -c "db2 connect to SFGDB && db2 list tables for schema DB2INST1 | tail -3"
oc get networkpolicy -n sfg
```
