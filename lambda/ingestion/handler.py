"""
AWS RAG Chatbot - Document Ingestion Lambda

Triggered by S3 ObjectCreated events. Extracts text from uploaded documents,
splits it into overlapping chunks, generates vector embeddings via Amazon
Bedrock Titan, and indexes the chunks into OpenSearch Serverless for
later retrieval during chat queries.

Supported file types: .pdf, .txt, .md, .docx, .csv, .json
"""

import csv
import json
import os
import logging
import time
from io import BytesIO, StringIO
from urllib.parse import unquote_plus

import boto3
from docx import Document
from pypdf import PdfReader
from opensearchpy import OpenSearch, RequestsHttpConnection, AWSV4SignerAuth

logger = logging.getLogger()
logger.setLevel(logging.INFO)

# --- Configuration from environment variables ---
OPENSEARCH_ENDPOINT = os.environ["OPENSEARCH_ENDPOINT"].replace("https://", "").rstrip("/")
INDEX_NAME          = os.environ.get("INDEX_NAME", "documents")
EMBEDDING_MODEL     = os.environ.get("EMBEDDING_MODEL", "amazon.titan-embed-text-v2:0")
CHUNK_SIZE          = int(os.environ.get("CHUNK_SIZE", "500"))
CHUNK_OVERLAP       = int(os.environ.get("CHUNK_OVERLAP", "50"))
REGION              = os.environ.get("AWS_REGION", "us-east-1")
VECTOR_DIMENSIONS   = 1024  # Titan Embed v2 default output size (256/512/1024 supported)

SUPPORTED_EXTENSIONS = {".pdf", ".txt", ".md", ".docx", ".csv", ".json"}

s3_client      = boto3.client("s3")
bedrock_client = boto3.client("bedrock-runtime", region_name=REGION)


# ---------------------------------------------------------------------------
# OpenSearch client
# ---------------------------------------------------------------------------

def get_opensearch_client():
    credentials = boto3.Session().get_credentials()
    auth = AWSV4SignerAuth(credentials, REGION, "aoss")
    return OpenSearch(
        hosts=[{"host": OPENSEARCH_ENDPOINT, "port": 443}],
        http_auth=auth,
        use_ssl=True,
        verify_certs=True,
        connection_class=RequestsHttpConnection,
        pool_maxsize=20,
        timeout=60,
    )


# ---------------------------------------------------------------------------
# Text extractors — one per file type
# ---------------------------------------------------------------------------

def _get_s3_bytes(bucket: str, key: str) -> bytes:
    return s3_client.get_object(Bucket=bucket, Key=key)["Body"].read()


def extract_text_from_pdf(bucket: str, key: str) -> str:
    reader = PdfReader(BytesIO(_get_s3_bytes(bucket, key)))
    return "\n".join(page.extract_text() or "" for page in reader.pages)


def extract_text_from_txt(bucket: str, key: str) -> str:
    return _get_s3_bytes(bucket, key).decode("utf-8", errors="replace")


def extract_text_from_docx(bucket: str, key: str) -> str:
    doc = Document(BytesIO(_get_s3_bytes(bucket, key)))
    return "\n".join(para.text for para in doc.paragraphs if para.text.strip())


def extract_text_from_csv(bucket: str, key: str) -> str:
    raw = _get_s3_bytes(bucket, key).decode("utf-8", errors="replace")
    reader = csv.DictReader(StringIO(raw))
    lines = []
    for row in reader:
        # Convert each row to "key: value, key: value" format for readability
        lines.append(", ".join(f"{k}: {v}" for k, v in row.items() if v.strip()))
    return "\n".join(lines)


def extract_text_from_json(bucket: str, key: str) -> str:
    raw = _get_s3_bytes(bucket, key).decode("utf-8", errors="replace")
    data = json.loads(raw)
    # Pretty-print so nested structure is readable as plain text
    return json.dumps(data, indent=2)


def extract_text(bucket: str, key: str) -> str:
    ext = "." + key.lower().rsplit(".", 1)[-1]
    extractors = {
        ".pdf":  extract_text_from_pdf,
        ".txt":  extract_text_from_txt,
        ".md":   extract_text_from_txt,   # Markdown is plain text
        ".docx": extract_text_from_docx,
        ".csv":  extract_text_from_csv,
        ".json": extract_text_from_json,
    }
    if ext not in extractors:
        raise ValueError(f"Unsupported file type: {ext}")
    return extractors[ext](bucket, key)


# ---------------------------------------------------------------------------
# Chunking + embedding
# ---------------------------------------------------------------------------

def chunk_text(text: str, chunk_size: int, overlap: int) -> list[str]:
    words = text.split()
    chunks = []
    start = 0
    while start < len(words):
        chunk = " ".join(words[start : start + chunk_size])
        if chunk.strip():
            chunks.append(chunk)
        start += chunk_size - overlap
    return chunks


def embed_text(text: str) -> list[float]:
    try:
        response = bedrock_client.invoke_model(
            modelId=EMBEDDING_MODEL,
            body=json.dumps({
                "inputText": text[:8000],
                "dimensions": VECTOR_DIMENSIONS,
                "normalize": True,
            }),
        )
        raw = response["body"].read()
        result = json.loads(raw)
        # Primary field; fall back to embeddingsByType.float for models that
        # only populate the typed sub-field when dimensions are explicitly set.
        embedding = result.get("embedding") or result.get("embeddingsByType", {}).get("float")
        if not embedding:
            logger.error("No embedding in response. Full response: %s", str(result)[:500])
            raise ValueError(f"Bedrock returned null embedding. Keys: {list(result.keys())}")
        return embedding
    except Exception as e:
        logger.exception("Bedrock invoke_model failed for model %s", EMBEDDING_MODEL)
        raise


# ---------------------------------------------------------------------------
# OpenSearch index setup
# ---------------------------------------------------------------------------

def ensure_index_exists(client: OpenSearch):
    if client.indices.exists(index=INDEX_NAME):
        # Check dimension matches — if wrong, delete and recreate (handles redeployments
        # where VECTOR_DIMENSIONS changed, e.g. Titan v1 1536 → v2 1024).
        try:
            mapping = client.indices.get_mapping(index=INDEX_NAME)
            existing_dim = (
                mapping.get(INDEX_NAME, {})
                .get("mappings", {})
                .get("properties", {})
                .get("embedding", {})
                .get("dimension")
            )
            if existing_dim == VECTOR_DIMENSIONS:
                return
            logger.warning(
                "Index '%s' has dimension %s but expected %d — deleting and recreating.",
                INDEX_NAME, existing_dim, VECTOR_DIMENSIONS,
            )
            client.indices.delete(index=INDEX_NAME)
        except Exception:
            logger.exception("Could not inspect/delete existing index; attempting create anyway.")
            return
    client.indices.create(
        index=INDEX_NAME,
        body={
            "settings": {
                "index": {
                    "knn": True,
                    "knn.algo_param.ef_search": 100,
                }
            },
            "mappings": {
                "properties": {
                    "embedding": {
                        "type": "knn_vector",
                        "dimension": VECTOR_DIMENSIONS,
                        "method": {
                            "name": "hnsw",
                            "engine": "faiss",
                            "parameters": {"ef_construction": 128, "m": 16},
                        },
                    },
                    "text":      {"type": "text"},
                    "source":    {"type": "keyword"},
                    "file_type": {"type": "keyword"},
                    "chunk_id":  {"type": "integer"},
                }
            },
        },
    )
    logger.info("Created OpenSearch index: %s", INDEX_NAME)
    # OpenSearch Serverless KNN indexes need a few seconds after creation
    # before they accept vector writes — without this, concurrent Lambdas
    # hit the index before the KNN mapping is ready and get 400 errors.
    time.sleep(5)


# ---------------------------------------------------------------------------
# Lambda handler
# ---------------------------------------------------------------------------

def handler(event, context):
    client = get_opensearch_client()
    ensure_index_exists(client)

    for record in event.get("Records", []):
        bucket = record["s3"]["bucket"]["name"]
        key    = unquote_plus(record["s3"]["object"]["key"])  # decode URL-encoded spaces/chars
        ext    = "." + key.lower().rsplit(".", 1)[-1]

        logger.info("Processing s3://%s/%s", bucket, key)

        if ext not in SUPPORTED_EXTENSIONS:
            logger.info("Skipping unsupported file type: %s", key)
            continue

        try:
            text   = extract_text(bucket, key)
            chunks = chunk_text(text, CHUNK_SIZE, CHUNK_OVERLAP)
            logger.info("Split %s into %d chunks", key, len(chunks))

            for i, chunk in enumerate(chunks):
                embedding = embed_text(chunk)
                for attempt in range(4):
                    try:
                        client.index(
                            index=INDEX_NAME,
                            body={
                                "embedding": embedding,
                                "text":      chunk,
                                "source":    key,
                                "file_type": ext.lstrip("."),
                                "chunk_id":  i,
                            },
                        )
                        break
                    except Exception as e:
                        if attempt < 3:
                            wait = 2 ** attempt
                            logger.warning("Index write failed (attempt %d), retrying in %ds: %s", attempt + 1, wait, e)
                            time.sleep(wait)
                        else:
                            raise

            logger.info("Indexed %d chunks for %s", len(chunks), key)

        except Exception:
            logger.exception("Failed to process %s", key)

    return {"statusCode": 200, "body": "Ingestion complete"}
