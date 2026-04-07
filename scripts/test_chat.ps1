# =============================================================================
# test_chat.ps1
#
# Sends a question to the RAG chatbot API and prints the response.
#
# Usage:
#   .\scripts\test_chat.ps1 -StackName <name> -Region <region> -Question "your question"
#
# Example:
#   .\scripts\test_chat.ps1 -StackName rag-chatbot -Region us-east-1 -Question "What are the main topics?"
# =============================================================================

param(
    [Parameter(Mandatory)][string]$StackName,
    [Parameter(Mandatory)][string]$Region,
    [Parameter(Mandatory)][string]$Question
)

$ErrorActionPreference = "Stop"

$ApiUrl = aws cloudformation describe-stacks `
    --stack-name $StackName `
    --region     $Region `
    --query      "Stacks[0].Outputs[?OutputKey=='ChatApiEndpoint'].OutputValue" `
    --output     text

Write-Host "[+] Endpoint : $ApiUrl" -ForegroundColor Cyan
Write-Host "[+] Question : $Question" -ForegroundColor Cyan
Write-Host ""

$Body = @{ question = $Question } | ConvertTo-Json

$Response = Invoke-RestMethod `
    -Method      Post `
    -Uri         $ApiUrl `
    -ContentType "application/json" `
    -Body        $Body

Write-Host "Answer:" -ForegroundColor Green
Write-Host $Response.answer
Write-Host ""
Write-Host "Sources    : $($Response.sources -join ', ')"
Write-Host "Chunks used: $($Response.chunks_used)"
