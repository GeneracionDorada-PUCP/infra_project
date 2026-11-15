<#
.SYNOPSIS
    Script maestro de orquestacion (IaC + Bootstrap) para desplegar la infraestructura
    completa de "La Generacion Dorada" en AWS usando CloudFormation y S3.

.DESCRIPTION
    Despliega en orden estricto de dependencias (sin acoplamiento circular):
    1. Red Base (network.yaml)                -> Stack: red-generacion-dorada
    2. Seguridad y NAT (security-nat.yaml)    -> Stack: seguridad-nat-generacion-dorada
    3. Almacenamiento S3 (storage.yaml)       -> Stack: storage-generacion-dorada
    4. Subida de setup-server.ps1 y el ZIP de Apache al Bucket S3 de Bootstrap
    5. Base de Datos RDS (database.yaml)      -> Stack: bd-generacion-dorada
    6. Balanceador ALB (loadbalancer.yaml)    -> Stack: balanceador-generacion-dorada
    7. Computo EC2 Windows (compute.yaml)     -> Stack: computo-generacion-dorada
#>

$ErrorActionPreference = "Stop"

# Detectar automaticamente la ruta de la carpeta 'infra' (funciona desde la raiz del workspace o desde infra_project)
if (Test-Path (Join-Path $PSScriptRoot "infra_project\infra")) {
    $InfraDir = Join-Path $PSScriptRoot "infra_project\infra"
} elseif (Test-Path (Join-Path $PSScriptRoot "infra")) {
    $InfraDir = Join-Path $PSScriptRoot "infra"
} else {
    throw "No se encontro el directorio 'infra'. Ejecuta este script desde la raiz del proyecto."
}

$Region = "us-east-1"

Write-Host "=================================================================" -ForegroundColor Cyan
Write-Host " ORQUESTADOR DE DESPLIEGUE IAC - LA GENERACION DORADA (AWS)      " -ForegroundColor Cyan
Write-Host "=================================================================" -ForegroundColor Cyan

# ---------------------------------------------------------------------
# 0. VALIDAR SESION DE AWS CLI Y OBTENER ACCOUNT ID
# ---------------------------------------------------------------------
Write-Host "`n[0/7] Verificando credenciales activas de AWS CLI..." -ForegroundColor Yellow
$AccountId = (aws sts get-caller-identity --query "Account" --output text --region $Region)
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($AccountId)) {
    throw "Error: No se pudo autenticar con AWS CLI. Verifica tus credenciales (~/.aws/credentials) en AWS Academy."
}
Write-Host " -> Conectado a la cuenta AWS: $AccountId (Region: $Region)" -ForegroundColor Green

# ---------------------------------------------------------------------
# 1. DESPLEGAR STACK DE RED BASE (VPC, Subredes, IGW)
# ---------------------------------------------------------------------
Write-Host "`n[1/7] Desplegando Stack de Red (red-generacion-dorada)..." -ForegroundColor Yellow
aws cloudformation deploy `
    --template-file "$InfraDir\network.yaml" `
    --stack-name "red-generacion-dorada" `
    --region $Region `
    --no-fail-on-empty-changeset
if ($LASTEXITCODE -ne 0) { throw "Fallo el despliegue de red-generacion-dorada." }
Write-Host " -> Stack 'red-generacion-dorada' listo." -ForegroundColor Green

# ---------------------------------------------------------------------
# 2. DESPLEGAR STACK DE SEGURIDAD Y NAT GATEWAY
# ---------------------------------------------------------------------
Write-Host "`n[2/7] Desplegando Stack de Seguridad y NAT (seguridad-nat-generacion-dorada)..." -ForegroundColor Yellow
aws cloudformation deploy `
    --template-file "$InfraDir\security-nat.yaml" `
    --stack-name "seguridad-nat-generacion-dorada" `
    --region $Region `
    --no-fail-on-empty-changeset
if ($LASTEXITCODE -ne 0) { throw "Fallo el despliegue de seguridad-nat-generacion-dorada." }
Write-Host " -> Stack 'seguridad-nat-generacion-dorada' listo." -ForegroundColor Green

# ---------------------------------------------------------------------
# 3. DESPLEGAR STACK DE ALMACENAMIENTO S3 (Bootstrap Bucket)
# ---------------------------------------------------------------------
Write-Host "`n[3/7] Desplegando Stack de Almacenamiento S3 (storage-generacion-dorada)..." -ForegroundColor Yellow
aws cloudformation deploy `
    --template-file "$InfraDir\storage.yaml" `
    --stack-name "storage-generacion-dorada" `
    --region $Region `
    --no-fail-on-empty-changeset
if ($LASTEXITCODE -ne 0) { throw "Fallo el despliegue de storage-generacion-dorada." }
Write-Host " -> Stack 'storage-generacion-dorada' listo." -ForegroundColor Green

# ---------------------------------------------------------------------
# 4. SUBIR setup-server.ps1 Y EL ZIP DE APACHE AL BUCKET S3 ANTES DE LA EC2
# ---------------------------------------------------------------------
$BucketName = "infra-generacion-dorada-$AccountId"
Write-Host "`n[4/7] Subiendo script y artefactos al bucket s3://$BucketName/ ..." -ForegroundColor Yellow

aws s3 cp "$InfraDir\setup-server.ps1" "s3://$BucketName/setup-server.ps1" --region $Region
if ($LASTEXITCODE -ne 0) { throw "Fallo la subida de setup-server.ps1 al bucket S3." }
Write-Host " -> Script 'setup-server.ps1' cargado exitosamente en S3." -ForegroundColor Green

aws s3 cp "$InfraDir\httpd-2.4.66-251206-Win64-VS17.zip" "s3://$BucketName/artifacts/httpd-2.4.66-251206-Win64-VS17.zip" --region $Region
if ($LASTEXITCODE -ne 0) { throw "Fallo la subida de httpd-2.4.66-251206-Win64-VS17.zip al bucket S3." }
Write-Host " -> Artefacto 'httpd-2.4.66-251206-Win64-VS17.zip' cargado exitosamente en S3." -ForegroundColor Green

# ---------------------------------------------------------------------
# 5. DESPLEGAR STACK DE BASE DE DATOS (Amazon RDS PostgreSQL)
# ---------------------------------------------------------------------
Write-Host "`n[5/7] Desplegando Stack de Base de Datos RDS (bd-generacion-dorada)..." -ForegroundColor Yellow
aws cloudformation deploy `
    --template-file "$InfraDir\database.yaml" `
    --stack-name "bd-generacion-dorada" `
    --region $Region `
    --no-fail-on-empty-changeset
if ($LASTEXITCODE -ne 0) { throw "Fallo el despliegue de bd-generacion-dorada." }
Write-Host " -> Stack 'bd-generacion-dorada' listo." -ForegroundColor Green

# ---------------------------------------------------------------------
# 6. DESPLEGAR STACK DEL APPLICATION LOAD BALANCER (ALB + Target Group)
# Se despliega ANTES de Computo para exportar 'balanceador-generacion-dorada-TargetGroupArn'
# ---------------------------------------------------------------------
Write-Host "`n[6/7] Desplegando Stack de Balanceador de Carga (balanceador-generacion-dorada)..." -ForegroundColor Yellow
aws cloudformation deploy `
    --template-file "$InfraDir\loadbalancer.yaml" `
    --stack-name "balanceador-generacion-dorada" `
    --region $Region `
    --no-fail-on-empty-changeset
if ($LASTEXITCODE -ne 0) { throw "Fallo el despliegue de balanceador-generacion-dorada." }
Write-Host " -> Stack 'balanceador-generacion-dorada' listo." -ForegroundColor Green

# ---------------------------------------------------------------------
# 7. DESPLEGAR STACK DE COMPUTO (Instancia EC2 Windows Server + UserData)
# ---------------------------------------------------------------------
Write-Host "`n[7/7] Desplegando Stack de Computo EC2 (computo-generacion-dorada)..." -ForegroundColor Yellow
aws cloudformation deploy `
    --template-file "$InfraDir\compute.yaml" `
    --stack-name "computo-generacion-dorada" `
    --region $Region `
    --no-fail-on-empty-changeset
if ($LASTEXITCODE -ne 0) { throw "Fallo el despliegue de computo-generacion-dorada." }
Write-Host " -> Stack 'computo-generacion-dorada' listo." -ForegroundColor Green

# Registrar inmediatamente la instancia EC2 en el Target Group del ALB (puerto 80)
$TargetGroupArn = (aws cloudformation describe-stacks `
    --stack-name "balanceador-generacion-dorada" `
    --query "Stacks[0].Outputs[?OutputKey=='AppTargetGroupArn'].OutputValue" `
    --output text `
    --region $Region)

$InstanceId = (aws cloudformation describe-stacks `
    --stack-name "computo-generacion-dorada" `
    --query "Stacks[0].Outputs[?OutputKey=='InstanceId'].OutputValue" `
    --output text `
    --region $Region)

if (-not [string]::IsNullOrWhiteSpace($TargetGroupArn) -and -not [string]::IsNullOrWhiteSpace($InstanceId)) {
    aws elbv2 register-targets --target-group-arn $TargetGroupArn --targets Id=$InstanceId,Port=80 --region $Region
    Write-Host " -> Instancia EC2 ($InstanceId) registrada en el Target Group (Puerto 80)." -ForegroundColor Green
}

# Obtener el DNS publico del ALB para mostrarlo en consola
$AlbDns = (aws cloudformation describe-stacks `
    --stack-name "balanceador-generacion-dorada" `
    --query "Stacks[0].Outputs[?OutputKey=='ALBDNSName'].OutputValue" `
    --output text `
    --region $Region)

Write-Host "`n=================================================================" -ForegroundColor Cyan
Write-Host " DESPLIEGUE COMPLETO DE ARQUITECTURA FINALIZADO EXITOSAMENTE     " -ForegroundColor Cyan
if (-not [string]::IsNullOrWhiteSpace($AlbDns)) {
    Write-Host " URL Publica del ALB: http://$AlbDns" -ForegroundColor Green
}
Write-Host "=================================================================" -ForegroundColor Cyan
