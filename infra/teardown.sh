#!/usr/bin/env bash
# Elimina la infraestructura del proyecto sales-pipeline (inverso de bootstrap.sh).
#
# Por defecto es DRY-RUN: solo muestra lo que haria, no borra nada.
# Uso (desde la raiz del repo):
#   ./infra/teardown.sh                        # dry-run
#   ./infra/teardown.sh --confirm              # borra de verdad (pide escribir el nombre del bucket)
#   ./infra/teardown.sh --confirm --with-cicd  # ademas borra los roles OIDC de GitHub Actions
#
# NO toca: AWS Budgets, IAM Identity Center, el proveedor OIDC de GitHub, el topic SNS NotifyMe,
#          el workgroup Athena "primary", los log groups por defecto /aws-glue/*, las revisiones
#          INACTIVAS de la task definition (no cuestan nada) ni la regla administrada
#          StepFunctionsGetEventsForECSTaskRule (la crea Step Functions).
# Tras borrar, el deploy de GitHub Actions falla hasta volver a ejecutar bootstrap.sh.
#
# Sin "set -e" a proposito: un recurso que ya no existe no debe detener el resto del borrado.
set -uo pipefail

REGION=us-east-1
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text) || exit 1
BUCKET=felix-sales-lake-${ACCOUNT_ID}-${REGION}

DRY_RUN=1
WITH_CICD=0
for arg in "$@"; do
  case "$arg" in
    --confirm)   DRY_RUN=0 ;;
    --with-cicd) WITH_CICD=1 ;;
    *) echo "Argumento desconocido: $arg (uso: teardown.sh [--confirm] [--with-cicd])" >&2; exit 2 ;;
  esac
done

echo "Cuenta: ${ACCOUNT_ID} | Region: ${REGION} | Bucket: ${BUCKET}"
if [[ $DRY_RUN -eq 1 ]]; then
  echo "MODO DRY-RUN: no se borra nada. Usa --confirm para ejecutar."
else
  echo "Se borrara TODO el pipeline, incluido el bucket con todas sus versiones."
  read -r -p "Escribe el nombre del bucket para confirmar: " answer
  if [[ "$answer" != "$BUCKET" ]]; then
    echo "No coincide. Cancelado."
    exit 1
  fi
fi

# ---------------------------------------------------------------------------
# Auxiliares
# ---------------------------------------------------------------------------
step() { echo; echo "== $*"; }

# Ejecuta (o solo muestra, en dry-run) un comando que MODIFICA algo.
# Si falla (p. ej. ya no existe) lo indica y continua.
run() {
  if [[ $DRY_RUN -eq 1 ]]; then
    echo "  [dry-run] $*"
    return 0
  fi
  echo "  + $*"
  local out
  if ! out=$("$@" 2>&1); then
    echo "    (omitido: $(head -n1 <<<"$out"))"
  fi
}

# Borra todas las versiones y delete markers de un bucket con versionado (de 1000 en 1000).
empty_bucket() {
  local b="$1" kind payload n
  for kind in Versions DeleteMarkers; do
    while true; do
      payload=$(aws s3api list-object-versions --bucket "$b" --output json \
        --query "{Objects: ${kind}[:1000].{Key:Key,VersionId:VersionId}}") || return 1
      n=$(python3 -c 'import json,sys; print(len(json.load(sys.stdin).get("Objects") or []))' <<<"$payload")
      [[ "$n" -eq 0 ]] && break
      echo "    borrando ${n} ${kind}..."
      aws s3api delete-objects --bucket "$b" --output text \
        --delete "$(python3 -c 'import json,sys; d=json.load(sys.stdin); d["Quiet"]=True; print(json.dumps(d))' <<<"$payload")" \
        >/dev/null || return 1
    done
  done
}

# Quita politicas inline y administradas de un rol y lo borra.
delete_role() {
  local r="$1" p
  if ! aws iam get-role --role-name "$r" >/dev/null 2>&1; then
    echo "  (no existe) ${r}"
    return
  fi
  for p in $(aws iam list-role-policies --role-name "$r" --query PolicyNames --output text); do
    [[ "$p" == "None" ]] && continue
    run aws iam delete-role-policy --role-name "$r" --policy-name "$p"
  done
  for p in $(aws iam list-attached-role-policies --role-name "$r" \
             --query 'AttachedPolicies[].PolicyArn' --output text); do
    [[ "$p" == "None" ]] && continue
    run aws iam detach-role-policy --role-name "$r" --policy-arn "$p"
  done
  run aws iam delete-role --role-name "$r"
}

# ---------------------------------------------------------------------------
# 1. Disparador y orquestacion (primero: que nada nuevo arranque mientras se borra)
# ---------------------------------------------------------------------------
step "EventBridge"
run aws events remove-targets --rule sales-landing-csv-created --ids sales-pipeline
run aws events delete-rule --name sales-landing-csv-created

step "Step Functions"
SM_ARN=$(aws stepfunctions list-state-machines \
         --query "stateMachines[?name=='sales-pipeline'].stateMachineArn" --output text)
if [[ -n "$SM_ARN" ]]; then
  run aws stepfunctions delete-state-machine --state-machine-arn "$SM_ARN"
else
  echo "  (no existe) sales-pipeline"
fi

step "Lambda"
run aws lambda delete-function --function-name sales-validate-file
run aws logs delete-log-group --log-group-name /aws/lambda/sales-validate-file

# ---------------------------------------------------------------------------
# 2. dbt en Fargate
# ---------------------------------------------------------------------------
step "ECS (tareas, task definitions, cluster)"
for t in $(aws ecs list-tasks --cluster sales-pipeline --desired-status RUNNING \
           --query 'taskArns' --output text 2>/dev/null); do
  [[ "$t" == "None" ]] && continue
  run aws ecs stop-task --cluster sales-pipeline --task "$t"
done
for td in $(aws ecs list-task-definitions --family-prefix sales-dbt --status ACTIVE \
            --query 'taskDefinitionArns' --output text); do
  [[ "$td" == "None" ]] && continue
  run aws ecs deregister-task-definition --task-definition "$td"
done
run aws ecs delete-cluster --cluster sales-pipeline
run aws logs delete-log-group --log-group-name /ecs/sales-dbt

step "ECR"
run aws ecr delete-repository --repository-name sales-dbt --force

step "Security group"
SG_ID=$(aws ec2 describe-security-groups --filters Name=group-name,Values=sales-dbt-fargate \
        --query 'SecurityGroups[0].GroupId' --output text)
if [[ "$SG_ID" != "None" && -n "$SG_ID" ]]; then
  run aws ec2 delete-security-group --group-id "$SG_ID"
else
  echo "  (no existe) sales-dbt-fargate"
fi

# ---------------------------------------------------------------------------
# 3. Notificaciones, catalogo y consultas
# ---------------------------------------------------------------------------
step "SNS (solo el topic de este proyecto; NotifyMe no se toca)"
run aws sns delete-topic --topic-arn "arn:aws:sns:${REGION}:${ACCOUNT_ID}:sales-pipeline-alerts"

step "Glue (job, crawler, bases de datos y sus tablas)"
run aws glue delete-job --job-name sales-csv-to-parquet
run aws glue delete-crawler --name sales-landing-crawler
for db in sales_landing sales_raw dbt_dev_staging dbt_dev_marts dbt_ci_staging dbt_ci_marts; do
  run aws glue delete-database --name "$db"
done

step "Athena workgroups"
run aws athena delete-work-group --work-group sales-wg --recursive-delete-option
run aws athena delete-work-group --work-group sales-dbt-wg --recursive-delete-option

# ---------------------------------------------------------------------------
# 4. Datos: bucket S3 versionado (vaciar todas las versiones y luego borrar)
# ---------------------------------------------------------------------------
step "S3"
if aws s3api head-bucket --bucket "$BUCKET" >/dev/null 2>&1; then
  aws s3 ls "s3://${BUCKET}" --recursive --summarize 2>/dev/null | tail -n 2 | sed 's/^/  /'
  if [[ $DRY_RUN -eq 1 ]]; then
    echo "  [dry-run] vaciar versiones y delete markers de s3://${BUCKET} y borrar el bucket"
  else
    echo "  + vaciando s3://${BUCKET} (versiones y delete markers)"
    if empty_bucket "$BUCKET"; then
      run aws s3api delete-bucket --bucket "$BUCKET"
    else
      echo "    ERROR vaciando el bucket; no se intenta borrarlo."
    fi
  fi
else
  echo "  (no existe) ${BUCKET}"
fi

# ---------------------------------------------------------------------------
# 5. Roles IAM (al final: los recursos anteriores ya no los usan)
# ---------------------------------------------------------------------------
step "Roles IAM del pipeline"
for r in sales-events-role sales-sfn-role sales-validate-lambda-role \
         sales-dbt-task-role sales-ecs-execution-role \
         sales-glue-job-role sales-glue-crawler-role; do
  delete_role "$r"
done

if [[ $WITH_CICD -eq 1 ]]; then
  step "Roles OIDC de GitHub Actions (--with-cicd)"
  delete_role sales-gha-deploy-role
  delete_role sales-gha-ci-role
else
  echo
  echo "Roles de GitHub Actions conservados (usa --with-cicd para borrarlos)."
fi

echo
if [[ $DRY_RUN -eq 1 ]]; then
  echo "Dry-run terminado. Nada fue modificado."
else
  echo "Teardown terminado. Comprueba en Cost Explorer (filtrando por servicio) en 24-48 h que el costo vuelve a ~0."
fi
