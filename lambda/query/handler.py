"""
AWS RAG Chatbot - Query Lambda

Handles POST /chat API requests. Embeds the user's question using Amazon
Bedrock Titan, performs a KNN vector search against OpenSearch Serverless
to retrieve the most relevant document chunks, then passes those chunks as
context via Bedrock to generate a grounded answer.
"""

import json
import os
import logging

import boto3
from opensearchpy import OpenSearch, RequestsHttpConnection, AWSV4SignerAuth, NotFoundError

logger = logging.getLogger()
logger.setLevel(logging.INFO)

# --- Configuration from environment variables ---
OPENSEARCH_ENDPOINT = os.environ["OPENSEARCH_ENDPOINT"].replace("https://", "").rstrip("/")
INDEX_NAME          = os.environ.get("INDEX_NAME", "documents")
EMBEDDING_MODEL     = os.environ.get("EMBEDDING_MODEL", "amazon.titan-embed-text-v2:0")
GENERATION_MODEL    = os.environ.get("GENERATION_MODEL", "amazon.nova-micro-v1:0")
TOP_K               = int(os.environ.get("TOP_K", "5"))
REGION              = os.environ.get("AWS_REGION", "us-east-1")

bedrock_client = boto3.client("bedrock-runtime", region_name=REGION)

CORS_HEADERS = {
    "Content-Type": "application/json",
    "Access-Control-Allow-Origin": "*",
}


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


VECTOR_DIMENSIONS = 1024  # Must match the ingestion Lambda and OpenSearch index

def embed_text(text: str) -> list[float]:
    response = bedrock_client.invoke_model(
        modelId=EMBEDDING_MODEL,
        body=json.dumps({
            "inputText": text,
            "dimensions": VECTOR_DIMENSIONS,
            "normalize": True,
        }),
    )
    result = json.loads(response["body"].read())
    embedding = result.get("embedding") or result.get("embeddingsByType", {}).get("float")
    if not embedding:
        raise ValueError(f"Bedrock returned null embedding. Keys: {list(result.keys())}")
    return embedding


def search_documents(client: OpenSearch, query_embedding: list[float]) -> list[dict]:
    try:
        response = client.search(
            index=INDEX_NAME,
            body={
                "size": TOP_K,
                "query": {
                    "knn": {
                        "embedding": {
                            "vector": query_embedding,
                            "k": TOP_K,
                        }
                    }
                },
                "_source": ["text", "source", "chunk_id"],
            },
        )
    except NotFoundError:
        logger.warning("Index '%s' not found — no documents indexed yet.", INDEX_NAME)
        return []
    return [
        {
            "text":   hit["_source"]["text"],
            "source": hit["_source"]["source"],
            "score":  hit["_score"],
        }
        for hit in response["hits"]["hits"]
    ]


def generate_answer(question: str, context_chunks: list[dict]) -> tuple[str, list[str]]:
    context = "\n\n---\n\n".join(c["text"] for c in context_chunks)
    sources = sorted(set(c["source"] for c in context_chunks))

    prompt = (
        "You are a helpful assistant. Answer the user's question using ONLY the "
        "context provided below. If the answer is not in the context, say: "
        "\"I don't have enough information in the provided documents to answer that.\"\n\n"
        f"Context:\n{context}\n\n"
        f"Question: {question}\n\n"
        "Answer:"
    )

    response = bedrock_client.invoke_model(
        modelId=GENERATION_MODEL,
        body=json.dumps({
            "messages": [{"role": "user", "content": [{"text": prompt}]}],
            "inferenceConfig": {"maxTokens": 1024},
        }),
    )
    answer = json.loads(response["body"].read())["output"]["message"]["content"][0]["text"]
    return answer, sources


def handler(event, context):
    try:
        body     = json.loads(event.get("body") or "{}")
        question = body.get("question", "").strip()

        if not question:
            return {
                "statusCode": 400,
                "headers": CORS_HEADERS,
                "body": json.dumps({"error": "Missing 'question' field in request body"}),
            }

        logger.info("Question: %s", question)

        client          = get_opensearch_client()
        query_embedding = embed_text(question)
        chunks          = search_documents(client, query_embedding)

        if not chunks:
            return {
                "statusCode": 200,
                "headers": CORS_HEADERS,
                "body": json.dumps({
                    "answer":      "No documents have been indexed yet. Upload a PDF first.",
                    "sources":     [],
                    "chunks_used": 0,
                }),
            }

        answer, sources = generate_answer(question, chunks)
        logger.info("Generated answer from %d chunks across %d sources", len(chunks), len(sources))

        return {
            "statusCode": 200,
            "headers": CORS_HEADERS,
            "body": json.dumps({
                "answer":      answer,
                "sources":     sources,
                "chunks_used": len(chunks),
            }),
        }

    except Exception:
        logger.exception("Unhandled error in query handler")
        return {
            "statusCode": 500,
            "headers": CORS_HEADERS,
            "body": json.dumps({"error": "Internal server error"}),
        }
