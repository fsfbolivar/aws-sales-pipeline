#!/usr/bin/env bash
# Crea la infraestructura del proyecto sales-pipeline en AWS (bloques 1-5).
# Requisitos: AWS CLI v2, sesion SSO activa (aws sso login) y AWS_PROFILE definido.
# Ejecutar desde la raiz del repo: ./infra/bootstrap.sh
# Nota: es un script de demo, repetible pero sin deteccion de drift ni destroy.
#       En produccion esto seria Terraform o CDK con state remoto.
set -euo pipefail

REGION=us-east-1
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
BUCKET=felix-sales-lake-${ACCOUNT_ID}-${REGION}
echo "Cuenta: ${ACCOUNT_ID} | Bucket: ${BUCKET}"

# ---------------------------------------------------------------------------
# Funciones auxiliares
# ---------------------------------------------------------------------------

# Crea (si no existe) un rol y aplica su politica con los marcadores reemplazados.
# Uso: ensure_role <nombre> <archivo_trust> <nombre_politica> <archivo_politica>
ensure_role() {
  local name="$1" trust="$2" policy_name="$3" policy_file="$4" created=0
  if ! aws iam get-role --role-name "$name" >/dev/null 2>&1; then
    aws iam create-role --role-name "$name" \
      --assume-role-policy-document "file://${trust}" >/dev/null
    created=1
  fi
  sed -e "s/__BUCKET__/${BUCKET}/g" -e "s/__ACCOUNT_ID__/${ACCOUNT_ID}/g" \
    "$policy_file" > "/tmp/${name}-policy.json"
  aws iam put-role-policy --role-name "$name" \
    --policy-name "$policy_name" \
    --policy-document "file:///tmp/${name}-policy.json"
  # IAM tarda unos segundos en propagar un rol recien creado
  if [[ $created -eq 1 ]]; then sleep 10; fi
}

# Ejecuta SQL (DDL) en Athena y espera el resultado; falla el script si no termina bien.
# Uso: run_athena_ddl "<sql>" [workgroup]
run_athena_ddl() {
  local sql="$1" wg="${2:-sales-wg}" qid state
  qid=$(aws athena start-query-execution --work-group "$wg" \
        --query-string "$sql" --query QueryExecutionId --output text)
  while true; do
    state=$(aws athena get-query-execution --query-execution-id "$qid" \
            --query 'QueryExecution.Status.State' --output text)
    [[ "$state" == "QUEUED" || "$state" == "RUNNING" ]] || break
    sleep 1
  done
  if [[ "$state" != "SUCCEEDED" ]]; then
    echo "Athena fallo (${state}):" >&2
    aws athena get-query-execution --query-execution-id "$qid" \
      --query 'QueryExecution.Status.StateChangeReason' --output text >&2
    exit 1
  fi
}

# ---------------------------------------------------------------------------
# 1. Bucket S3 y seguridad
# ---------------------------------------------------------------------------
aws s3api head-bucket --bucket "$BUCKET" 2>/dev/null || \
  aws s3api create-bucket --bucket "$BUCKET" --region "$REGION"

aws s3api put-public-access-block --bucket "$BUCKET" \
  --public-access-block-configuration \
  BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
aws s3api put-bucket-versioning --bucket "$BUCKET" \
  --versioning-configuration Status=Enabled
aws s3api put-bucket-encryption --bucket "$BUCKET" \
  --server-side-encryption-configuration \
  '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'

sed "s/__BUCKET__/$BUCKET/g" infra/s3/bucket-policy-tls.json > /tmp/bucket-policy.json
aws s3api put-bucket-policy --bucket "$BUCKET" --policy file:///tmp/bucket-policy.json
aws s3api put-bucket-lifecycle-configuration --bucket "$BUCKET" \
  --lifecycle-configuration file://infra/s3/lifecycle.json

# ---------------------------------------------------------------------------
# 2. Glue Data Catalog y Athena
# ---------------------------------------------------------------------------
aws glue get-database --name sales_landing >/dev/null 2>&1 || \
  aws glue create-database \
    --database-input Name=sales_landing,Description="CSV tal como llega (landing)"

aws glue get-database --name sales_raw >/dev/null 2>&1 || \
  aws glue create-database \
    --database-input Name=sales_raw,Description="Capa raw en Parquet"

# Workgroup de consultas ad-hoc: resultados forzados en athena-results/ (expiran a los 7 dias)
aws athena get-work-group --work-group sales-wg >/dev/null 2>&1 || \
  aws athena create-work-group --name sales-wg \
    --configuration "ResultConfiguration={OutputLocation=s3://${BUCKET}/athena-results/},EnforceWorkGroupConfiguration=true,BytesScannedCutoffPerQuery=1073741824,PublishCloudWatchMetricsEnabled=true" \
    --description "Workgroup del proyecto sales con limite de escaneo"

# Workgroup para dbt: no fuerza ubicaciones (dbt define s3_data_dir en marts/), mismo tope de escaneo
aws athena get-work-group --work-group sales-dbt-wg >/dev/null 2>&1 || \
  aws athena create-work-group --name sales-dbt-wg \
    --configuration "ResultConfiguration={OutputLocation=s3://${BUCKET}/athena-results/dbt/},EnforceWorkGroupConfiguration=false,BytesScannedCutoffPerQuery=1073741824,PublishCloudWatchMetricsEnabled=true" \
    --description "Workgroup para dbt: tope de escaneo, ubicaciones definidas por el cliente"

# ---------------------------------------------------------------------------
# 3. Rol IAM y Crawler (landing)
# ---------------------------------------------------------------------------
ensure_role sales-glue-crawler-role \
  infra/iam/glue-crawler-trust.json \
  sales-glue-crawler-permissions \
  infra/iam/glue-crawler-policy.json

aws glue get-crawler --name sales-landing-crawler >/dev/null 2>&1 || \
  aws glue create-crawler --name sales-landing-crawler \
    --role sales-glue-crawler-role \
    --database-name sales_landing \
    --targets "S3Targets=[{Path=s3://${BUCKET}/landing/sales/}]" \
    --schema-change-policy UpdateBehavior=UPDATE_IN_DATABASE,DeleteBehavior=LOG

# ---------------------------------------------------------------------------
# 4. Glue job (CSV -> Parquet) y tabla raw
# ---------------------------------------------------------------------------
# Rol propio del job: lee landing/, escribe raw/ (mismo trust: lo asume glue.amazonaws.com)
ensure_role sales-glue-job-role \
  infra/iam/glue-crawler-trust.json \
  sales-glue-job-permissions \
  infra/iam/glue-job-policy.json

# Script PySpark
aws s3 cp src/glue/csv_to_parquet.py "s3://${BUCKET}/scripts/csv_to_parquet.py"

# Job: 2 workers G.1X (minimo), timeout 5 min, sin reintentos (los maneja Step Functions).
# Si ya existe no se modifica: para cambiar su configuracion usar aws glue update-job.
aws glue get-job --job-name sales-csv-to-parquet >/dev/null 2>&1 || \
  aws glue create-job --name sales-csv-to-parquet \
    --role sales-glue-job-role \
    --command "Name=glueetl,ScriptLocation=s3://${BUCKET}/scripts/csv_to_parquet.py,PythonVersion=3" \
    --glue-version 5.0 \
    --worker-type G.1X --number-of-workers 2 \
    --timeout 5 --max-retries 0 \
    --default-arguments "{\"--bucket\":\"${BUCKET}\",\"--job-language\":\"python\"}"

# Tabla raw con esquema explicito y partition projection (IF NOT EXISTS: repetible)
run_athena_ddl "$(sed "s/__BUCKET__/${BUCKET}/g" infra/athena/raw_sales_raw.sql)"

echo "Bootstrap completo."
echo "Siguiente: subir un CSV a landing/ y ejecutar el job:"
echo "  aws glue start-job-run --job-name sales-csv-to-parquet --arguments '{\"--ingestion_date\":\"AAAA-MM-DD\"}'"
