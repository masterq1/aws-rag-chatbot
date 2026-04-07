#!/usr/bin/env bash
# =============================================================================
# build_and_deploy.sh
#
# Packages both Lambda functions with their dependencies, uploads the ZIPs to
# a staging S3 bucket, then deploys (or updates) the CloudFormation stack.
#
# Usage:
#   ./scripts/build_and_deploy.sh <stack-name> <aws-region> [deployment-bucket]
#
# If [deployment-bucket] is omitted, it defaults to <stack-name>-deploy-<account-id>
# and is created if it does not already exist.
#
# Prerequisites:
#   - AWS CLI configured with credentials that have CloudFormation, S3,
#     Lambda, IAM, OpenSearch, Bedrock, and API Gateway permissions
#   - Python 3.11+ with pip
# =============================================================================

set -euo pipefail

STACK_NAME="${1:?Usage: $0 <stack-name> <region> [deployment-bucket]}"
REGION="${2:?Usage: $0 <stack-name> <region> [deployment-bucket]}"

ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
DEPLOY_BUCKET="${3:-${STACK_NAME}-deploy-${ACCOUNT_ID}}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
BUILD_DIR="${ROOT_DIR}/.build"

echo "======================================================"
echo "  Stack        : ${STACK_NAME}"
echo "  Region       : ${REGION}"
echo "  Account      : ${ACCOUNT_ID}"
echo "  Deploy bucket: ${DEPLOY_BUCKET}"
echo "======================================================"

# --- Create deployment bucket if needed ------------------------------------
if ! aws s3api head-bucket --bucket "${DEPLOY_BUCKET}" --region "${REGION}" 2>/dev/null; then
  echo "[+] Creating deployment bucket: ${DEPLOY_BUCKET}"
  if [ "${REGION}" = "us-east-1" ]; then
    aws s3api create-bucket --bucket "${DEPLOY_BUCKET}" --region "${REGION}"
  else
    aws s3api create-bucket \
      --bucket "${DEPLOY_BUCKET}" \
      --region "${REGION}" \
      --create-bucket-configuration LocationConstraint="${REGION}"
  fi
fi

# --- Build Lambda packages --------------------------------------------------
build_lambda() {
  local NAME="$1"
  local SRC="${ROOT_DIR}/lambda/${NAME}"
  local PKG="${BUILD_DIR}/${NAME}"

  echo "[+] Building lambda/${NAME}..."
  rm -rf "${PKG}"
  mkdir -p "${PKG}"

  # Install dependencies into package directory
  pip install \
    --quiet \
    --target "${PKG}" \
    --requirement "${SRC}/requirements.txt"

  # Copy handler code
  cp "${SRC}/handler.py" "${PKG}/"

  # Zip it up
  local ZIP="${BUILD_DIR}/${NAME}.zip"
  (cd "${PKG}" && zip -qr "${ZIP}" .)
  echo "    -> ${ZIP}"
}

mkdir -p "${BUILD_DIR}"
build_lambda ingestion
build_lambda query

# --- Upload ZIPs to S3 ------------------------------------------------------
echo "[+] Uploading Lambda packages to s3://${DEPLOY_BUCKET}/lambda/"
aws s3 cp "${BUILD_DIR}/ingestion.zip" "s3://${DEPLOY_BUCKET}/lambda/ingestion.zip"
aws s3 cp "${BUILD_DIR}/query.zip"     "s3://${DEPLOY_BUCKET}/lambda/query.zip"

# --- Deploy CloudFormation --------------------------------------------------
echo "[+] Deploying CloudFormation stack: ${STACK_NAME}"
aws cloudformation deploy \
  --stack-name        "${STACK_NAME}" \
  --template-file     "${ROOT_DIR}/cloudformation/template.yaml" \
  --parameter-overrides \
      DeploymentBucket="${DEPLOY_BUCKET}" \
  --capabilities      CAPABILITY_NAMED_IAM \
  --region            "${REGION}" \
  --no-fail-on-empty-changeset

# --- Print outputs ----------------------------------------------------------
echo ""
echo "======================================================"
echo "  Deployment complete. Stack outputs:"
echo "======================================================"
aws cloudformation describe-stacks \
  --stack-name "${STACK_NAME}" \
  --region     "${REGION}" \
  --query      "Stacks[0].Outputs" \
  --output     table
