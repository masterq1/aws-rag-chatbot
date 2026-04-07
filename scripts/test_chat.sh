#!/usr/bin/env bash
# =============================================================================
# test_chat.sh
#
# Sends a test question to the RAG chatbot API and pretty-prints the response.
#
# Usage:
#   ./scripts/test_chat.sh <stack-name> <region> "<your question>"
#
# Example:
#   ./scripts/test_chat.sh rag-chatbot us-east-1 "What are the main topics covered?"
# =============================================================================

set -euo pipefail

STACK_NAME="${1:?Usage: $0 <stack-name> <region> \"<question>\"}"
REGION="${2:?Usage: $0 <stack-name> <region> \"<question>\"}"
QUESTION="${3:?Usage: $0 <stack-name> <region> \"<question>\"}"

API_URL=$(aws cloudformation describe-stacks \
  --stack-name "${STACK_NAME}" \
  --region     "${REGION}" \
  --query      "Stacks[0].Outputs[?OutputKey=='ChatApiEndpoint'].OutputValue" \
  --output     text)

echo "[+] Endpoint : ${API_URL}"
echo "[+] Question : ${QUESTION}"
echo ""

curl --silent --show-error \
  --request POST \
  --header "Content-Type: application/json" \
  --data    "{\"question\": \"${QUESTION}\"}" \
  "${API_URL}" | jq .
