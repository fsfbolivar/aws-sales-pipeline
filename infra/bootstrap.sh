#!/usr/bin/env bash
# Crea la infraestructura base del proyecto (bloques 1-3).
# Requisitos: AWS CLI v2, sesion SSO activa (aws sso login) y AWS_PROFILE definido.
# Nota: es un script de demo. En produccion esto seria Terraform o CDK.
set -euo pipefail

REGION=us-east-1
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
BUCKET=felix-sales-lake-${ACCOUNT_ID}-${REGION}
echo "Cuenta: ${ACCOUNT_ID} | Bucket: ${BUCKET}"

# --- 1. Bucket S3 y seguridad ---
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

# --- 2. Glue Data Catalog y Athena ---
aws glue get-database --name sales_landing >/dev/null 2>&1 || \
  aws glue create-database \
    --database-input Name=sales_landing,Description="CSV tal como llega (landing)"

aws athena get-work-group --work-group sales-wg >/dev/null 2>&1 || \
  aws athena create-work-group --name sales-wg \
    --configuration "ResultConfiguration={OutputLocation=s3://${BUCKET}/athena-results/},EnforceWorkGroupConfiguration=true,BytesScannedCutoffPerQuery=1073741824,PublishCloudWatchMetricsEnabled=true" \
    --description "Workgroup del proyecto sales con limite de escaneo"

# --- 3. Rol IAM y Crawler ---
aws iam get-role --role-name sales-glue-crawler-role >/dev/null 2>&1 || \
  aws iam create-role --role-name sales-glue-crawler-role \
    --assume-role-policy-document file://infra/iam/glue-crawler-trust.json

sed -e "s/__BUCKET__/$BUCKET/g" -e "s/__ACCOUNT_ID__/$ACCOUNT_ID/g" \
  infra/iam/glue-crawler-policy.json > /tmp/glue-crawler-policy.json
aws iam put-role-policy --role-name sales-glue-crawler-role \
  --policy-name sales-glue-crawler-permissions \
  --policy-document file:///tmp/glue-crawler-policy.json

aws glue get-crawler --name sales-landing-crawler >/dev/null 2>&1 || \
  aws glue create-crawler --name sales-landing-crawler \
    --role sales-glue-crawler-role \
    --database-name sales_landing \
    --targets "S3Targets=[{Path=s3://${BUCKET}/landing/sales/}]" \
    --schema-change-policy UpdateBehavior=UPDATE_IN_DATABASE,DeleteBehavior=LOG

echo "Bootstrap completo."
