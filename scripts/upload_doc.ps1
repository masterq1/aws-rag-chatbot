# =============================================================================
# upload_doc.ps1
#
# Uploads a PDF to the documents S3 bucket, triggering the ingestion Lambda.
#
# Usage:
#   .\scripts\upload_doc.ps1 -StackName <name> -Region <region> -PdfPath <path>
# =============================================================================

param(
    [Parameter(Mandatory)][string]$StackName,
    [Parameter(Mandatory)][string]$Region,
    [Parameter(Mandatory)][string]$PdfPath
)

$ErrorActionPreference = "Stop"

if (-not (Test-Path $PdfPath)) {
    Write-Error "File not found: $PdfPath"
    exit 1
}

$Bucket = aws cloudformation describe-stacks `
    --stack-name $StackName `
    --region     $Region `
    --query      "Stacks[0].Outputs[?OutputKey=='DocumentsBucketName'].OutputValue" `
    --output     text

$FileName = Split-Path $PdfPath -Leaf

Write-Host "[+] Uploading $FileName to s3://$Bucket/" -ForegroundColor Green
aws s3 cp $PdfPath "s3://$Bucket/$FileName"
Write-Host "[+] Upload complete. Ingestion Lambda is processing the document." -ForegroundColor Green
Write-Host "    Allow 30-60 seconds for indexing before querying."
