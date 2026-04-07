"""
AWS RAG Chatbot - Pre-signed URL Lambda

Called by the frontend before uploading a file. Returns a pre-signed S3 PUT
URL so the browser can upload directly to the documents bucket without
routing the file through API Gateway or Lambda.
"""

import json
import os
import logging

import boto3
from botocore.config import Config

logger = logging.getLogger()
logger.setLevel(logging.INFO)

DOCUMENTS_BUCKET     = os.environ["DOCUMENTS_BUCKET"]
REGION               = os.environ.get("AWS_REGION", "us-east-1")
URL_EXPIRATION_SECS  = 300  # 5 minutes
ALLOWED_EXTENSIONS   = {".pdf", ".txt", ".md", ".docx", ".csv", ".json"}

# SigV4 is required for new S3 buckets — without this boto3 defaults to SigV2
s3_client = boto3.client(
    "s3",
    region_name=REGION,
    config=Config(signature_version="s3v4"),
)

CORS_HEADERS = {
    "Content-Type": "application/json",
    "Access-Control-Allow-Origin": "*",
}


def handler(event, context):
    try:
        body     = json.loads(event.get("body") or "{}")
        filename = body.get("filename", "").strip()

        if not filename:
            return {
                "statusCode": 400,
                "headers": CORS_HEADERS,
                "body": json.dumps({"error": "Missing 'filename' in request body"}),
            }

        ext = "." + filename.lower().rsplit(".", 1)[-1] if "." in filename else ""
        if ext not in ALLOWED_EXTENSIONS:
            return {
                "statusCode": 400,
                "headers": CORS_HEADERS,
                "body": json.dumps({
                    "error": f"Unsupported file type '{ext}'. "
                             f"Allowed: {', '.join(sorted(ALLOWED_EXTENSIONS))}"
                }),
            }

        upload_url = s3_client.generate_presigned_url(
            "put_object",
            Params={
                "Bucket":      DOCUMENTS_BUCKET,
                "Key":         filename,
                "ContentType": "application/octet-stream",
            },
            ExpiresIn=URL_EXPIRATION_SECS,
        )

        logger.info("Generated presigned URL for: %s", filename)

        return {
            "statusCode": 200,
            "headers": CORS_HEADERS,
            "body": json.dumps({"upload_url": upload_url, "key": filename}),
        }

    except Exception:
        logger.exception("Error generating presigned URL")
        return {
            "statusCode": 500,
            "headers": CORS_HEADERS,
            "body": json.dumps({"error": "Internal server error"}),
        }
