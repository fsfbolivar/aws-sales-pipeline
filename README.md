# AWS Sales Pipeline

A small, serverless, event-driven data pipeline on AWS. Dropping a CSV into S3 triggers validation, a PySpark conversion to Parquet, and a dbt build that produces a sales summary table, all orchestrated by Step Functions, with CI/CD through GitHub Actions and no long-lived AWS keys.

It is a port of an earlier GCP pipeline (CSV → BigQuery raw → dbt staging → dbt marts → `unique` / `not_null` tests) to AWS, using a medallion layout.

> **This is a portfolio/demo project.** It processes a tiny sample file and is built to show design decisions, not throughput. See [Demo vs production](#demo-vs-production) for what I would change before running it for real.

## Architecture

```mermaid
flowchart LR
    subgraph S3["S3 data lake (versioned, SSE-S3, TLS-only)"]
        L[("landing/<br/>CSV")]
        R[("raw/<br/>Parquet, partitioned")]
        M[("marts/<br/>dbt tables")]
    end
    L -- "Object Created" --> EB[EventBridge rule]
    EB -- StartExecution --> SF
    subgraph SF["Step Functions (Standard)"]
        V["ValidateFile<br/>Lambda"] --> G["RunGlueJob<br/>Glue PySpark"] --> D["RunDbt<br/>ECS Fargate"] --> OK["NotifySuccess<br/>SNS"]
        V -. error .-> F["NotifyFailure, then Fail"]
        G -. error .-> F
        D -. error .-> F
    end
    L --> G
    G -- "Parquet + load_timestamp" --> R
    D -- "dbt build via Athena + Glue Catalog" --> M
```

| Layer | Where | What happens |
|---|---|---|
| Landing | `s3://…/landing/sales/ingestion_date=YYYY-MM-DD/` | CSV exactly as received (a Glue crawler exists only for schema discovery; it is not part of the pipeline) |
| Raw | `s3://…/raw/sales_raw/` + Glue table `sales_raw.sales_raw` | Typed Parquet, partitioned by `ingestion_date`, with `load_timestamp` |
| Staging | Athena view `dbt_dev_staging.stg_sales` | Cleaned columns, `total_amount`, null keys removed |
| Marts | Athena table `dbt_dev_marts.sales_summary` | Per-product orders, units, revenue, average order value |

Equivalent GCP pieces, for reference: GCS → S3, BigQuery load with `WRITE_TRUNCATE` → Glue job with `overwrite`, BigQuery → Athena + Glue Data Catalog, `dbt-bigquery` → `dbt-athena`.

### Failure handling

- `ValidateFile` checks the key pattern, date, file size, header and that there is at least one data row. A bad file **fails in about a second**, before any Glue or Fargate cost, and sends a failure email with the error.
- Retries exist only for transient errors (Lambda service errors, Glue `ConcurrentRunsExceededException`). `RunDbt` is not retried: a failing test is deterministic, so a retry would only cost money.
- The Glue and dbt tasks have timeouts (the Lambda has its own), and every processing task has a `Catch` that routes to an SNS notification and a `Fail` state.
- Events are delivered at least once and the pipeline is idempotent: the Glue job overwrites raw and dbt rebuilds its models.

### CI/CD

```mermaid
flowchart LR
    PR[Pull request] --> C1[static-checks] --> C2["dbt-build<br/>role: gha-ci (pull_request only)"] --> CI[("Athena schemas dbt_ci_*<br/>S3 prefix ci/")]
    MAIN[Merge to main] --> DEP["deploy<br/>role: gha-deploy (main only)"] --> ECR[("ECR image<br/>tag = git SHA")] --> TD[New ECS task definition revision]
```

- GitHub Actions authenticates to AWS with **OIDC**; there are no access keys in the repo or in GitHub secrets.
- Two roles with different trust and different permissions. Each trust policy matches the **exact** `sub` claim of the token (including the numeric repo and owner IDs GitHub emits for this repo), not a wildcard.
- `main` is protected: changes go through a pull request and both checks must pass.
- PRs run `dbt build` against an isolated `dbt_ci` schema. The CI role can read `raw` but can only write to `dbt_ci*` databases and the `ci/` prefix.

## Key decisions

| Decision | Why | Trade-off |
|---|---|---|
| Athena + `dbt-athena` instead of Redshift Serverless | Pay per data scanned, no idle cost, no cluster to manage; fits a small demo | No `MERGE` on plain Parquet tables; lower concurrency and no query tuning knobs |
| Glue PySpark for CSV → Parquet | Explicit schema, partitioned output, closest to the Spark skills I want to show | Overkill for 8 rows; for this volume Athena CTAS would be simpler and cheaper |
| `overwrite` on raw | Same semantics as `WRITE_TRUNCATE` in the GCP version | Raw holds only the latest load; history is limited to S3 versioning |
| Partition projection on the raw table | No crawler runs or `MSCK REPAIR` to keep partitions current | Range and format are fixed in the table definition |
| dbt on ECS Fargate | No 15-minute limit, simple container, same image as local | More moving parts than a Lambda (task role vs execution role, networking) |
| Step Functions `.sync` integrations | Waits for Glue and ECS and surfaces their errors without polling code | Standard workflow pricing per state transition |
| Image tag = git commit SHA | Every task definition revision points to an exact, traceable build | Old images accumulate; an ECR lifecycle policy expires them |
| Shell-based, idempotent IaC | Readable, no state backend, easy to follow in a demo | No drift detection; see below |

## Security

- IAM roles are scoped per component (crawler, Glue job, dbt task role, ECS execution role, Lambda, Step Functions, EventBridge, two GitHub roles). Policies were tightened iteratively from real `AccessDenied` messages.
- `iam:PassRole` is limited to the two ECS roles and to `ecs-tasks.amazonaws.com`.
- Service trust policies for Step Functions and EventBridge use `aws:SourceAccount` to avoid the confused-deputy problem.
- The bucket blocks public access, enforces TLS, encrypts with SSE-S3 and is versioned. Athena workgroups cap scanning at 1 GB per query.
- No credentials in the repo. Local access uses IAM Identity Center (SSO) with temporary credentials.

## Repository layout

```
.github/workflows/   ci.yml (PR checks + dbt build), deploy.yml (image + task definition)
dbt/                 dbt project, profiles.yml, Dockerfile
  models/staging/    stg_sales + sources + tests
  models/marts/      sales_summary + tests
data/sample/         sales_raw.csv and expected_sales_summary.csv
infra/
  bootstrap.sh       creates everything (idempotent); --with-cicd adds the GitHub roles
  teardown.sh        dry-run by default; --confirm deletes
  env.sh             local session variables
  athena/ ecr/ ecs/ eventbridge/ iam/ s3/ stepfunctions/   templates with __PLACEHOLDERS__
lambda/validate_file/  input validation
scripts/             helper to run the dbt task manually
src/glue/            csv_to_parquet.py (PySpark)
```

## How to run

Requirements: AWS CLI v2, Python 3, an AWS account with IAM Identity Center (SSO). Docker is only needed if you build the image locally.

```bash
# 1. Authenticate and set variables (edit AWS_PROFILE in infra/env.sh to your SSO profile)
aws sso login --use-device-code
source infra/env.sh

# 2. Create the infrastructure (confirm the SNS subscription email when it arrives)
ALERT_EMAIL=you@example.com ./infra/bootstrap.sh
#    add --with-cicd to create the GitHub Actions roles (set GH_SUB_BASE for your repo)

# 3. Publish the dbt image: run the "deploy" workflow, or build and push to ECR manually

# 4. Drop a CSV to start the pipeline
aws s3 cp data/sample/sales_raw.csv \
  "s3://$BUCKET/landing/sales/ingestion_date=$(date -u +%F)/sales_raw.csv"

# 5. Query the result
source infra/env.sh && athena_run "SELECT * FROM dbt_dev_marts.sales_summary"

# 6. Tear everything down
./infra/teardown.sh              # dry-run: shows what would be deleted
./infra/teardown.sh --confirm    # deletes (asks you to type the bucket name)
```

Local dbt development: create a virtualenv, `pip install dbt-core==1.12.8 dbt-athena==1.11.3`, export `BUCKET`, then `cd dbt && dbt build --profiles-dir .`

## Cost

Approximate, from public list prices at the time of writing; check your own bill. A run is dominated by the Glue job (two small workers for about a minute or two, a few cents). Fargate (0.25 vCPU, 1 GB for a few minutes), Athena (tiny scans), Lambda, Step Functions and SNS are fractions of a cent per run. Idle cost is small: S3 and ECR storage and CloudWatch logs. The stack is meant to be created, shown and torn down. An account-level AWS Budget alert and Cost Anomaly Detection are configured outside this repo.

## Tested

- Full cycle from an empty account state: `teardown.sh --confirm` → `bootstrap.sh` → `deploy` workflow → CSV upload → pipeline succeeded and the success email arrived.
- Malformed CSV: fails in about a second at `ValidateFile`, never reaches Glue or dbt, failure email sent.
- Pull requests: static checks and `dbt build` against the isolated CI schema.

## Demo vs production

What I would change before running this on real data:

- **IaC:** Terraform or CDK with remote state and drift detection instead of shell scripts.
- **Table format:** Iceberg with incremental `MERGE` and a proper history of raw loads, instead of overwrite.
- **Concurrency:** two files arriving together compete for the same Glue job and raw table. Add an SQS queue or deterministic execution names to serialize them.
- **Network:** private subnets with VPC endpoints instead of public IPs in the default VPC.
- **Encryption and registry:** KMS customer-managed keys (including SNS), immutable ECR tags.
- **Observability:** CloudWatch alarms and dashboards, data freshness and row-count checks beyond `unique` / `not_null`.
- **CI/CD:** a GitHub Environment with manual approval for deploys, per-PR dbt schemas with automatic cleanup, actions pinned by commit SHA.
- **Scale:** partitioning, file sizing and Glue capacity would need to be revisited for real volumes.
- **Known gotcha:** the raw table partition projection ends at `NOW` (UTC), so a file with a future `ingestion_date` is processed but invisible and the run succeeds with empty results. Planned fixes: reject future dates in `ValidateFile` and add a dbt test that fails when `sales_summary` is empty.
- **CI needs a live stack:** `dbt build` in pull requests reads the real raw table, so PR checks fail while the stack is torn down.

![Step Functions execution](docs/img/stepfunctions-success.png)
![Athena result](docs/img/athena-sales-summary.png)
![GitHub Actions](docs/img/actions-green.png)
