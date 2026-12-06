#!/usr/bin/env bash
# Lanza la tarea de dbt en Fargate, espera su fin y muestra exit code y logs.
# Uso: scripts/run_dbt_task.sh [subcomando dbt y opciones ...]
#      (sin argumentos ejecuta el CMD de la imagen: build --profiles-dir .)
set -euo pipefail

CLUSTER=sales-pipeline
VPC_ID=$(aws ec2 describe-vpcs --filters Name=is-default,Values=true \
         --query 'Vpcs[0].VpcId' --output text)
SUBNET_ID=$(aws ec2 describe-subnets \
  --filters Name=vpc-id,Values="$VPC_ID" Name=default-for-az,Values=true \
  --query 'Subnets[0].SubnetId' --output text)
SG_ID=$(aws ec2 describe-security-groups \
  --filters Name=group-name,Values=sales-dbt-fargate Name=vpc-id,Values="$VPC_ID" \
  --query 'SecurityGroups[0].GroupId' --output text)

OVERRIDES=()
if [[ $# -gt 0 ]]; then
  CMD=$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1:]))' "$@")
  OVERRIDES=(--overrides "{\"containerOverrides\":[{\"name\":\"dbt\",\"command\":${CMD}}]}")
fi

TASK_ARN=$(aws ecs run-task --cluster "$CLUSTER" --launch-type FARGATE \
  --task-definition sales-dbt \
  --network-configuration "awsvpcConfiguration={subnets=[$SUBNET_ID],securityGroups=[$SG_ID],assignPublicIp=ENABLED}" \
  "${OVERRIDES[@]}" \
  --query 'tasks[0].taskArn' --output text)
TASK_ID=${TASK_ARN##*/}
echo "Tarea: ${TASK_ID}"

aws ecs wait tasks-stopped --cluster "$CLUSTER" --tasks "$TASK_ARN"

EXIT_CODE=$(aws ecs describe-tasks --cluster "$CLUSTER" --tasks "$TASK_ARN" \
  --query 'tasks[0].containers[0].exitCode' --output text)
echo "Exit code: ${EXIT_CODE}"

# Los logs pueden tardar unos segundos en aparecer
sleep 5
aws logs tail /ecs/sales-dbt --log-stream-names "dbt/dbt/${TASK_ID}" --since 30m || true

[[ "$EXIT_CODE" == "0" ]]
