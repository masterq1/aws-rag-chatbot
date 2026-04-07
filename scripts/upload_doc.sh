#!/usr/bin/env bash
# =============================================================================
# upload_doc.sh
#
# Uploads a PDF to the documents S3 bucket, triggering the ingestion Lambda.
#
# Usage:
#   ./scripts/upload_doc.sh <stack-name> <region> <path-to-pdf>
# =============================================================================

set -euo pipefail

STACK_NAME="${1:?Usage: $0 <stack-name> <region> <path-to-pdf>}"
REGION="${2:?Usage: $0 <stack-name> <region> <path-to-pdf>}"
PDF_PATH="${3:?Usage: $0 <stack-name> <region> <path-to-pdf>}"

if [ ! -f "${PDF_PATH}" ]; then
  echo "ERROR: File not found: ${PDF_PATH}"
  exit 1
fi

BUCKET=$(aws cloudformation describe-stacks \
  --stack-name "${STACK_NAME}" \
  --region     "${REGION}" \
  --query      "Stacks[0].Outputs[?OutputKey=='DocumentsBucketName'].OutputValue" \
  --output     text)

FILENAME=$(basename "${PDF_PATH}")

echo "[+] Uploading ${FILENAME} to s3://${BUCKET}/"
aws s3 cp "${PDF_PATH}" "s3://${BUCKET}/${FILENAME}"
echo "[+] Upload complete. Ingestion Lambda is now processing the document."
echo "    Allow 30-60 seconds for indexing to complete before querying."
