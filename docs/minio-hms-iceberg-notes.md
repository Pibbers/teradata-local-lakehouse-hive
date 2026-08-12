# Getting MinIO + Hive Metastore to Manage Iceberg Tables — Build Notes

This doc captures the hard-won configuration details for the MinIO + Hive
Metastore (HMS) half of the stack — the pieces that make HMS a working
Iceberg catalog backed by S3-compatible storage. For Teradata-engine-side
OTF flags and diagnostics, see
[setup-td-express-20.md](setup-td-express-20.md); this doc is the
Docker/Hive/MinIO counterpart.

## 1. The base Hive Metastore image needs jars that aren't in a stock build

`docker/hive-metastore/Dockerfile` builds on top of a Hadoop 3.1.0 / Hive
3.1.3 base image, which ships with **no S3 support and no Iceberg support**
out of the box. Three jars had to be added before HMS could act as an
Iceberg catalog against MinIO:

| Jar | Why |
|---|---|
| `hadoop-aws-3.1.0.jar` + `aws-java-sdk-bundle-1.11.271.jar` | Provides `S3AFileSystem` — without it Hadoop has no S3 client at all (`No FileSystem for scheme: s3a`). Versions must match the base image's Hadoop version exactly; mismatched `hadoop-aws`/`aws-java-sdk-bundle` versions throw `NoSuchMethodError` at runtime, not at startup. |
| `mysql-connector-java-8.0.30.jar` | JDBC driver for the metastore's own backend DB (MySQL) — separate concern from S3/Iceberg, but easy to forget when the base image was built for Derby. |
| `iceberg-hive-runtime-1.6.1.jar` | Provides `HiveIcebergStorageHandler` / `HiveIcebergSerDe`. **This is the nasty one** — without it, HMS accepts the table registration fine, PyIceberg writes the Parquet data files to MinIO successfully, but the Iceberg **snapshot commit silently fails** on the HMS side. Symptoms look like a storage or network problem (data files exist in the bucket, but the table has no snapshot / query returns nothing) when the real cause is a missing catalog jar. |

Takeaway: if data lands in the bucket but the table looks empty/uncommitted,
check the HMS container logs for `ClassNotFoundException` around
`HiveIcebergStorageHandler` before chasing a networking or credentials
lead.

## 2. Three systems, three opinions about the S3 URI scheme

This was the single most confusing issue to track down, because each
component silently assumes a different scheme is "the" scheme:

- **Teradata `DATALAKE` (`STORAGE_LOCATION`)** — must be `s3://`. Using
  `s3a://` here doesn't error clearly; Teradata misidentifies the location
  as Azure storage (error 7825).
- **PyIceberg client** (`scripts/create_iceberg.py`) — also uses `s3://`
  for the warehouse/table location. It doesn't care about the scheme
  string itself; `PyArrowFileIO` resolves everything through the
  `s3.*` catalog properties (endpoint, access key, path-style) regardless
  of whether the URI says `s3` or `s3a`.
- **Hive Metastore / Hadoop** — natively only registers a filesystem
  implementation for `s3a://` (via `hadoop-aws`). Hadoop 3.x has **no
  built-in `s3://` filesystem**, so when HMS/Hadoop code paths need to
  resolve a `s3://...` URI (which is what Teradata's OTF engine sends
  through the catalog), it fails with `No FileSystem for scheme: s3`
  unless something tells it otherwise.

The fix, in `docker/hive-metastore/hive-site.xml`, is to alias the plain
`s3` scheme onto the same S3A implementation used for `s3a`:

```xml
<property>
  <name>fs.s3.impl</name>
  <value>org.apache.hadoop.fs.s3a.S3AFileSystem</value>
</property>
```

`S3AFileSystem` always reads credentials from the `fs.s3a.*` keys
regardless of which scheme (`s3` or `s3a`) triggered its use, so a single
set of `fs.s3a.endpoint` / `fs.s3a.access.key` / `fs.s3a.secret.key`
properties covers both.

**Rule of thumb for this stack:** Teradata talks `s3://`, HMS/Hadoop needs
to be taught to accept `s3://` via the `fs.s3.impl` alias, and PyIceberg
doesn't care either way. Don't try to make everything consistently use
`s3a://` — Teradata will reject it.

## 3. MinIO must run in plain HTTP, path-style mode — and every layer needs telling

MinIO in this lab setup has no TLS and expects path-style bucket addressing
(`http://host:port/bucket/key`, not `http://bucket.host/key`). This has to
be configured **independently in three places**, because none of them
inherit it from each other:

- **HMS** (`hive-site.xml`): `fs.s3a.path.style.access = true`, plain
  `http://` endpoint.
- **Teradata DATALAKE** (`05_otf_setup.sql`): `S3_PATH_STYLE_ACCESS('true')`,
  `S3_SSL_ENABLED('false')`.
- **Teradata NOS** (`dbscontrol`, see setup-td-express-20.md): flag 134
  (path-style) and flag 101 (disable HTTPS) — these are engine-level
  defaults, not per-object-table settings, so they're one-time host
  configuration rather than something set in SQL.

Missing any one of these gives a 403/404 (path-style) or a TLS
handshake timeout (SSL), and the error surfaces on whichever layer is
missing the setting — not necessarily the one that's actually
misconfigured, so a 403 on a Teradata read doesn't rule out an HMS-side
cause.

## 4. HMS Thrift has no auth — but Teradata still needs *something*

HMS's Thrift endpoint (port 9083) does not authenticate client
connections at all. But `CREATE DATALAKE ... EXTERNAL SECURITY DEFINER
TRUSTED CATALOG hms_catalog_auth` requires a non-empty user/password on
the Teradata side (empty credentials → error 3706). The convention used
here is a placeholder `'anonymous'/'anonymous'` — it's never actually
checked by HMS, it just satisfies Teradata's syntax requirement.

Don't confuse this with `HIVE_DB_USER` / `HIVE_DB_PASSWORD` in `.env` —
those are real MySQL credentials for HMS's *own* backend database
connection, a completely separate auth path from the Thrift-facing
"catalog auth" Teradata uses.

Related, and easy to get backwards: the `DATALAKE` object and its auth
objects (`hms_catalog_auth`, `minio_storage_auth`) must live in
`TD_SERVER_DB`, using `DEFINER TRUSTED` (not `INVOKER TRUSTED`). `DEFINER
TRUSTED` resolves auth objects from the *object's own* database
(`TD_SERVER_DB`, where `DATALAKE`s always live); `INVOKER TRUSTED` would
resolve from the session user's home database instead, which throws error
6938 when connected as `dbc`. This is the opposite convention from the NOS
foreign tables in `01`/`02`, whose auth objects live in `lakehouse_demo`
because a foreign table's owner database *is* the session's database.

## 5. Iceberg commits need Hive's lock manager, tuned generously

`create_iceberg.py` writes 7 snapshots back-to-back (one `table.append()`
per data slot). Iceberg's `HiveCatalog` uses Hive's own lock manager to
guarantee that each snapshot swap is atomic (compare-and-swap on the
table's metadata pointer). The defaults were too aggressive for rapid
sequential commits, so `hive-site.xml` raises:

```xml
<property><name>hive.support.concurrency</name><value>true</value></property>
<property><name>hive.lock.manager</name><value>org.apache.hadoop.hive.ql.lockmgr.EmbeddedLockManager</value></property>
<property><name>iceberg.hive.lock-timeout-ms</name><value>180000</value></property>
```

Without concurrency support enabled, or with a too-short lock timeout,
back-to-back appends intermittently fail to acquire the commit lock.

## 6. Schema init has to be idempotent across container restarts

The base image's entrypoint runs `schematool -dbType mysql -initSchema`
on every container start, with `|| echo "Schema already exists..."` so a
restart against an already-initialized MySQL schema doesn't crash the
container. Combined with `hive.metastore.schema.verification = false`,
this lets `docker compose restart hive-metastore` (or a full
`reset_demo.sh` cycle against a fresh MySQL volume) work without manual
schema bookkeeping either way — first boot initializes, every subsequent
boot no-ops.

## 7. Startup ordering: buckets before the metastore, not just "MinIO is up"

`docker-compose.yml` has `hive-metastore` depend on **both**:

```yaml
depends_on:
  mysql:
    condition: service_healthy
  minio-init:
    condition: service_completed_successfully
```

`minio-init` is a one-shot `mc` container that creates the `raw` and
`iceberg` buckets. Depending only on MinIO's own healthcheck isn't enough
— MinIO can be up and answering health pings before the buckets it needs
(`hive.metastore.warehouse.dir = s3a://iceberg/warehouse`) actually exist.
Waiting for `minio-init` to *complete* (not just for `minio` to be
healthy) closes that race.

## Summary: where to look when something breaks

| Symptom | Likely layer |
|---|---|
| Data files appear in MinIO but table has no snapshot / reads nothing | Missing `iceberg-hive-runtime` jar on HMS — check HMS logs for `ClassNotFoundException` |
| `No FileSystem for scheme: s3` in HMS logs | Missing `fs.s3.impl` alias in `hive-site.xml` |
| Teradata error 7825 | `STORAGE_LOCATION` uses `s3a://` instead of `s3://` |
| Teradata error 3706 on `CREATE DATALAKE` | Empty catalog/storage auth credentials — use placeholder values |
| Teradata error 6938 on `CREATE DATALAKE` | Auth objects created with `INVOKER TRUSTED` or outside `TD_SERVER_DB` |
| 403/404 from MinIO | Path-style access not enabled on whichever layer issued the request |
| Intermittent commit failures during bulk `append()` | Hive lock timeout too low / concurrency not enabled |
| HMS container loops on schema errors after a restart | `schema.verification` not disabled, or `initSchema` not idempotent |
