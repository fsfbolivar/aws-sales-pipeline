#!/usr/bin/env bash
# Crea la infraestructura del proyecto sales-pipeline en AWS (bloques 1-8).
# Requisitos: AWS CLI v2, python3, sesion SSO activa (aws sso login) y AWS_PROFILE definido.
# Ejecutar desde la raiz del repo:
#   ALERT_EMAIL=tu@correo.com ./infra/bootstrap.sh              # pipeline completo
#   ALERT_EMAIL=tu@correo.com ./infra/bootstrap.sh --with-cicd  # + roles OIDC de GitHub Actions
#
# Es repetible (idempotente): crea lo que falta y reaplica politicas, trust policies,
# codigo de la Lambda y definicion de la state machine. NO registra una nueva revision
# de la task definition si ya existe una (eso lo hace el deploy de GitHub Actions).
# Para borrar todo: ./infra/teardown.sh
# Nota: es un script de demo, sin deteccion de drift. En produccion seria Terraform o CDK.
set -euo pipefail

REGION=us-east-1
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
BUCKET=felix-sales-lake-${ACCOUNT_ID}-${REGION}

WITH_CICD=0
for arg in "$@"; do
  case "$arg" in
    --with-cicd) WITH_CICD=1 ;;
    *) echo "Argumento desconocido: $arg (uso: bootstrap.sh [--with-cicd])" >&2; exit 2 ;;
  esac
done

# Nombres y ARN deterministas: asi las politicas se pueden renderizar antes de crear los recursos
ECR_REPO=sales-dbt
ECR_URI="${ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com/${ECR_REPO}"
TASK_ROLE_ARN="arn:aws:iam::${ACCOUNT_ID}:role/sales-dbt-task-role"
EXEC_ROLE_ARN="arn:aws:iam::${ACCOUNT_ID}:role/sales-ecs-execution-role"
TOPIC_ARN="arn:aws:sns:${REGION}:${ACCOUNT_ID}:sales-pipeline-alerts"
SM_ARN="arn:aws:states:${REGION}:${ACCOUNT_ID}:stateMachine:sales-pipeline"
VALIDATE_FN_ARN="arn:aws:lambda:${REGION}:${ACCOUNT_ID}:function:sales-validate-file"

echo "Cuenta: ${ACCOUNT_ID} | Bucket: ${BUCKET}"

# ---------------------------------------------------------------------------
# Funciones auxiliares
# ---------------------------------------------------------------------------

# Marcadores __XXX__ que se reemplazan en plantillas JSON/SQL.
declare -A PH
set_ph() { PH["$1"]="$2"; }
set_ph __BUCKET__        "$BUCKET"
set_ph __ACCOUNT_ID__    "$ACCOUNT_ID"
set_ph __ECR_REPO__      "$ECR_REPO"
set_ph __ECR_URI__       "$ECR_URI"
set_ph __TASK_ROLE_ARN__ "$TASK_ROLE_ARN"
set_ph __EXEC_ROLE_ARN__ "$EXEC_ROLE_ARN"
set_ph __TOPIC_ARN__     "$TOPIC_ARN"
set_ph __SM_ARN__        "$SM_ARN"
set_ph __VALIDATE_FN_ARN__ "$VALIDATE_FN_ARN"

# Imprime un archivo con TODOS los marcadores conocidos reemplazados.
# Falla si queda alguno sin resolver (mejor parar que subir una politica con "__X__").
# Uso: render <archivo> > <salida>
render() {
  local f="$1" content k left
  content=$(<"$f")
  for k in "${!PH[@]}"; do
    content=${content//"$k"/${PH[$k]}}
  done
  left=$(grep -oE '__[A-Z][A-Z0-9_]*__' <<<"$content" | sort -u | tr '\n' ' ' || true)
  if [[ -n "$left" ]]; then
    echo "Marcadores sin resolver en ${f}: ${left}" >&2
    exit 1
  fi
  printf '%s\n' "$content"
}

# Crea (si no existe) un rol, reaplica su trust policy y deja UNA politica inline.
# Uso: ensure_role <nombre> <archivo_trust> <nombre_politica|""> <archivo_politica|"">
# Con politica vacia solo gestiona el rol (p. ej. para politicas administradas de AWS).
ensure_role() {
  local name="$1" trust="$2" policy_name="$3" policy_file="$4" created=0 p
  render "$trust" > "/tmp/${name}-trust.json"
  if ! aws iam get-role --role-name "$name" >/dev/null 2>&1; then
    aws iam create-role --role-name "$name" \
      --assume-role-policy-document "file:///tmp/${name}-trust.json" >/dev/null
    created=1
  else
    aws iam update-assume-role-policy --role-name "$name" \
      --policy-document "file:///tmp/${name}-trust.json"
  fi
  if [[ -n "$policy_file" ]]; then
    render "$policy_file" > "/tmp/${name}-policy.json"
    aws iam put-role-policy --role-name "$name" \
      --policy-name "$policy_name" \
      --policy-document "file:///tmp/${name}-policy.json"
    # El rol queda con exactamente la politica del repo: se retiran inline con otro nombre
    for p in $(aws iam list-role-policies --role-name "$name" --query 'PolicyNames' --output text); do
      if [[ "$p" != "None" && "$p" != "$policy_name" ]]; then
        echo "  Quitando politica inline huerfana '${p}' de ${name}"
        aws iam delete-role-policy --role-name "$name" --policy-name "$p"
      fi
    done
  fi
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
aws s3api head-bucket --bucket "$BUCKET" >/dev/null 2>&1 || \
  aws s3api create-bucket --bucket "$BUCKET" --region "$REGION"

aws s3api put-public-access-block --bucket "$BUCKET" \
  --public-access-block-configuration \
  BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
aws s3api put-bucket-versioning --bucket "$BUCKET" \
  --versioning-configuration Status=Enabled
aws s3api put-bucket-encryption --bucket "$BUCKET" \
  --server-side-encryption-configuration \
  '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'

render infra/s3/bucket-policy-tls.json > /tmp/bucket-policy.json
aws s3api put-bucket-policy --bucket "$BUCKET" --policy file:///tmp/bucket-policy.json
aws s3api put-bucket-lifecycle-configuration --bucket "$BUCKET" \
  --lifecycle-configuration file://infra/s3/lifecycle.json >/dev/null

# Eventos de S3 hacia EventBridge (la regla del bloque 7 escucha "Object Created").
# Ojo: esta llamada REEMPLAZA toda la configuracion de notificaciones del bucket.
aws s3api put-bucket-notification-configuration --bucket "$BUCKET" \
  --notification-configuration '{"EventBridgeConfiguration":{}}'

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

# Workgroup para dbt: no fuerza ubicaciones (dbt define s3_data_dir en marts/ o ci/), mismo tope de escaneo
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
run_athena_ddl "$(render infra/athena/raw_sales_raw.sql)"

# ---------------------------------------------------------------------------
# 5. dbt en Fargate: ECR, roles, logs, cluster, red y task definition
# ---------------------------------------------------------------------------
aws ecr describe-repositories --repository-names "$ECR_REPO" >/dev/null 2>&1 || \
  aws ecr create-repository --repository-name "$ECR_REPO" \
    --image-scanning-configuration scanOnPush=true >/dev/null
aws ecr put-lifecycle-policy --repository-name "$ECR_REPO" \
  --lifecycle-policy-text file://infra/ecr/lifecycle.json >/dev/null

# Rol de EJECUCION (lo usa ECS para bajar la imagen y escribir logs): politica administrada de AWS
ensure_role sales-ecs-execution-role infra/iam/ecs-tasks-trust.json "" ""
aws iam attach-role-policy --role-name sales-ecs-execution-role \
  --policy-arn arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy

# Rol de TAREA (lo usa dbt dentro del contenedor): Athena, Glue y S3 acotados
ensure_role sales-dbt-task-role \
  infra/iam/ecs-tasks-trust.json \
  sales-dbt-task-permissions \
  infra/iam/ecs-task-policy.json

aws logs create-log-group --log-group-name /ecs/sales-dbt 2>/dev/null || true
aws logs put-retention-policy --log-group-name /ecs/sales-dbt --retention-in-days 14

aws ecs create-cluster --cluster-name sales-pipeline >/dev/null

# Red: VPC por defecto, sin NAT. La tarea sale con IP publica; el security group no admite entrada.
VPC_ID=$(aws ec2 describe-vpcs --filters Name=isDefault,Values=true \
         --query 'Vpcs[0].VpcId' --output text)
if [[ "$VPC_ID" == "None" ]]; then
  echo "No hay VPC por defecto en ${REGION}; crea una o ajusta el script." >&2
  exit 1
fi
SUBNET_ID=$(aws ec2 describe-subnets \
            --filters Name=vpc-id,Values="$VPC_ID" Name=default-for-az,Values=true \
            --query 'Subnets[0].SubnetId' --output text)
SG_ID=$(aws ec2 describe-security-groups \
        --filters Name=group-name,Values=sales-dbt-fargate Name=vpc-id,Values="$VPC_ID" \
        --query 'SecurityGroups[0].GroupId' --output text)
if [[ "$SG_ID" == "None" ]]; then
  SG_ID=$(aws ec2 create-security-group --group-name sales-dbt-fargate \
          --description "Fargate dbt: sin entrada, salida libre" \
          --vpc-id "$VPC_ID" --query GroupId --output text)
fi
set_ph __SUBNET_ID__ "$SUBNET_ID"
set_ph __SG_ID__     "$SG_ID"
echo "Red: VPC ${VPC_ID} | subnet ${SUBNET_ID} | SG ${SG_ID}"

# La task definition solo se registra si no existe ninguna revision activa. Si ya hay una,
# manda el deploy de GitHub Actions (imagen con tag = SHA del commit); no se pisa aqui.
render infra/ecs/task-definition.json > /tmp/task-definition.json
if ! aws ecs describe-task-definition --task-definition sales-dbt >/dev/null 2>&1; then
  aws ecs register-task-definition --cli-input-json file:///tmp/task-definition.json >/dev/null
  echo "Task definition sales-dbt registrada (imagen :latest; aun no existe en ECR)."
else
  echo "Task definition sales-dbt ya existe: no se registra otra revision."
fi

# ---------------------------------------------------------------------------
# 6. Orquestacion: SNS, Lambda de validacion, Step Functions y EventBridge
# ---------------------------------------------------------------------------
aws sns create-topic --name sales-pipeline-alerts >/dev/null
if [[ -n "${ALERT_EMAIL:-}" ]]; then
  aws sns subscribe --topic-arn "$TOPIC_ARN" --protocol email \
    --notification-endpoint "$ALERT_EMAIL" >/dev/null
  echo "Confirma la suscripcion desde el correo que llegara a ${ALERT_EMAIL}."
else
  echo "ALERT_EMAIL no definido: topic creado sin suscriptores (no habra correos)."
fi

# Lambda de validacion (se empaqueta con python para no depender de 'zip')
ensure_role sales-validate-lambda-role \
  infra/iam/lambda-trust.json \
  sales-validate-lambda-permissions \
  infra/iam/validate-lambda-policy.json

python3 - <<'PY'
import zipfile
with zipfile.ZipFile("/tmp/validate_file.zip", "w", zipfile.ZIP_DEFLATED) as z:
    z.write("lambda/validate_file/handler.py", "handler.py")
PY

if aws lambda get-function --function-name sales-validate-file >/dev/null 2>&1; then
  aws lambda update-function-code --function-name sales-validate-file \
    --zip-file fileb:///tmp/validate_file.zip >/dev/null
else
  aws lambda create-function --function-name sales-validate-file \
    --runtime python3.12 --handler handler.lambda_handler \
    --role "arn:aws:iam::${ACCOUNT_ID}:role/sales-validate-lambda-role" \
    --zip-file fileb:///tmp/validate_file.zip \
    --timeout 10 --memory-size 128 >/dev/null
fi
aws lambda wait function-updated --function-name sales-validate-file
aws logs create-log-group --log-group-name /aws/lambda/sales-validate-file 2>/dev/null || true
aws logs put-retention-policy --log-group-name /aws/lambda/sales-validate-file --retention-in-days 14

# State machine: crea o actualiza la definicion
ensure_role sales-sfn-role \
  infra/iam/sfn-trust.json \
  sales-sfn-permissions \
  infra/iam/sfn-policy.json

render infra/stepfunctions/sales-pipeline.asl.json > /tmp/sales-pipeline.asl.json
if aws stepfunctions describe-state-machine --state-machine-arn "$SM_ARN" >/dev/null 2>&1; then
  aws stepfunctions update-state-machine --state-machine-arn "$SM_ARN" \
    --definition file:///tmp/sales-pipeline.asl.json >/dev/null
else
  aws stepfunctions create-state-machine --name sales-pipeline \
    --definition file:///tmp/sales-pipeline.asl.json \
    --role-arn "arn:aws:iam::${ACCOUNT_ID}:role/sales-sfn-role" \
    --type STANDARD >/dev/null
fi

# EventBridge: un CSV nuevo en landing/sales/ arranca la state machine
ensure_role sales-events-role \
  infra/iam/events-trust.json \
  sales-events-permissions \
  infra/iam/events-policy.json

render infra/eventbridge/pattern.json > /tmp/pattern.json
render infra/eventbridge/targets.json > /tmp/targets.json
aws events put-rule --name sales-landing-csv-created \
  --event-pattern file:///tmp/pattern.json --state ENABLED >/dev/null
aws events put-targets --rule sales-landing-csv-created \
  --targets file:///tmp/targets.json >/dev/null

# ---------------------------------------------------------------------------
# 7. (Opcional) Roles OIDC para GitHub Actions: --with-cicd
# ---------------------------------------------------------------------------
# GH_SUB_BASE usa el formato con IDs numericos que emite GitHub para este repo
# (se verifica imprimiendo los claims del token en un workflow; no se supone).
if [[ $WITH_CICD -eq 1 ]]; then
  GH_SUB_BASE="${GH_SUB_BASE:-repo:fsfbolivar@4127239/aws-sales-pipeline@1482311057}"
  set_ph __GH_SUB_MAIN__ "${GH_SUB_BASE}:ref:refs/heads/main"
  set_ph __GH_SUB_PR__   "${GH_SUB_BASE}:pull_request"

  OIDC_ARN="arn:aws:iam::${ACCOUNT_ID}:oidc-provider/token.actions.githubusercontent.com"
  aws iam get-open-id-connect-provider --open-id-connect-provider-arn "$OIDC_ARN" >/dev/null 2>&1 || \
    aws iam create-open-id-connect-provider \
      --url https://token.actions.githubusercontent.com \
      --client-id-list sts.amazonaws.com >/dev/null

  ensure_role sales-gha-deploy-role \
    infra/iam/gha-deploy-trust.json \
    sales-gha-deploy-permissions \
    infra/iam/gha-deploy-policy.json

  ensure_role sales-gha-ci-role \
    infra/iam/gha-ci-trust.json \
    sales-gha-ci-permissions \
    infra/iam/gha-ci-policy.json
fi

echo "Bootstrap completo."
echo "Siguiente:"
echo "  1. Publicar la imagen de dbt: workflow 'deploy' de GitHub Actions (Run workflow) o docker build/push a ${ECR_URI}."
echo "  2. Subir un CSV a landing/sales/ingestion_date=AAAA-MM-DD/ y mirar la ejecucion en Step Functions:"
echo "     aws s3 cp data/sample/sales_raw.csv s3://${BUCKET}/landing/sales/ingestion_date=AAAA-MM-DD/sales_raw.csv"
