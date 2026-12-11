# Sterling File Gateway on OpenShift on LinuxONE (POC)

Deploys IBM Sterling File Gateway 6.2.2.2_1 certified containers (Helm chart `ibm-sfg-prod` 3.2.5) on a Red Hat OpenShift cluster running on IBM LinuxONE (s390x), with Db2 Community Edition in-cluster as the database. The web UIs come out through OpenShift Routes. An SFTP adapter is exposed on NodePort 30201.

This is a proof-of-concept setup: Db2 Community Edition is non-production, there is one replica of each SFG component, and the built-in self-signed certificates are used.

```mermaid
flowchart LR
  browser[Browser] --> router[OpenShift Router<br/>Routes over HTTPS]
  sftp[SFTP client] --> np[NodePort 30201<br/>any worker IP]
  subgraph sfg[sfg namespace]
    asi[ASI pod<br/>dashboard, filegateway,<br/>myfilegateway, engine]
    api[API pod<br/>REST APIs, propertyUI]
    ac[AC pod<br/>SFTP adapter :30201]
    jobs[Jobs<br/>db-setup once, purge daily]
  end
  subgraph db2ns[db2 namespace]
    db2[(Db2 CE<br/>SFGDB, 32K pages)]
  end
  router --> asi
  router --> api
  np --> ac
  asi & api & ac & jobs -->|JDBC 50000| db2
```

## Quick start

```bash
cp .env.example .env              # fill in ENTITLEMENT_KEY, DB2_PASSWORD, SYSTEM_PASSPHRASE
oc login ...                      # cluster-admin on the LinuxONE cluster

scripts/00-get-chart.sh           # helm pull ibm-sfg-prod 3.2.5 into ./ibm-sfg-prod
scripts/01-check-images.sh        # every pinned image has an s390x build?
scripts/02-deploy-db2.sh          # Db2 CE + SFGDB (about 10 minutes)
scripts/03-sfg-prereqs.sh         # sfg namespace, pull secret, secrets, RBAC
scripts/04-install-sfg.sh         # helm install; blocks 20-30 min on the DB setup job
scripts/status.sh                 # pods, jobs, routes, NodePorts
```

Later configuration changes: edit `sfg/override.yaml`, then `scripts/05-upgrade-sfg.sh` (runs `helm upgrade` with `dataSetup.enabled=false`).

## Repository layout

| Path | What it is |
| --- | --- |
| `sfg/override.yaml` | Helm values layered on the chart's `values.yaml`; `CLUSTER_DOMAIN` is filled in at install time |
| `sfg/rbac.yaml` | Role and RoleBinding the chart README asks for |
| `db2/db2.yaml` | Db2 Community Edition Service and StatefulSet (s390x-pinned, 50 Gi RWO volume) |
| `db2/create-sfgdb.sql` | Creates SFGDB with 32 KB pages and UTF-8, sizes transaction logs |
| `scripts/` | Numbered steps above, plus `status.sh` and `uninstall.sh` |
| `.env.example` | Template for credentials; copy to `.env` (git-ignored) |
| `ibm-sfg-prod/`, `build/` | Downloaded chart and rendered override; git-ignored |

## Prerequisites

| Item | Requirement | Check |
| --- | --- | --- |
| OpenShift | 4.19 to 4.22 (chart README), s390x workers | `oc version`; `oc get nodes -L kubernetes.io/arch` |
| Helm | 3.21+ or 4.2+ (chart README) | `helm version` |
| Entitlement key | Covers Sterling File Gateway certified containers | myibm.ibm.com/products-services/containerlibrary |
| Tools | `oc`, `helm`, `skopeo`, `jq`, `yq` (mikefarah v4) | `which skopeo jq yq` |
| Capacity (requests) | About 6 cores / 10 GiB for ASI + AC + API, 2 cores / 8 GiB for Db2, plus 2 cores / 4 GiB for the one-time DB setup job | `oc adm top nodes` |
| Storage | An RWO block storage class for Db2 (default `ocs-storagecluster-ceph-rbd`; set `DB2_STORAGE_CLASS` in `.env` otherwise) | `oc get sc` |
| DNS | Wildcard `*.apps.<cluster domain>` resolves | `oc get ingresses.config/cluster -o jsonpath='{.spec.domain}'` |

SFG supports Db2, Oracle and SQL Server only. PostgreSQL (CloudNativePG) cannot be used.

## What each step does

### 00: get the chart
Adds the IBM chart repo `https://raw.githubusercontent.com/IBM/charts/master/repo/ibm-helm` and pulls `ibm-sfg-prod` at `CHART_VERSION`. The chart's own `README.md` is the authoritative parameter list.

### 01: check images
IBM's 6.2.2 docs list AMD64, s390x and ppc64le builds. The chart, however, pins each image by sha256 digest. If a digest points at a single-architecture manifest, an s390x node fails with `no matching manifest`. The script checks `sfg`, `sfg-dbsetup`, `sfg-resources`, `sfg-purge` and `sfg-common-utils`, plus the Db2 image. If one reports `CHECK`, blank that image's digest in `sfg/override.yaml` so Helm uses the tag:

```yaml
global:
  image:
    digest: ""
```

### 02: Db2
Creates the `db2` namespace and the `db2-sa` service account with the privileged SCC (the Db2 CE image adjusts kernel IPC settings at start-up). Creates the `db2-env` secret from `.env` and applies `db2/db2.yaml`, then waits for `Setup has completed`. It then creates SFGDB with 32 KB pages and UTF-8 (some SFG tables need 32 KB pages). Transaction logs are sized to 20 primary logs of 256 MB, following B2Bi performance guidance. Re-running the script skips database creation if SFGDB exists.

Db2 Community Edition is capped at 4 cores / 16 GB. Before choosing a tag, confirm in the Software Product Compatibility Report that the Db2 level is supported for B2Bi/SFG 6.2.2. To use Db2 on a RHEL s390x guest instead, run `db2/create-sfgdb.sql` there and change `setupCfg.dbHost`. If that guest is outside the cluster network, also add an egress policy (see Troubleshooting).

### 03: SFG prerequisites
Creates the `sfg` namespace and the pull secret `ibm-entitlement-key`; the chart picks that name up automatically. Also creates the secrets `sfg-system-passphrase-secret` (`SYSTEM_PASSPHRASE`) and `sfg-db-secret` (`DB_USER`, `DB_PASSWORD`), and applies the RBAC. The chart runs under the restricted / restricted-v2 SCCs; no custom SCC is needed.

### 04: install
Renders `build/override.yaml` with the cluster's apps domain, runs `helm template` as a validation pass, then `helm install --timeout 90m`. The DB setup job is a pre-install hook, so `helm install` is silent for 20-30 minutes while the schema loads. A healthy run goes like this:

1. TLS setup job completes (self-signed certificates for internal HTTPS).
2. `db-setup` job runs 20-30 minutes and completes.
3. `helm install` returns; `asi-server`, `ac-server`, `api-server` pods start; a post-install job patches the Routes.
4. ASI becomes Ready after about 5-10 minutes (300 s startup-probe delay).

### Key settings in `sfg/override.yaml`

| Setting | Value | Why |
| --- | --- | --- |
| `global.license`, `setupCfg.licenseAcceptEnableSfg` | `true` | Install fails validation without both |
| `global.licenseType` | `non-prod` | Metering for a POC |
| `arch.s390x` / `amd64` / `ppc64le` | `3 - Most preferred` / `0 - Do not use` | Node affinity keeps pods on s390x nodes in a mixed cluster |
| `resourcesInit.enabled` / `appResourcesPVC.enabled` | `true` / `false` | IBM's `sfg-resources` init image carries the Db2, Oracle and SQL Server JDBC drivers; the chart refuses both at once |
| `setupCfg.db*` | `DB2`, `db2.db2.svc.cluster.local`, `50000`, `SFGDB`, `db2jcc4.jar` | Points at the Db2 from step 02 |
| `dataSetup.enabled` / `upgrade` | `true` / `false` | Fresh database; `05-upgrade-sfg.sh` forces `enabled=false` |
| `ingress.enabled` + `*.ingress.internal.host` | `sfg-asi`/`sfg-ac`/`sfg-api.<domain>` | Creates OpenShift Routes; ASI and API hosts are mandatory |
| `asi`/`ac.backendService.type` | `NodePort` | Default `LoadBalancer` stays Pending without MetalLB |
| `ac.backendService.ports` | `sftp-1` 30201 | SFTP adapter port; for NodePort the chart sets nodePort = port, so it must be in 30000-32767 |
| `asi.backendService.ports` | `adapter-1` 30202 | Spare adapter port; distinct to avoid a NodePort clash |
| `asi`/`ac.networkPolicies.ingress.customPolicies` | allow TCP 30202 / 30201 | Chart denies ingress except Routes and its own ports |
| `purge.schedule` | `0 2 * * *` | Mandatory while purge is enabled |
| `appLogsPVC`, `appDocumentsPVC` | disabled | Logs to pod console; documents in Db2 |

## Log in and smoke test

| UI | URL | First login |
| --- | --- | --- |
| B2Bi dashboard | `https://sfg-asi.<domain>/dashboard` | `admin` / `password`; change it at once |
| File Gateway | `https://sfg-asi.<domain>/filegateway` | `fg_sysadmin`; set its password from the dashboard if the default fails |
| myFileGateway | `https://sfg-asi.<domain>/myfilegateway` | A partner user |
| Property UI | `https://sfg-api.<domain>/propertyUI` | `admin` |

In the dashboard, **Operations > System > Troubleshooter** should show an ASI node and an AC node.

**A. HTTP upload (database, routing, UI).** In File Gateway, create a community, then partners `acme` (producer) and `globex` (consumer). Then create a static routing channel template and a channel acme to globex. Upload a file as `acme` in myFileGateway and confirm it in File Gateway **Activity**.

**B. SFTP through the NodePort (adapter container, Service, network policy).** Create an SSH host identity key in the dashboard. Then create an SFTP Server Adapter listening on `30201`, with the AC node as its environment. Then:

```bash
WORKER=$(oc get nodes -l node-role.kubernetes.io/worker -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')
sftp -P 30201 acme@${WORKER}
```

Menu names in the SFG UIs are from general product knowledge, not verified against 6.2.2.2.

## Troubleshooting

| Symptom | Likely cause | Fix |
| --- | --- | --- |
| `helm template`/`install` fails with a message such as "Please specify the purge schedule" | A field `validation.tpl` requires is empty | Set it; re-run until `helm template` renders |
| `ImagePullBackOff`, `no matching manifest for linux/s390x` | Pinned digest is single-arch | Blank that digest (step 01) and run `05-upgrade-sfg.sh` |
| `ImagePullBackOff`, `unauthorized` | Pull secret missing/misnamed, or key lacks SFG entitlement | Re-run `03-sfg-prereqs.sh`; check the key |
| `db-setup`: cannot connect to the database | Host, port, `dbData` or credentials wrong; Db2 still starting | `oc exec -it db2-0 -n db2 -- su - db2inst1 -c "db2 connect to SFGDB user db2inst1"` |
| `db-setup`: `SQL0964C` transaction log full | Log space too small | Raise `LOGPRIMARY`/`LOGSECOND`, `helm uninstall`, drop and recreate SFGDB, re-run `02` and `04` |
| `db-setup`: page size or tablespace errors | SFGDB created without 32 KB pages | Drop and recreate SFGDB |
| Db2 pod `CrashLoopBackOff` at start | Privileged SCC missing for `db2-sa` | Re-run `02-deploy-db2.sh` |
| SFG pods `Pending` | Not enough CPU/memory on s390x workers | Lower `asi`/`ac`/`api.resources.requests` for the POC |
| ASI restarts on first start | Startup probe exhausted (300 s + 6 x 60 s) | `asi.startupProbe.failureThreshold: 12` |
| Route returns 503 | Pod not Ready, or re-encrypt TLS mismatch | Wait; if persistent, set `*.ingress.internal.tls.enabled` and `*.internalAccess.enableHttps` to `false` |
| SFTP refused on 30201 | Adapter disabled, wrong node or port, or policy missing | Adapter on AC node at 30201; `oc get networkpolicy -n sfg` |
| Backend Service validation error | `nodePort` leftovers or port outside 30000-32767 | Keep port = nodePort inside the range |
| External Db2 unreachable | Default egress allows in-cluster only | `global.networkPolicies.egress.customPolicies` with an `ipBlock` for the DB host:50000 |

## After the POC works

- **SFG 2.0 UI (MVP in this chart):** `setupCfg.enableSfg2: true` plus the Identity Service subchart (`identityService.*`, `identity-client-secret` with `CLIENT_ID`/`CLIENT_SECRET`).
- **Documents on shared storage:** `appDocumentsPVC.enabled: true`, `storageClassName: ocs-storagecluster-cephfs` (RWX), `setupCfg.defaultDocumentStorageType: FS`.
- **Scale out:** `asi`/`ac.replicaCount: 2` with pod anti-affinity, after moving off Db2 CE.
- **MQ between ASI and AC:** `setupCfg.jmsVendor: IBMMQ` and the `jms*` fields.
- **Keep ITXA integration off:** the chart pins ITXA images tagged `x86_64`.

## Sources

- [IBM Helm chart repository](https://github.com/IBM/charts/tree/master/repo/ibm-helm) (chart README, values.yaml and templates read directly)
- [IBM Docs 6.2.2: container images from the Entitled Registry](https://www.ibm.com/docs/en/b2b-integrator/6.2.2?topic=artifacts-downloading-container-images-from-entitled-registry)
- [IBM Docs 6.2.0: init container for external resources](https://www.ibm.com/docs/en/b2b-integrator/6.2.0?topic=container-setting-up-init-external-resources)
- [Sterling B2B Integrator 6.2.2.1 release notes](https://www.ibm.com/support/pages/node/7279974)
- [Connor McGoey: IBM Sterling getting started](https://community.ibm.com/community/user/blogs/connor-mcgoey/2025/08/15/ibm-sterling-getting-started#b2bi-sfg)
- [Connor McGoey: Installing SFG and ITX/ITXA on OpenShift](https://community.ibm.com/community/user/blogs/connor-mcgoey/2024/03/25/sfg-itx-itxa-installation)
- [Connor McGoey: container deployment patterns on Azure](https://community.ibm.com/community/user/blogs/connor-mcgoey/2024/08/20/sde-container-deployment-patterns-azure)
- [Software Product Compatibility Reports](https://www.ibm.com/software/reports/compatibility/clarity/softwareReqsForProduct.html)
