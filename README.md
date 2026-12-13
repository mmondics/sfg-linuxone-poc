# Sterling File Gateway on OpenShift on LinuxONE (POC)

Deploys IBM Sterling File Gateway 6.2.2.2_1 certified containers (Helm chart `ibm-sfg-prod` 3.2.5) on a Red Hat OpenShift cluster running on IBM LinuxONE (s390x), with Db2 Community Edition in-cluster as the database. The web UIs come out through OpenShift Routes. An SFTP adapter is exposed on NodePort 30201.

This is a proof-of-concept setup: Db2 Community Edition is non-production, there is one replica of each SFG component, and the built-in self-signed certificates are used.

> This is a community proof of concept, not an IBM product or IBM-supported deployment. IBM, Sterling, LinuxONE and Db2 are trademarks of IBM. The IBM chart and images are not included: the scripts download the chart and pull the images with your own entitlement key, under IBM's license terms.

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

Run the scripts in order from the repo root. Each one stops with an error message if something it depends on is missing. [What each step does](#what-each-step-does) covers each script in detail.

**1. Set up credentials and log in.** `.env` holds every secret the scripts use and is git-ignored. Get the entitlement key from the IBM Container Library; pick the Db2 password and the SFG system passphrase yourself, and keep the passphrase, because upgrades need it.

```bash
cp .env.example .env              # then fill in ENTITLEMENT_KEY, DB2_PASSWORD, SYSTEM_PASSPHRASE
oc login ...                      # as cluster-admin: the scripts create namespaces, an SCC binding and RBAC
```

**2. Get the chart and check the images.** Downloads the IBM chart and confirms every image it pins can run on s390x, before anything is deployed.

```bash
scripts/00-get-chart.sh           # downloads and unpacks chart ibm-sfg-prod 3.2.5 into ./ibm-sfg-prod (git-ignored)
scripts/01-check-images.sh        # checks each image digest the chart pins has an s390x build (needs skopeo, jq, yq);
                                  # an image reported as CHECK needs its digest blanked in sfg/override.yaml (step 01)
```

**3. Deploy the database.** Db2 Community Edition runs in its own `db2` namespace, and SFG connects to it over JDBC.

```bash
scripts/02-deploy-db2.sh          # Db2 CE StatefulSet with a 50 Gi volume, then creates the SFGDB database
                                  # (32 KB pages, UTF-8, larger transaction logs); about 10 minutes, safe to re-run
```

**4. Install SFG.**

```bash
scripts/03-sfg-prereqs.sh         # sfg namespace, the ibm-entitlement-key pull secret, the system passphrase
                                  # and DB secrets (from .env, never written to files), and the chart's RBAC
scripts/04-install-sfg.sh         # renders build/override.yaml for your cluster's apps domain, validates it,
                                  # then helm install. Blocks 20-30 minutes while the DB setup job loads
                                  # the schema and factory data into SFGDB. First install only.
scripts/status.sh                 # run anytime, e.g. in a second terminal during 04: Helm release, jobs,
                                  # pods, route hosts (the UI URLs) and adapter NodePorts
```

When 04 finishes, log in to the B2Bi dashboard as `admin` / `password`, which forces a password change (see [Log in and smoke test](#log-in-and-smoke-test)).

**5. Optional: set up the demo.** A fictional bank, Lakeshore Savings Bank, sends its daily ACH payment file through File Gateway to Granite Clearing House. Add three values to `.env` first: `SFG_API_USER=admin`, `SFG_API_PASSWORD` (admin's password after the forced change) and `DEMO_PARTNER_PASSWORD` (6+ characters, used by both demo partners).

```bash
scripts/06-configure-demo.sh      # creates the community, the two partners (with myFileGateway logins), a routing
                                  # channel template and the routing channel between them, all through the
                                  # REST API; writes a sample ACH file to build/ and prints how to upload it
# upload that file by hand in myFileGateway as lakeshorebank (step 06 says why it can't be scripted), then:
scripts/06-configure-demo.sh --check ACH_LAKESHORE_<date>_001.txt
                                  # did the file route, and did it reach graniteclearing's mailbox?

scripts/07-configure-sftp.sh      # adds an SFTP server on the AC pod (NodePort 30201): uploads a host key,
                                  # creates the adapter, checks its fingerprint and writes build/sftp/known_hosts;
                                  # prints ready-to-paste sftp commands for both partners
scripts/07-configure-sftp.sh --test
                                  # same, then runs the whole transfer with no browser: sends a file over SFTP
                                  # as the bank, waits for delivery, downloads it as the clearing house, compares
```

Later configuration changes: edit `sfg/override.yaml`, then `scripts/05-upgrade-sfg.sh` (runs `helm upgrade` with `dataSetup.enabled=false`).

## Adapting to your cluster

Nothing in the repo names a particular cluster: the scripts read the apps domain, the API server endpoints and the route hosts at run time. What you may need to change:

| What | Where | Default |
| --- | --- | --- |
| Credentials | `.env` (copy of `.env.example`) | none; required |
| Db2 storage class | `DB2_STORAGE_CLASS` in `.env` | `ocs-storagecluster-ceph-rbd` |
| Release name | `RELEASE` in `.env` | `sfg` |
| Adapter NodePorts (must be free on the cluster) | `asi`/`ac.backendService.ports` and the matching `customPolicies` in `sfg/override.yaml` | 30202, 30201 |
| CPU architecture (another platform than s390x) | `arch` in `sfg/override.yaml`; `nodeSelector` in `db2/db2.yaml` | s390x |
| Demo names | `DEMO_*` in `.env` (step 06) | Lakeshore Savings Bank to Granite Clearing House |
| Address SFTP clients use | `DEMO_SFTP_HOST` in `.env` (step 07) | first worker node's InternalIP |

Namespaces `sfg` and `db2` are fixed: `sfg/rbac.yaml` and `setupCfg.dbHost` depend on them.

## Repository layout

| Path | What it is |
| --- | --- |
| `sfg/override.yaml` | Helm values layered on the chart's `values.yaml`; `CLUSTER_DOMAIN` is filled in at install time |
| `sfg/rbac.yaml` | Role and RoleBinding the chart README asks for |
| `sfg/demo-template.json` | Routing channel template for the demo, as the SFG REST API takes it; `06-configure-demo.sh` fills in the name and file pattern |
| `db2/db2.yaml` | Db2 Community Edition Service and StatefulSet (s390x-pinned, 50 Gi RWO volume) |
| `db2/create-sfgdb.sql` | Creates SFGDB with 32 KB pages and UTF-8, sizes transaction logs |
| `scripts/` | Numbered steps above, plus `status.sh` and `uninstall.sh` |
| `.env.example` | Template for credentials; copy to `.env` (git-ignored) |
| `ibm-sfg-prod/`, `build/` | Downloaded chart; rendered `override.yaml`, `k8s-api-egress.yaml` and the demo's sample file; git-ignored |

## Prerequisites

| Item | Requirement | Check |
| --- | --- | --- |
| OpenShift | 4.19 to 4.22 (chart README), s390x workers | `oc version`; `oc get nodes -L kubernetes.io/arch` |
| Helm | 3.21+ or 4.2+ (chart README) | `helm version` |
| Entitlement key | Covers Sterling File Gateway certified containers | myibm.ibm.com/products-services/containerlibrary |
| Tools | `oc`, `helm`, `skopeo`, `jq` 1.6+, `yq` (mikefarah v4), `curl`; the scripts also run under macOS's bash 3.2 | `which skopeo jq yq curl` |
| Capacity (requests) | About 6 cores / 10 GiB for ASI + AC + API, 2 cores / 8 GiB for Db2, plus 2 cores / 4 GiB for the one-time DB setup job | `oc adm top nodes` |
| Storage | An RWO storage class for Db2 (default `ocs-storagecluster-ceph-rbd`; set `DB2_STORAGE_CLASS` in `.env` otherwise; `02-deploy-db2.sh` stops if the class does not exist). An NFS class works only if the export has `no_root_squash` (see Troubleshooting) | `oc get sc` |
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
Creates the `db2` namespace and the `db2-sa` service account with the privileged SCC (the Db2 CE image adjusts kernel IPC settings at start-up). Creates the `db2-env` secret from `.env` and applies `db2/db2.yaml`, then waits for `Setup has completed` in the Db2 log. If the log reports that instance setup failed, the script stops straight away and prints the first Db2 error (the pod can show Ready while setup fails and restarts). It then creates SFGDB with 32 KB pages and UTF-8 (some SFG tables need 32 KB pages). Transaction logs are sized to 20 primary logs of 256 MB, following B2Bi performance guidance. Re-running the script skips database creation if SFGDB exists.

Db2 Community Edition is capped at 4 cores / 16 GB. Before choosing a tag, confirm in the Software Product Compatibility Report that the Db2 level is supported for B2Bi/SFG 6.2.2. To use Db2 on a RHEL s390x guest instead, run `db2/create-sfgdb.sql` there and change `setupCfg.dbHost`. If that guest is outside the cluster network, also add an egress policy (see Troubleshooting).

### 03: SFG prerequisites
Creates the `sfg` namespace and the pull secret `ibm-entitlement-key`; the chart picks that name up automatically. Also creates the secrets `sfg-system-passphrase-secret` (`SYSTEM_PASSPHRASE`) and `sfg-db-secret` (`DB_USER`, `DB_PASSWORD`), and applies the RBAC. The chart runs under the restricted / restricted-v2 SCCs; no custom SCC is needed.

### 04: install
Renders `build/override.yaml` with the cluster's apps domain and `build/k8s-api-egress.yaml` with the API server endpoints (see below), runs `helm template` as a validation pass, then `helm install --timeout 90m`. The DB setup job is a pre-install hook, so `helm install` is silent for 20-30 minutes while the schema loads. A healthy run goes like this:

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
| `global.networkPolicies.egress.customPolicies` (generated, `build/k8s-api-egress.yaml`) | `allow-k8s-api`: the API server endpoint IPs, TCP 6443 | Chart bug: `np-egress-allow-k8s-endpoints` looks up the `kubernetes` Endpoints in the release namespace instead of `default`, renders with no rules, and the deny-all egress policy blocks SFG pods from the API server. `04`/`05` read the endpoints from `default` and pass this file after `build/override.yaml` |
| `purge.schedule` | `0 2 * * *` | Mandatory while purge is enabled |
| `env.tz` | `UTC` | File Gateway stores Activity times in UTC and shows them as-is under the server time zone label; with `America/New_York` a file uploaded in the evening is stamped the next day and the default Activity search misses it |
| `appLogsPVC`, `appDocumentsPVC` | disabled | Logs to pod console; documents in Db2 |
| `api.env.extraEnvs`: `PROPERTY_b2bapis_userU2022allowSuperUserAccess` | `"true"` | **POC only; do not use in real environments.** Lets superusers call the B2B REST API so `06-configure-demo.sh` can run as `admin`; see step 06 |

### 06: configure the demo

`06-configure-demo.sh` builds option A below through the REST APIs on the API server, so the demo can be rebuilt after a reinstall. The partners are fictional: Lakeshore Savings Bank (`lakeshorebank`, producer) sends its daily ACH payment batch to Granite Clearing House (`graniteclearing`, consumer) in community `finserv_demo`, through template `ach_bank_to_clearing` (Text files matching `.+\.txt`, delivered to `/${ConsumerName}/Inbox` under their original name). Every object is created only if missing, so the script can be re-run. It also writes a sample NACHA-style payroll batch, `build/ACH_LAKESHORE_<date>_001.txt`, and prints the demo steps: upload it in myFileGateway as `lakeshorebank` to `/`, watch it in File Gateway Activity, download it as `graniteclearing`. `06-configure-demo.sh --check <file name>` then confirms the file routed and reached the consumer, or says where it stopped.

The upload is done by hand on purpose, as the live part of the demo, and has to be: File Gateway takes the producer from the user who adds the file, not from the mailbox. A file added through the mailbox API by the API user arrives in `/lakeshorebank` and fails with `NullPointerException ... "producer" is null`. Names, the template and the pattern can be overridden with `DEMO_COMMUNITY`, `DEMO_PRODUCER`, `DEMO_CONSUMER`, `DEMO_TEMPLATE` and `DEMO_FILE_PATTERN` in `.env`.

| Object | API |
| --- | --- |
| Community, partners (user, mailboxes and permissions come with the partner), routing channel, `--check` (`fgarrivedfiles`, `fgroutes`) | B2B REST API, `https://sfg-api.<domain>/B2BAPIs/svc/` (Swagger: `.../B2BAPIs/svc/swagger.json`) |
| Routing channel template (the B2B API has no template resource) | SFG REST API, `https://sfg-api.<domain>/sfgapis/routingchanneltemplates/` (OpenAPI: `.../sfgapis/v3/api-docs`) |

**API user.** The B2B API's login check (`AuthHelper` in `b2biAPIs.jar`) accepts a superuser only when `user.allowSuperUserAccess=true` in `b2bAPIs.properties`; otherwise it needs a user with the `APIUser` permission assigned to the user itself. With the shipped `false`, `admin` and `fg_sysadmin` (`SUPER_USER=1`) get `401 API000472: Unauthorized`, logged as "Invalid username/password combination" even though the password is right.

This POC sets it to `true` from `sfg/override.yaml` (`api.env.extraEnvs`: the container start script, `b2biDockerStart.sh`, turns `PROPERTY_<file>_<key>` variables into properties, with `U2022` for `.`), so the script runs as `admin` and no API user has to be created. It is applied at install time by `04`; on a release installed without it, `05-upgrade-sfg.sh` applies it and restarts only the API pod. Tested on 6.2.2.2: `admin` passes the access check, reads, and creates and deletes objects.

After `04` completes:

1. Log in to the B2Bi dashboard once as `admin` / `password`. It forces a password change.
2. In `.env`: `SFG_API_USER=admin`, `SFG_API_PASSWORD=<the new password>`, and `DEMO_PARTNER_PASSWORD` (6+ characters; it becomes the myFileGateway password of both partners).
3. `scripts/06-configure-demo.sh`, then the upload in option A, then `--check`.

> **Do not do this in a real environment.** It opens the whole B2B REST API (users, partners, certificates, business processes) to every superuser account, which IBM advises against. Remove the `extraEnvs` entry from `sfg/override.yaml`, and give the script a dedicated user instead: in the dashboard, Accounts > User Accounts > Create New Account, local authentication, no superuser group, the `APIUser` permission, and the `fg_architects` and `fg_provisioners` groups; put it in `.env` as `SFG_API_USER` / `SFG_API_PASSWORD`. (This was tested with a user `sfgapi`. If the API answers "Your account has been locked" right after you create or edit the user, close its page in the dashboard: that is the dashboard's edit lock on the record, and it clears within about a minute.)

The template API's field values differ from the UI labels: roles are `P` and `C`, layer types are `FGSYS_PFLT_TEXT` / `FGSYS_CFLT_TEXT`, and the delivery channel template must repeat the template name (without it the create fails with a `NullPointerException` in `cfgapi.log` and HTTP 500).

### 07: add SFTP to the demo

`07-configure-sftp.sh` (run after 06; it uses the same partners) makes the AC server an SFTP endpoint, through the B2B REST API:

1. **Host key** `sfg_demo_sftp_host_key`: an RSA key generated in `build/sftp/` (git-ignored) and uploaded with `sshuseridentitykeys`. The API has no host identity key resource, but B2B Integrator keeps host and user identity keys in the same table (`SSH_KEY_PAIR`), and the adapter takes this key as its host key.
2. **Adapter** `DEMO_SFTP_SERVER`: an SFTP Server Adapter 2.0 (`serviceinstances`) on the AC node (`node1AC1`, read from the AC pod), listening on the `sftp-1` target port of the AC backend Service (30201), password or public-key login, documents stored in Db2.
3. **Check**: waits until the NodePort answers, confirms it presents the uploaded key's fingerprint, and writes `build/sftp/known_hosts` for clients.

`07-configure-sftp.sh --test` then runs the whole flow without a browser: it uploads a copy of the sample ACH file as `lakeshorebank`, waits for File Gateway to route it, downloads it as `graniteclearing` from `/Inbox` and compares the two. Unlike the myFileGateway upload, an SFTP upload is made by the partner itself, so it routes. The login uses `DEMO_PARTNER_PASSWORD` through `SSH_ASKPASS` (OpenSSH 8.4+) or `sshpass`, never on the command line. Clients reach the NodePort on any node's IP; set `DEMO_SFTP_HOST` in `.env` if your workstation reaches the cluster another way.

Service instance API details: `definitionName` takes the type name (`SFTPServerAdapter20`) although the API documents an integer; `description` may not contain spaces; `instParms` is a string of `'Name':'value',` pairs; creating the adapter can outlast the router's 30 s timeout (HTTP 504) while the create goes on; an update must send every field (a partial body fails with a `NullPointerException`); delete takes the numeric `serviceId`, not the name. An adapter created right after a same-named one was deleted was once saved and enabled but not started; disabling and re-enabling it through the API started it, and the script does that if the port does not answer within a minute.

## Log in and smoke test

| UI | URL | First login |
| --- | --- | --- |
| B2Bi dashboard | `https://sfg-asi.<domain>/dashboard` | `admin` / `password`; it forces a change at first login (put the new one in `.env` for step 06) |
| File Gateway | `https://sfg-asi.<domain>/filegateway` | `fg_sysadmin`; set its password from the dashboard if the default fails |
| myFileGateway | `https://sfg-asi.<domain>/myfilegateway` | A partner user: `lakeshorebank` or `graniteclearing` with `DEMO_PARTNER_PASSWORD` once step 06 has run |
| Property UI | `https://sfg-api.<domain>/propertyUI` | `admin` |

In the dashboard, **Operations > System > Troubleshooter** should show an ASI node and an AC node.

**A. HTTP upload (database, routing, UI).** Lakeshore Savings Bank (`lakeshorebank`) sends an ACH payment file to Granite Clearing House (`graniteclearing`). `06-configure-demo.sh` does steps 1 to 4 and writes the sample file; to build the same thing by hand, do steps 1 to 4 in File Gateway (`https://sfg-asi.<domain>/filegateway`, not the B2Bi dashboard) as `fg_sysadmin`. Partner user IDs must be at least 5 characters.

1. **Community.** Participants > Communities > Create: name `finserv_demo`; partners initiate connections to push and to pull files; no listening protocols; no notifications.
2. **Partners.** Participants > Partners > Create, both in community `finserv_demo`, each with a user ID and password:
   - `lakeshorebank`: producer of data, initiates connections.
   - `graniteclearing`: consumer of data, initiates connections to pull files (not "listening").
3. **Routing channel template.** Routes > Templates > Create. The name may hold only letters, digits, spaces and underscores, so `ach_bank_to_clearing`, not `ach-bank-to-clearing`. Use exactly these values (`sfg/demo-template.json` holds the same settings):

   | Page | Setting | Value |
   | --- | --- | --- |
   | Type | Template type | Static |
   | Groups | Producer and consumer group | All Partners |
   | Mailbox paths | Producer mailbox path | `/${ProducerName}` |
   | | Consumer mailbox path | `/${ConsumerName}/Inbox` (not `/Inbox`, which delivers to a system mailbox no partner can see) |
   | Producer file structure | Type / file name pattern | Text / `.+\.txt` (a Java regex that must match the whole name: `.txt` alone matches only 4-character names; `.+` takes any file) |
   | Consumer file structure | Type / file name format | Text / `${ProducerFilename}` (a literal such as `.txt` renames every delivered file to that literal) |

   An empty mailbox path makes the save fail with `NullPointerException ... "mailboxFormat" is null` in the ASI log rather than a validation message. To change a template that a channel uses, delete the channel first and recreate it afterwards.
4. **Routing channel.** Routes > Channels > Create: template `ach_bank_to_clearing`, producer `lakeshorebank`, consumer `graniteclearing`.
5. **Send.** In a private browser window (File Gateway and myFileGateway share a host, so a normal window reuses the `fg_sysadmin` session, which myFileGateway rejects with "The user (fg_sysadmin) is not allowed to use this application"), log in to `https://sfg-asi.<domain>/myfilegateway` as `lakeshorebank`. Upload Files: Mailbox Path **`/`**, file `build/ACH_LAKESHORE_<date>_001.txt` (or any small `.txt`). Check that the dropdown really shows `/` before Send; it defaults to `/Inbox`. myFileGateway shows paths relative to the partner's home mailbox: `/` is `/lakeshorebank`, the producer mailbox the template watches; `/Inbox` is `/lakeshorebank/Inbox`, where files *to* lakeshorebank land, and is not routed. Large files through the browser can fail with `Early EOF`; use SFTP for those.
6. **Watch.** In File Gateway, Routes > Activity, search. The file shows Routed, delivery Complete; open it for the event timeline. Use "Change to local time zone" (top right) so times match your clock; the server runs on UTC (see `env.tz`). A failed file shows its `FG_` error code here, and after a template fix it can be replayed.
7. **Receive.** Log in to myFileGateway as `graniteclearing`: Download Files shows the file under `/Inbox` with its original name.

Check from the workstation (uses `SFG_API_USER` / `SFG_API_PASSWORD` from `.env`):

```bash
scripts/06-configure-demo.sh --check ACH_LAKESHORE_<date>_001.txt
# arrived file: Routed / route: graniteclearing Complete / Delivered: ...
```

Or from Db2 (state `Routed`, delivered message in `/graniteclearing/Inbox`):

```bash
oc exec db2-0 -n db2 -- su - db2inst1 -c "db2 connect to SFGDB >/dev/null; \
  db2 \"select varchar(file_name,40), varchar(mailbox_path,20), varchar(state,12) from fg_arrivedfile order by createts desc fetch first 5 rows only\"; \
  db2 \"select varchar(b.path,20), varchar(m.message_name,40) from mbx_message m join mbx_mailbox b on m.mailbox_id=b.mailbox_id order by m.message_id desc fetch first 5 rows only\""
```

**B. SFTP through the NodePort (adapter container, Service, network policy).** The same transfer over SFTP. `07-configure-sftp.sh` creates the host key and the adapter (step 07) and prints these commands with your node IP filled in; `--test` runs them for you.

```bash
WORKER=$(oc get nodes -l node-role.kubernetes.io/worker -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')
# as the producer: put the file in its home directory "/" (not "/Inbox"); password = DEMO_PARTNER_PASSWORD
sftp -P 30201 -o UserKnownHostsFile=build/sftp/known_hosts lakeshorebank@${WORKER}
sftp> put build/ACH_LAKESHORE_<date>_001.txt
# as the consumer, once Activity shows it delivered
sftp -P 30201 -o UserKnownHostsFile=build/sftp/known_hosts graniteclearing@${WORKER}
sftp> get Inbox/ACH_LAKESHORE_<date>_001.txt
```

Both options were run on 6.2.2.2: option A by hand and with `06-configure-demo.sh`, option B with `07-configure-sftp.sh --test` (the menu paths, the template name rule, the regex and variable behaviour, the API details and the error messages above are observed).

## Troubleshooting

| Symptom | Likely cause | Fix |
| --- | --- | --- |
| `helm template`/`install` fails with a message such as "Please specify the purge schedule" | A field `validation.tpl` requires is empty | Set it; re-run until `helm template` renders |
| `ImagePullBackOff`, `no matching manifest for linux/s390x` | Pinned digest is single-arch | Blank that digest (step 01) and run `05-upgrade-sfg.sh` |
| `ImagePullBackOff`, `unauthorized` | Pull secret missing/misnamed, or key lacks SFG entitlement | Re-run `03-sfg-prereqs.sh`; check the key |
| `postinstall-patch-ingress-job` hangs; log repeats `dial tcp 172.30.0.1:443: i/o timeout` | No egress rule to the API server (chart bug above); install was run without `build/k8s-api-egress.yaml` | When `helm install` finishes, run `05-upgrade-sfg.sh`; the job runs again as a post-upgrade hook and patches the Routes' destination CA |
| `db-setup`: cannot connect to the database | Host, port, `dbData` or credentials wrong; Db2 still starting | `oc exec -it db2-0 -n db2 -- su - db2inst1 -c "db2 connect to SFGDB user db2inst1"` |
| `db-setup`: `SQL0964C` transaction log full | Log space too small | Raise `LOGPRIMARY`/`LOGSECOND`, `helm uninstall`, drop and recreate SFGDB, re-run `02` and `04` |
| `db-setup`: page size or tablespace errors | SFGDB created without 32 KB pages | Drop and recreate SFGDB |
| Db2 pod `CrashLoopBackOff` at start | Privileged SCC missing for `db2-sa` | Re-run `02-deploy-db2.sh` |
| Db2 log: home directory `/database/config/db2inst1` `is not owned by the user "db2inst1"` | NFS storage class exports with `root_squash`, so Db2 cannot change file ownership | Add `no_root_squash` to the export on the NFS server and run `exportfs -ra`, then delete the `db2` StatefulSet and PVC `db2vol-db2-0` (files from the failed attempt keep the wrong owner) and re-run `02-deploy-db2.sh` |
| SFG pods `Pending` | Not enough CPU/memory on s390x workers | Lower `asi`/`ac`/`api.resources.requests` for the POC |
| ASI restarts on first start | Startup probe exhausted (300 s + 6 x 60 s) | `asi.startupProbe.failureThreshold: 12` |
| Route returns 503 | Pod not Ready, or re-encrypt TLS mismatch | Wait; if persistent, set `*.ingress.internal.tls.enabled` and `*.internalAccess.enableHttps` to `false` |
| SFTP refused on 30201 | Adapter missing, disabled or not started, wrong node or port, or policy missing | Re-run `07-configure-sftp.sh` (it re-enables an adapter that does not answer); check the adapter is on the AC node at 30201; `oc get networkpolicy -n sfg` |
| `sftp`: `Host key verification failed` | The host key changed (for example after a reinstall) and `build/sftp/known_hosts` is stale | Re-run `07-configure-sftp.sh`; it rewrites the file after checking the fingerprint against SFG |
| Backend Service validation error | `nodePort` leftovers or port outside 30000-32767 | Keep port = nodePort inside the range |
| External Db2 unreachable | Default egress allows in-cluster only | `global.networkPolicies.egress.customPolicies` with an `ipBlock` for the DB host:50000 |
| `05-upgrade-sfg.sh` fails: `conflict with "kubectl-patch" ... .spec.egress` | A resource Helm owns was changed with `oc patch`; Helm 4 uses server-side apply and will not overwrite another field manager | `scripts/05-upgrade-sfg.sh --force-conflicts` (extra arguments go to `helm upgrade`) |
| Browser: `PR_ADDRESS_NOT_AVAILABLE_ERROR` for `sfg-asi.<domain>` | The workstation cannot reach the cluster: VPN down or reconnected (`curl` from the same machine fails too) | Reconnect the VPN and restart the browser |
| No Participants menu | Logged in to the B2Bi dashboard (`/dashboard`), not File Gateway | Open `https://sfg-asi.<domain>/filegateway` |
| myFileGateway: "The user (fg_sysadmin) is not allowed to use this application" | Same host as File Gateway, so the browser reuses the admin session | Private window, log in as a partner |
| Uploaded file never appears in Activity; it sits in the partner's `/Inbox` | Uploaded to `/Inbox` (the dropdown default), which is the partner's delivery mailbox | Upload to `/` |
| Activity: Failed, `FG_0550: No routing channels matched the producer file structure` | File name does not match the template's pattern (a Java regex over the whole name) | Fix the pattern (`.+\.txt`), then Replay the file in Activity |
| Activity: Failed, `"producer" is null` | File added by a user that belongs to no partner (for example through the mailbox API as the API user) | Upload as the producer partner |
| Activity search empty although the file was delivered | Server time zone other than UTC: Activity times are stored in UTC and the default search misses "future" files | `env.tz: "UTC"` (the shipped value); otherwise widen the date range past today |
| B2B API `401 API000472: Unauthorized` | Wrong password (the dashboard forces a change at first login), or a superuser without `user.allowSuperUserAccess=true`, or a non-superuser without an explicitly assigned `APIUser` permission | Step 06 |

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
