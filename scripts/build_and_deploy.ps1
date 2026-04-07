# =============================================================================
# build_and_deploy.ps1
#
# Packages all Lambda functions, uploads ZIPs to a staging S3 bucket, deploys
# the CloudFormation stack, then injects the API URL into the frontend and
# uploads it to the CloudFront-backed S3 bucket.
#
# Usage:
#   .\scripts\build_and_deploy.ps1 -StackName <name> -Region <region> [-DeployBucket <bucket>]
#
# Prerequisites:
#   - AWS CLI configured (aws configure)
#   - Python 3.11+ with pip in PATH
# =============================================================================

param(
    [Parameter(Mandatory)][string]$StackName,
    [Parameter(Mandatory)][string]$Region,
    [string]$DeployBucket = ""
)

$ErrorActionPreference = "Stop"

$AccountId = (aws sts get-caller-identity --query Account --output text)
if (-not $DeployBucket) {
    $DeployBucket = "${StackName}-deploy-${AccountId}"
}

$RootDir  = Split-Path $PSScriptRoot -Parent
$BuildDir = Join-Path $RootDir ".build"

Write-Host "======================================================" -ForegroundColor Cyan
Write-Host "  Stack        : $StackName"
Write-Host "  Region       : $Region"
Write-Host "  Account      : $AccountId"
Write-Host "  Deploy bucket: $DeployBucket"
Write-Host "======================================================" -ForegroundColor Cyan

# --- Create deployment bucket if needed ------------------------------------
$ErrorActionPreference = "Continue"
$null = aws s3api head-bucket --bucket $DeployBucket --region $Region 2>&1
$ErrorActionPreference = "Stop"
if ($LASTEXITCODE -ne 0) {
    Write-Host "[+] Creating deployment bucket: $DeployBucket" -ForegroundColor Green
    if ($Region -eq "us-east-1") {
        aws s3api create-bucket --bucket $DeployBucket --region $Region
    } else {
        aws s3api create-bucket `
            --bucket $DeployBucket `
            --region $Region `
            --create-bucket-configuration LocationConstraint=$Region
    }
}

# --- Build a Lambda package -------------------------------------------------
function Build-Lambda {
    param([string]$Name)

    $Src = Join-Path $RootDir "lambda\$Name"
    $Pkg = Join-Path $BuildDir $Name
    $Zip = Join-Path $BuildDir "${Name}.zip"

    Write-Host "[+] Building lambda/$Name..." -ForegroundColor Green

    if (Test-Path $Pkg) { Remove-Item $Pkg -Recurse -Force }
    New-Item -ItemType Directory -Path $Pkg | Out-Null

    # Install Linux-compatible binaries — critical when building on Windows.
    # Without --platform, pip installs Windows wheels which fail on Lambda (Linux).
    pip install --quiet `
        --target $Pkg `
        --requirement (Join-Path $Src "requirements.txt") `
        --platform manylinux2014_x86_64 `
        --python-version 3.11 `
        --only-binary=:all: `
        --upgrade

    # Copy handler
    Copy-Item (Join-Path $Src "handler.py") $Pkg

    # Zip
    if (Test-Path $Zip) { Remove-Item $Zip -Force }
    Compress-Archive -Path "$Pkg\*" -DestinationPath $Zip
    Write-Host "    -> $Zip"
}

# Clean build dir to prevent stale Windows binaries from being reused
if (Test-Path $BuildDir) { Remove-Item $BuildDir -Recurse -Force }
New-Item -ItemType Directory -Path $BuildDir -Force | Out-Null
Build-Lambda "ingestion"
Build-Lambda "query"
Build-Lambda "presign"

# --- Upload ZIPs to S3 ------------------------------------------------------
Write-Host "[+] Uploading Lambda packages to s3://$DeployBucket/lambda/" -ForegroundColor Green
aws s3 cp (Join-Path $BuildDir "ingestion.zip") "s3://$DeployBucket/lambda/ingestion.zip"
aws s3 cp (Join-Path $BuildDir "query.zip")     "s3://$DeployBucket/lambda/query.zip"
aws s3 cp (Join-Path $BuildDir "presign.zip")   "s3://$DeployBucket/lambda/presign.zip"

# --- Deploy CloudFormation --------------------------------------------------
Write-Host "[+] Deploying CloudFormation stack: $StackName" -ForegroundColor Green
aws cloudformation deploy `
    --stack-name        $StackName `
    --template-file     (Join-Path $RootDir "cloudformation\template.yaml") `
    --parameter-overrides "DeploymentBucket=$DeployBucket" `
    --capabilities      CAPABILITY_NAMED_IAM `
    --region            $Region `
    --no-fail-on-empty-changeset

# --- Force Lambda code updates (CFN skips these when S3 key is unchanged) ---
Write-Host "[+] Updating Lambda function code..." -ForegroundColor Green
@("ingestion", "query", "presign") | ForEach-Object {
    aws lambda update-function-code `
        --function-name "${StackName}-${_}" `
        --s3-bucket     $DeployBucket `
        --s3-key        "lambda/${_}.zip" `
        --region        $Region | Out-Null
    Write-Host "    -> ${StackName}-${_} updated"
}

# --- Read stack outputs -----------------------------------------------------
$outputs = aws cloudformation describe-stacks `
    --stack-name $StackName `
    --region     $Region `
    --query      "Stacks[0].Outputs" `
    --output     json | ConvertFrom-Json

function Get-Output([string]$Key) {
    return ($outputs | Where-Object { $_.OutputKey -eq $Key }).OutputValue
}

$ApiBaseUrl      = Get-Output "ApiBaseUrl"
$FrontendBucket  = Get-Output "FrontendBucketName"
$FrontendUrl     = Get-Output "FrontendUrl"

# --- Build and upload frontend ----------------------------------------------
if (-not $ApiBaseUrl) {
    Write-Error "ApiBaseUrl output not found in stack. Re-run after stack is fully deployed."
    exit 1
}
Write-Host "[+] Building frontend (API base: $ApiBaseUrl)..." -ForegroundColor Green

$HtmlSrc  = Join-Path $RootDir "frontend\index.html"
$HtmlDest = Join-Path $BuildDir "index.html"

$html = Get-Content $HtmlSrc -Raw -Encoding UTF8
$html = $html -replace '__API_BASE__', $ApiBaseUrl

# Write UTF-8 without BOM — PowerShell's default UTF8 adds a BOM which
# breaks emoji rendering in browsers
[System.IO.File]::WriteAllText(
    $HtmlDest,
    $html,
    (New-Object System.Text.UTF8Encoding $false)
)

Write-Host "[+] Uploading frontend to s3://$FrontendBucket/" -ForegroundColor Green
aws s3 cp $HtmlDest "s3://$FrontendBucket/index.html" --content-type "text/html; charset=utf-8"

# --- Print outputs ----------------------------------------------------------
Write-Host ""
Write-Host "======================================================" -ForegroundColor Cyan
Write-Host "  Deployment complete!" -ForegroundColor Green
Write-Host "======================================================" -ForegroundColor Cyan

foreach ($o in $outputs) {
    Write-Host ("  {0,-30} {1}" -f $o.OutputKey, $o.OutputValue)
}

Write-Host ""
Write-Host "  Open your chatbot at:" -ForegroundColor Yellow
Write-Host "  $FrontendUrl" -ForegroundColor Yellow
Write-Host ""
Write-Host "  Note: The URL is HTTP (S3 static website). Use the API Gateway URL for API calls." -ForegroundColor DarkYellow
