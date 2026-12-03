# MySQL → Postgres Query → Iceberg (and Valkey) Pipeline

This example uses Spring Cloud Data Flow (SCDF) to poll new financial trade settlements from MySQL, transform them with a Postgres SQL query, and write them to an Apache Iceberg table on S3-compatible storage (MinIO). A second stream taps the transformed records and caches them in Valkey.

![Architecture](img_6.png)

```
MySQL --> [jdbc source] --> [postgres-query processor] --> [iceberg-s3-sink] --> MinIO (Iceberg)
                                       |
                                       +--(tap)--> [valkey-sink] --> Valkey
```

## Prerequisites

- Java 17+, Maven, `git`, `wget`
- Podman
- Every command is run from the **project root** (`data-orchestration-with-scdf-showcase`) unless noted
- Several components run in the foreground. **Open a new terminal for each one marked "(new terminal)"**

| Component | Port(s) | Credentials |
|---|---|---|
| RabbitMQ (messaging) | 5672, 15672 | guest / guest |
| MySQL | 3306 | root / root |
| Postgres | 5432 | postgres (no password) |
| Valkey | 6379 | none |
| MinIO (S3) | 9000 (API), 9001 (UI) | admin / password123 |
| SCDF Server | 9393 | none |

---

## Step 1: Get and build the code (first time only)

```shell
git clone https://github.com/ggreen/data-orchestration-with-scdf-showcase.git
cd data-orchestration-with-scdf-showcase
mvn -Dmaven.test.skip=true package
```

## Step 2: Start Spring Cloud Data Flow

Follow [00_Install_SCDF.md](../00_Install_SCDF.md) to download the SCDF jars and start RabbitMQ, Skipper and the Data Flow server. In short (each in its own terminal):

```shell
podman network create data-orchestration     # ignore the error if it already exists
deployment/local/podman/rabbit/start.sh      # (new terminal)
deployment/local/dataflow/start-skipper.sh   # (new terminal)
deployment/local/dataflow/start-df-server.sh # (new terminal)
```

Verify the dashboard opens: <http://localhost:9393/dashboard>

> Alternative: Tanzu Data Flow — see the [Tanzu Data Flow getting started guide](https://techdocs.broadcom.com/us/en/vmware-tanzu/data-solutions/tanzu-data-flow/2-1/tdf-tanzu/getting-started.html).

## Step 3: Start the data infrastructure

Each command runs in the foreground, so use a **new terminal** for each.

```shell
./deployment/local/mysql/start-mysql.sh       # MySQL
deployment/local/podman/postgres/start.sh     # Postgres
deployment/local/podman/valkey/start.sh       # Valkey
deployment/local/podman/s3/start-s3.sh        # MinIO
```

Confirm all containers are running:

```shell
podman ps --format "{{.Names}}\t{{.Status}}"
```

You should see `rabbitmq`, `mysql`, `postgresql`, `valkey` and `s3`.

## Step 4: Create the source table in MySQL

Open the MySQL CLI:

```shell
./deployment/local/podman/mysql/mysql-cli.sh
```

Run:

```sql
CREATE TABLE trade_settlement (
    trade_id VARCHAR(64) NOT NULL,
    cusip VARCHAR(20) NOT NULL,
    participant_id VARCHAR(20) NOT NULL,
    shares INT NOT NULL,
    settlement_amount DECIMAL(15, 2) NOT NULL,
    settlement_status VARCHAR(20) NOT NULL,
    last_updated TIMESTAMP DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    processed_flg VARCHAR(20) DEFAULT NULL,
    PRIMARY KEY (trade_id)
);
```

> Do not insert data yet. The stream isn't running, and rows are easier to follow once it is (Step 9).

Leave this terminal open or type `exit`.

## Step 5: (Optional) Create the Postgres position table

The stream's `postgres-query` processor only runs a `SELECT` transformation, so this table is not required by the stream. It is provided for querying or upserting positions.

```shell
podman exec -it postgresql psql -U postgres -d postgres
```

```sql
CREATE SCHEMA IF NOT EXISTS financial;

CREATE TABLE financial.settlement_positions (
    trade_id VARCHAR(64) PRIMARY KEY,
    cusip VARCHAR(20) NOT NULL,
    participant_id VARCHAR(20) NOT NULL,
    shares INT NOT NULL,
    settlement_amount NUMERIC(15, 2) NOT NULL,
    settlement_status VARCHAR(20) NOT NULL,
    processed_at TIMESTAMP DEFAULT NOW()
);
```

## Step 6: Create the MinIO bucket

1. Open <http://127.0.0.1:9001> and log in with `admin` / `password123`.
2. Create a bucket named **`iceberg-bucket`**.

![Create bucket](img_5.png)

## Step 7: Register the applications in Data Flow

### 7a. Register the standard apps (jdbc source)

The `jdbc` source is part of the Spring Cloud Stream app starters. In the dashboard open **Apps → Add Application(s) → Import application starters from dataflow.spring.io** and import the **Stream application starters for RabbitMQ / Maven**.

![Add applications](img.png)

Confirm `jdbc` appears in the list as a **source**.

### 7b. Register the Valkey sink

In **Add Application(s) → Register one or more applications**, enter these properties:

```properties
sink.valkey-sink=maven://com.github.ggreen:valkey-sink:0.0.1
sink.valkey-sink.bootVersion=3
```

### 7c. Register the custom Postgres processor and Iceberg sink

Generate the register scripts:

```shell
echo app register --name postgres-query --type processor --bootVersion 3 --uri file://$PWD/applications/processors/postgres-query-processor/target/postgres-query-processor-0.0.1-SNAPSHOT.jar --metadataUri file://$PWD/applications/processors/postgres-query-processor/target/postgres-query-processor-0.0.1-SNAPSHOT-metadata.jar > runtime/scripts/postgres-query-processor.shell

echo app register --name iceberg-s3-sink --type sink --bootVersion 3 --uri file://$PWD/applications/sinks/iceberg-s3-sink/target/iceberg-s3-sink-0.0.1-SNAPSHOT.jar --metadataUri file://$PWD/applications/sinks/iceberg-s3-sink/target/iceberg-s3-sink-0.0.1-SNAPSHOT-metadata.jar > runtime/scripts/iceberg-s3-sink-register.shell
```

Run them with the Data Flow shell:

```shell
java -jar runtime/scdf/spring-cloud-dataflow-shell-2.11.5.jar --dataflow.uri=http://localhost:9393 --spring.shell.commandFile=runtime/scripts/postgres-query-processor.shell
java -jar runtime/scdf/spring-cloud-dataflow-shell-2.11.5.jar --dataflow.uri=http://localhost:9393 --spring.shell.commandFile=runtime/scripts/iceberg-s3-sink-register.shell
```

Verify at <http://localhost:9393/dashboard/index.html#/apps> that these are registered: `jdbc` (source), `postgres-query` (processor), `iceberg-s3-sink` (sink), `valkey-sink` (sink).

## Step 8: Create and deploy the streams

### 8a. Main stream: MySQL → Postgres query → Iceberg

1. Open **Streams → Create stream(s)** in the dashboard.
2. Paste the definition below. **Replace `/ABSOLUTE/PATH/TO/data-orchestration-with-scdf-showcase`** with the output of `echo $PWD` from the project root.

```
mysql-to-iceberg=jdbc --update="update trade_settlement set processed_flg = 'Y';" --query="SELECT *  FROM trade_settlement  WHERE processed_flg <> 'Y'     OR processed_flg IS NULL;" --password=root  --username=root --url="jdbc:mariadb://localhost:3306/mysql?allowPublicKeyRetrieval=true&useSSL=false" --spring.sql.init.platform=mysql  --fixed-delay=1000 | postgres-query --query.processor.sql="SELECT :trade_id as trade_id, :cusip as cusip, :shares as shares, :settlement_amount as settlement_amount, lower(:participant_id) as participant_id, lower(:settlement_status) as settlement_status, :last_updated as last_updated,:processed_flg as processed_flg;" --spring.datasource.username=postgres --spring.datasource.url="jdbc:postgresql://localhost:5432/postgres" | iceberg-s3-sink --server.port=9099 --spring.config.import="optional:file:/ABSOLUTE/PATH/TO/data-orchestration-with-scdf-showcase/applications/sinks/iceberg-s3-sink/src/main/resources/application-finanicial-settlement.yml"
```

3. Click **Create stream**, then **Deploy** it (default deployment properties are fine).
4. Wait until the stream status is **deployed** (refresh the Streams page).

How it works:
- `jdbc` polls MySQL every second (`--fixed-delay=1000`) for rows where `processed_flg` is not `Y`, then marks all rows `Y`.
- `postgres-query` runs the SQL in Postgres to lower-case `participant_id` and `settlement_status`.
- `iceberg-s3-sink` writes the rows to the Iceberg table `default_db.trade_settlement` in `s3a://iceberg-bucket/warehouse`, using the settings in [application-finanicial-settlement.yml](../../applications/sinks/iceberg-s3-sink/src/main/resources/application-finanicial-settlement.yml).

![Main stream](img_1.png)

### 8b. Tap stream: copy the records to Valkey

Create and deploy a second stream with this definition:

```
mysql-to-valkey=:mysql-to-iceberg.postgres-query > valkey-sink --valKey.consumer.key.prefix="trade_settlement-" --valKey.consumer.key.field="trade_id"
```

![Valkey tap stream](img_2.png)

Both streams must show **deployed** before continuing.

## Step 9: Test the pipeline

### 9a. Insert trades into MySQL

```shell
./deployment/local/podman/mysql/mysql-cli.sh
```

```sql
INSERT INTO trade_settlement (trade_id, cusip, participant_id, shares, settlement_amount, settlement_status) VALUES
('T-1001', '594918104', 'Financial-8821', 5000, 750000.00, 'PENDING'),
('T-1002', '037833100', 'Financial-4410', 12000, 2160000.00, 'SETTLED'),
('T-1004', '594918104', 'Issuer-1042', 12000, 4920000.50, 'SETTLED'),
('T-1005', '037833100', 'Issuer-4421', 3500, 785750.00, 'PENDING'),
('T-1006', '023135106', 'Issuer-8812', 15000, 2175000.00, 'FAILED'),
('T-1007', '88160R101', 'Issuer-3305', 600, 240000.00, 'SETTLED'),
('T-1008', '459200101', 'Issuer-9901', 4500, 630000.75, 'PENDING'),
('T-1009', '68389X105', 'Issuer-5510', 25000, 3125000.00, 'SETTLED'),
('T-1010', '191216100', 'Issuer-1204', 1800, 342000.00, 'CANCELLED'),
('T-1011', '78462F103', 'Issuer-8812', 9200, 1840000.25, 'PENDING'),
('T-1012', '254687106', 'Issuer-6639', 500, 72500.00, 'SETTLED'),
('T-1013', '931142103', 'Issuer-4421', 11000, 1980000.00, 'FAILED');
```

### 9b. Verify MySQL rows were marked processed

Within a few seconds:

```sql
SELECT trade_id, processed_flg FROM trade_settlement;
```

Every row should show `processed_flg = 'Y'`.

### 9c. Verify Valkey

```shell
podman exec valkey valkey-cli keys 'trade_settlement-*'
podman exec valkey valkey-cli get trade_settlement-T-1001
```

You should see one key per trade.

![Valkey keys](img_3.png)

### 9d. Verify Iceberg in MinIO

In the MinIO UI (<http://127.0.0.1:9001>) browse to **iceberg-bucket → warehouse → default_db → trade_settlement**. You should see:
- `data/` — Parquet data files
- `metadata/` — Iceberg metadata (`*.metadata.json`, manifests, snapshots)

![Iceberg records](img_4.png)

## Step 10: Re-run (replay) the test

To resend all existing rows through the pipeline, reset the flag in MySQL:

```sql
UPDATE trade_settlement SET processed_flg = 'N';
SELECT trade_id, processed_flg FROM trade_settlement;
```

Within a second, the rows are re-sent to Iceberg and Valkey, and the flag returns to `Y`.

## Troubleshooting

| Symptom | Check |
|---|---|
| Stream stuck in `deploying` or `failed` | Dashboard → Streams → the stream → app instances → view logs. Confirm RabbitMQ, Skipper and the Data Flow server are running. |
| `jdbc` can't connect | MySQL is up (`podman logs mysql`) and credentials are root/root. |
| Iceberg sink can't connect | The `iceberg-bucket` bucket exists, MinIO is running, and the `spring.config.import` path in the stream definition is correct (absolute path). |
| No data flows | Ensure rows have `processed_flg` NULL or `N` (see Step 10). |
| Port 9099 in use | Change `--server.port` in the `iceberg-s3-sink` definition. |

## Clean up

Undeploy and destroy the streams from the dashboard, then stop the containers (`podman stop mysql postgresql valkey s3 rabbitmq`). They were started with `--rm`, so they are removed on stop. MinIO data persists in the `minio_data` volume.
