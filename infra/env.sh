#!/usr/bin/env bash
# Uso: source infra/env.sh
export AWS_PROFILE=sales-dev
export AWS_PAGER=""
export REGION=us-east-1
export ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
export BUCKET=felix-sales-lake-${ACCOUNT_ID}-${REGION}
echo "Cuenta: ${ACCOUNT_ID} | Region: ${REGION} | Bucket: ${BUCKET}"

# Ejecuta SQL en Athena y espera el resultado: athena_run "SELECT 1"
athena_run() {
  local qid state
  qid=$(aws athena start-query-execution --work-group sales-wg \
        --query-string "$1" --query QueryExecutionId --output text)
  while true; do
    state=$(aws athena get-query-execution --query-execution-id "$qid" \
            --query 'QueryExecution.Status.State' --output text)
    [[ "$state" == "QUEUED" || "$state" == "RUNNING" ]] || break
    sleep 1
  done
  echo "Estado: $state"
  if [[ "$state" == "SUCCEEDED" ]]; then
    aws athena get-query-results --query-execution-id "$qid" --output text \
      --query 'ResultSet.Rows[].Data[].VarCharValue'
  else
    aws athena get-query-execution --query-execution-id "$qid" \
      --query 'QueryExecution.Status.StateChangeReason' --output text
  fi
}
