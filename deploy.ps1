<#
.SYNOPSIS
    Orquestador maestro idempotente (IaC + Bootstrap) para desplegar la infraestructura
    completa de "La Generacion Dorada" en AWS con proteccion contra reemplazos.

.DESCRIPTION
    Despliega los 7 stacks de CloudFormation en orden estricto de dependencias:
    1. network       -> red-generacion-dorada            (templates/network.yaml)
    2. security-nat  -> seguridad-nat-generacion-dorada  (templates/security-nat.yaml)
    3. storage       -> storage-generacion-dorada        (templates/storage.yaml) + subida S3
    4. database      -> base-datos-generacion-dorada     (templates/database.yaml)
    5. loadbalancer  -> balanceador-generacion-dorada    (templates/loadbalancer.yaml)
    6. compute       -> computo-generacion-dorada        (templates/compute.yaml) + registro ALB
    7. observability -> observabilidad-generacion-dorada (templates/observability.yaml)

.PARAMETER Region
    Region de AWS donde se desplegara la infraestructura (Default: us-east-1).

.PARAMETER CertificateArn
    ARN del certificado SSL/TLS en ACM (se inyecta solo si el template declara el parametro CertificateArn).

.PARAMETER ApacheZipPath
    Ruta local al binario ZIP de Apache Lounge win64 (Default: $env:USERPROFILE\Downloads\httpd-2.4.66-251206-Win64-VS17.zip).

.PARAMETER Stacks
    Lista opcional de stacks a desplegar (por clave corta o nombre completo de stack). Por defecto despliega todos.

.PARAMETER DryRun
    Crea e inspecciona los Change Sets mostrando la tabla de cambios sin aplicarlos ni modificar recursos.

.PARAMETER AllowReplacement
    Permite ejecutar Change Sets en stacks existentes aunque incluyan Replacement = True/Conditional o Action = Remove.

.PARAMETER Cloudflare
    Automatiza la validacion DNS del certificado ACM y la creacion del registro CNAME raiz en Cloudflare.

.PARAMETER Runners
    Automatiza la descarga, instalacion y registro de los 2 Self-Hosted Runners de GitHub Actions en la EC2 via SSM.

.PARAMETER Database
    Automatiza el export fresco de la base de desarrollo, la creacion/actualizacion del secreto en Secrets Manager y el restore en RDS via tunel SSM.

.PARAMETER Pipelines
    Automatiza el disparo secuencial de los workflows deploy.yml (backend y frontend) y la verificacion Smoke Test HTTPS.

.PARAMETER Domain
    Dominio publico para el Smoke Test HTTPS (opcional; si se usa -Cloudflare, toma automaticamente el nombre de la zona).
#>

param(
    [string]$Region = "us-east-1",
    [string]$CertificateArn = "arn:aws:acm:us-east-1:549579195825:certificate/a7306091-1703-4ebb-a361-3e919b782f37",
    [string]$ApacheZipPath = "$env:USERPROFILE\Downloads\httpd-2.4.66-251206-Win64-VS17.zip",
    [string[]]$Stacks = @("network", "security-nat", "storage", "database", "loadbalancer", "compute", "observability"),
    [switch]$DryRun,
    [switch]$AllowReplacement,
    [switch]$Cloudflare,
    [switch]$Runners,
    [switch]$Database,
    [switch]$Pipelines,
    [string]$Domain = ""
)

$ErrorActionPreference = "Stop"

# =====================================================================
# 1. RESOLUCION DE RUTAS LOCALES CON $PSScriptRoot
# =====================================================================
$TemplatesDir = Join-Path $PSScriptRoot "templates"
$ScriptsDir   = Join-Path $PSScriptRoot "scripts"
$SetupScript  = Join-Path $ScriptsDir "setup-server.ps1"

if (-not (Test-Path $TemplatesDir)) {
    throw "No se encontro el directorio de plantillas en: $TemplatesDir"
}
if (-not (Test-Path $SetupScript)) {
    throw "No se encontro el script de aprovisionamiento en: $SetupScript"
}

$StackDefinitions = @(
    @{ Key = "network";       StackName = "red-generacion-dorada";            Template = Join-Path $TemplatesDir "network.yaml" }
    @{ Key = "security-nat";  StackName = "seguridad-nat-generacion-dorada";  Template = Join-Path $TemplatesDir "security-nat.yaml" }
    @{ Key = "storage";       StackName = "storage-generacion-dorada";        Template = Join-Path $TemplatesDir "storage.yaml" }
    @{ Key = "database";      StackName = "base-datos-generacion-dorada";     Template = Join-Path $TemplatesDir "database.yaml" }
    @{ Key = "loadbalancer";  StackName = "balanceador-generacion-dorada";    Template = Join-Path $TemplatesDir "loadbalancer.yaml" }
    @{ Key = "compute";       StackName = "computo-generacion-dorada";        Template = Join-Path $TemplatesDir "compute.yaml" }
    @{ Key = "observability"; StackName = "observabilidad-generacion-dorada"; Template = Join-Path $TemplatesDir "observability.yaml" }
)

foreach ($def in $StackDefinitions) {
    if (-not (Test-Path $def.Template)) {
        throw "No se encontro el template requerido: $($def.Template)"
    }
}

# =====================================================================
# 2. FUNCIONES AUXILIARES DE ORQUESTACION Y PROTECCION DE CHANGE SETS
# =====================================================================
function Test-StackExists {
    param([string]$StackName)
    $PrevEA = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    $status = aws cloudformation describe-stacks --stack-name $StackName --query "Stacks[0].StackStatus" --output text --region $Region 2>$null
    $code = $LASTEXITCODE
    $ErrorActionPreference = $PrevEA

    if ($code -ne 0 -or [string]::IsNullOrWhiteSpace($status) -or $status -eq "REVIEW_IN_PROGRESS") {
        return $false
    }
    return $true
}

function Test-TemplateDeclaresParameter {
    param(
        [string]$TemplatePath,
        [string]$ParameterName
    )
    $content = Get-Content -Path $TemplatePath -Raw
    if ($content -match "(?ms)^Parameters\s*:.*^\s{2}$([regex]::Escape($ParameterName))\s*:") {
        return $true
    }
    return $false
}

function Get-StackOutput {
    param(
        [string]$StackName,
        [string]$OutputKey
    )
    $PrevEA = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    $val = aws cloudformation describe-stacks `
        --stack-name $StackName `
        --query "Stacks[0].Outputs[?OutputKey=='$OutputKey'].OutputValue" `
        --output text `
        --region $Region 2>$null
    $code = $LASTEXITCODE
    $ErrorActionPreference = $PrevEA
    if ($code -ne 0 -or $val -eq "None") { return $null }
    return $val
}

function Deploy-CloudFormationStack {
    param(
        [string]$Key,
        [string]$StackName,
        [string]$TemplatePath
    )

    Write-Host "`n[$Key] Procesando stack '$StackName' ($(Split-Path $TemplatePath -Leaf))..." -ForegroundColor Yellow

    # Construir argumentos base para aws cloudformation deploy
    $deployArgs = @(
        "cloudformation", "deploy",
        "--template-file", $TemplatePath,
        "--stack-name", $StackName,
        "--region", $Region,
        "--no-fail-on-empty-changeset"
    )

    # Pasar CertificateArn solo si el template declara ese parametro
    if ((Test-TemplateDeclaresParameter -TemplatePath $TemplatePath -ParameterName "CertificateArn") -and -not [string]::IsNullOrWhiteSpace($CertificateArn)) {
        Write-Host " -> Inyectando parametro CertificateArn declarado en el template." -ForegroundColor Gray
        $deployArgs += @("--parameter-overrides", "CertificateArn=$CertificateArn")
    }

    $stackExists = Test-StackExists -StackName $StackName

    # Si el stack NO existe aun y no estamos en modo -DryRun, desplegar directamente
    if (-not $stackExists -and -not $DryRun) {
        Write-Host " -> El stack '$StackName' no existe aun. Creando stack..." -ForegroundColor Cyan
        & aws @deployArgs
        if ($LASTEXITCODE -ne 0) {
            throw "Fallo la creacion del stack '$StackName'."
        }
        Write-Host " -> Stack '$StackName' creado exitosamente." -ForegroundColor Green
        return "CREATED"
    }

    # Si el stack YA existe (o si se solicito -DryRun), crear primero el Change Set sin ejecutarlo
    $csArgs = $deployArgs + @("--no-execute-changeset")
    Write-Host " -> Generando Change Set (--no-execute-changeset) para '$StackName'..." -ForegroundColor Cyan

    $PrevEA = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    $deployOutput = & aws @csArgs 2>&1 | Out-String
    $deployExitCode = $LASTEXITCODE
    $ErrorActionPreference = $PrevEA

    if ($deployExitCode -ne 0) {
        throw "Error al crear el Change Set para '$StackName':`n$deployOutput"
    }

    if ($deployOutput -match "No changes to deploy") {
        Write-Host " -> Sin cambios en '$StackName'." -ForegroundColor Green
        return "NO_CHANGES"
    }

    # Obtener el ID/ARN del Change Set creado
    $changeSetId = $null
    if ($deployOutput -match "(--change-set-name\s+)([^\s\r\n]+)") {
        $changeSetId = $Matches[2]
    } else {
        $changeSetId = aws cloudformation list-change-sets `
            --stack-name $StackName `
            --query "Summaries[-1].ChangeSetId" `
            --output text `
            --region $Region
        if ($LASTEXITCODE -ne 0) {
            throw "No se pudo obtener el ChangeSetId para '$StackName'."
        }
    }

    # Describir el Change Set para inspeccionar recursos, acciones y reemplazos
    $csJsonRaw = aws cloudformation describe-change-set `
        --stack-name $StackName `
        --change-set-name $changeSetId `
        --region $Region `
        --output json
    if ($LASTEXITCODE -ne 0) {
        throw "Fallo describe-change-set para '$StackName'."
    }

    $csData = $csJsonRaw | ConvertFrom-Json
    if (-not $csData.Changes -or $csData.Changes.Count -eq 0) {
        Write-Host " -> Sin cambios en '$StackName'." -ForegroundColor Green
        return "NO_CHANGES"
    }

    # Construir e imprimir tabla de cambios
    $changeTable = foreach ($item in $csData.Changes) {
        $rc = $item.ResourceChange
        [PSCustomObject]@{
            Recurso     = $rc.LogicalResourceId
            Tipo        = $rc.ResourceType
            Accion      = $rc.Action
            Replacement = if ($rc.Replacement) { $rc.Replacement } else { "N/A" }
        }
    }

    Write-Host " -> Cambios detectados en '$StackName':" -ForegroundColor Cyan
    $changeTable | Format-Table -AutoSize | Out-Host

    if ($DryRun) {
        Write-Host " -> [DryRun] Change Set inspeccionado (no se ejecuta)." -ForegroundColor Magenta
        return "DRY_RUN"
    }

    # Verificar si algun recurso tiene Replacement = True/Conditional o Action = Remove
    $dangerousChanges = $changeTable | Where-Object {
        $_.Replacement -in @("True", "Conditional") -or $_.Accion -eq "Remove"
    }

    if ($dangerousChanges -and -not $AllowReplacement) {
        $affected = ($dangerousChanges | ForEach-Object { "$($_.Recurso) (Accion=$($_.Accion), Replacement=$($_.Replacement))" }) -join ", "
        throw "DETENIDO POR SEGURIDAD: El Change Set para '$StackName' requiere reemplazo o eliminacion de recursos: [$affected]. Si es intencional, vuelve a ejecutar con el switch -AllowReplacement."
    }

    # Ejecutar el Change Set validado y esperar a que termine la actualizacion
    Write-Host " -> Ejecutando Change Set en '$StackName'..." -ForegroundColor Cyan
    aws cloudformation execute-change-set `
        --stack-name $StackName `
        --change-set-name $changeSetId `
        --region $Region
    if ($LASTEXITCODE -ne 0) {
        throw "Fallo execute-change-set en '$StackName'."
    }

    if ($stackExists) {
        Write-Host " -> Esperando a que finalice la actualizacion de '$StackName'..." -ForegroundColor Cyan
        aws cloudformation wait stack-update-complete --stack-name $StackName --region $Region
    } else {
        Write-Host " -> Esperando a que finalice la creacion de '$StackName'..." -ForegroundColor Cyan
        aws cloudformation wait stack-create-complete --stack-name $StackName --region $Region
    }

    if ($LASTEXITCODE -ne 0) {
        throw "El stack '$StackName' no completo su despliegue correctamente."
    }

    Write-Host " -> Stack '$StackName' actualizado exitosamente." -ForegroundColor Green
    return "UPDATED"
}

function Ensure-ComputeKeyPair {
    param([string]$TemplatePath)

    $content = Get-Content -Path $TemplatePath -Raw
    if ($content -match "(?m)^\s*KeyName\s*:\s*['""]?([A-Za-z0-9_.-]+)['""]?\s*$") {
        $keyName = $Matches[1]
    } elseif ($content -match "(?ms)KeyName\s*:.*?Default\s*:\s*['""]?([A-Za-z0-9_.-]+)['""]?\s*$") {
        $keyName = $Matches[1]
    } else {
        throw "No se pudo determinar el nombre del Key Pair desde el template: $TemplatePath"
    }

    if ($DryRun) {
        Write-Host " -> [DryRun] Se omite verificacion/creacion del Key Pair '$keyName'." -ForegroundColor Magenta
        return
    }

    $PrevEA = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    aws ec2 describe-key-pairs --key-names $keyName --region $Region >$null 2>&1
    $existsCode = $LASTEXITCODE
    $ErrorActionPreference = $PrevEA

    if ($existsCode -eq 0) {
        return
    }

    $sshDir  = Join-Path $env:USERPROFILE ".ssh-gd"
    $pemPath = Join-Path $sshDir "$keyName.pem"
    New-Item -ItemType Directory -Path $sshDir -Force | Out-Null

    Write-Host " -> Key Pair '$keyName' no existe en AWS. Creandolo y guardando llave en '$pemPath'..." -ForegroundColor Cyan
    $keyMaterial = (aws ec2 create-key-pair --key-name $keyName --query "KeyMaterial" --output text --region $Region) | Out-String
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($keyMaterial)) {
        throw "Fallo la creacion del Key Pair '$keyName' en AWS."
    }

    [System.IO.File]::WriteAllText($pemPath, $keyMaterial, (New-Object System.Text.UTF8Encoding $false))
    Write-Host " -> Key Pair '$keyName' creado y guardado fuera del repo en '$pemPath'." -ForegroundColor Green
}

function Publish-BootstrapArtifacts {
    param([string]$BucketName)

    Write-Host "`n[s3-bootstrap] Sincronizando artefactos de bootstrap en s3://$BucketName/ ..." -ForegroundColor Yellow

    if ($DryRun) {
        Write-Host " -> [DryRun] Se omite subida de setup-server.ps1 y verificacion/subida del ZIP de Apache." -ForegroundColor Magenta
        return
    }

    # 1. Subir siempre setup-server.ps1 con la clave exacta 'setup-server.ps1'
    Write-Host " -> Subiendo 'scripts/setup-server.ps1' a s3://$BucketName/setup-server.ps1 ..."
    aws s3 cp $SetupScript "s3://$BucketName/setup-server.ps1" --region $Region
    if ($LASTEXITCODE -ne 0) {
        throw "Fallo la subida de setup-server.ps1 al bucket S3 '$BucketName'."
    }

    # 2. Verificar si el ZIP de Apache ya existe en S3 con head-object
    $ApacheS3Key = "artifacts/httpd-2.4.66-251206-Win64-VS17.zip"
    $PrevEA = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    aws s3api head-object --bucket $BucketName --key $ApacheS3Key --region $Region >$null 2>&1
    $headExitCode = $LASTEXITCODE
    $ErrorActionPreference = $PrevEA

    if ($headExitCode -eq 0) {
        Write-Host " -> El artefacto '$ApacheS3Key' ya existe en S3. Se omite la subida." -ForegroundColor Green
    } else {
        if (-not (Test-Path $ApacheZipPath)) {
            throw "Falta el artefacto de Apache: no existe en s3://$BucketName/$ApacheS3Key ni en la ruta local '$ApacheZipPath'. Descargalo o especifica -ApacheZipPath."
        }
        Write-Host " -> Subiendo '$ApacheZipPath' a s3://$BucketName/$ApacheS3Key ..."
        aws s3 cp $ApacheZipPath "s3://$BucketName/$ApacheS3Key" --region $Region
        if ($LASTEXITCODE -ne 0) {
            throw "Fallo la subida del ZIP de Apache a s3://$BucketName/$ApacheS3Key."
        }
        Write-Host " -> Artefacto '$ApacheS3Key' subido exitosamente." -ForegroundColor Green
    }

    # 3. Verificar si el ZIP de NSSM ya existe en S3 con head-object
    $NssmS3Key          = "artifacts/nssm-2.24-101-g897c7ad.zip"
    $NssmExpectedSha256 = "99F5045FFFBFFB745D67FE3A065A953C4A3D9C253B868892D9B685B0EE7D07B8"
    $NssmChocoUrl       = "https://community.chocolatey.org/api/v2/package/nssm/2.24.101.20180116"

    $PrevEA = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    aws s3api head-object --bucket $BucketName --key $NssmS3Key --region $Region >$null 2>&1
    $nssmHeadExitCode = $LASTEXITCODE
    $ErrorActionPreference = $PrevEA

    if ($nssmHeadExitCode -eq 0) {
        Write-Host " -> El artefacto '$NssmS3Key' ya existe en S3. Se omite la subida." -ForegroundColor Green
    } else {
        $nssmTempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("gd-nssm-" + [guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Path $nssmTempDir -Force | Out-Null
        try {
            $nupkgZipPath    = Join-Path $nssmTempDir "nssm.2.24.101.20180116.zip"
            $nupkgExtractDir = Join-Path $nssmTempDir "extracted"
            $innerNssmZip    = Join-Path $nupkgExtractDir "tools\nssm-2.24-101-g897c7ad.zip"

            Write-Host " -> Descargando paquete NSSM desde Chocolatey ($NssmChocoUrl)..." -ForegroundColor Cyan
            Invoke-WebRequest -Uri $NssmChocoUrl -OutFile $nupkgZipPath -UseBasicParsing -TimeoutSec 60

            Expand-Archive -Path $nupkgZipPath -DestinationPath $nupkgExtractDir -Force
            if (-not (Test-Path -LiteralPath $innerNssmZip)) {
                throw "No se encontro 'tools\nssm-2.24-101-g897c7ad.zip' dentro del paquete descargado de Chocolatey."
            }

            $actualNssmSha256 = (Get-FileHash -LiteralPath $innerNssmZip -Algorithm SHA256).Hash
            if ($actualNssmSha256 -ne $NssmExpectedSha256) {
                throw "Verificacion SHA-256 fallida para NSSM (Esperado: $NssmExpectedSha256, Actual: $actualNssmSha256). Se aborta sin subir a S3."
            }

            Write-Host " -> SHA-256 de NSSM verificado. Subiendo a s3://$BucketName/$NssmS3Key ..." -ForegroundColor Cyan
            aws s3 cp $innerNssmZip "s3://$BucketName/$NssmS3Key" --region $Region
            if ($LASTEXITCODE -ne 0) {
                throw "Fallo la subida del ZIP de NSSM a s3://$BucketName/$NssmS3Key."
            }
            Write-Host " -> Artefacto '$NssmS3Key' subido exitosamente." -ForegroundColor Green
        } finally {
            if (Test-Path -LiteralPath $nssmTempDir) {
                Remove-Item -LiteralPath $nssmTempDir -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }
}

# =====================================================================
# 3. EJECUCION PRINCIPAL DEL ORQUESTADOR
# =====================================================================
Write-Host "=================================================================" -ForegroundColor Cyan
Write-Host " ORQUESTADOR DE DESPLIEGUE IAC - LA GENERACION DORADA (AWS)      " -ForegroundColor Cyan
Write-Host "=================================================================" -ForegroundColor Cyan

Write-Host "`n[0] Validando sesion de AWS CLI..." -ForegroundColor Yellow
$AccountId = (aws sts get-caller-identity --query "Account" --output text --region $Region)
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($AccountId)) {
    throw "No se pudo autenticar con AWS CLI. Verifica tus credenciales activas de AWS Academy."
}
$BucketName = "infra-generacion-dorada-$AccountId"
Write-Host " -> Cuenta AWS: $AccountId | Region: $Region | Bucket: $BucketName" -ForegroundColor Green

# Preservar parametros de deploy.ps1 antes de hacer dot-source (los bloques param() de los scripts pisan $Region y $Domain)
$DeployBoundRegion = $Region
$DeployBoundDomain = $Domain

if ($Cloudflare) {
    $CfScriptPath = Join-Path $ScriptsDir "cloudflare-dns.ps1"
    if (-not (Test-Path $CfScriptPath)) {
        throw "No se encontro el script de Cloudflare en: $CfScriptPath"
    }
    $cfInitTimer = [System.Diagnostics.Stopwatch]::StartNew()
    . $CfScriptPath
    # Restaurar $Region y $Domain porque el bloque param() del script cargado por dot-source pisa las variables del ambito actual
    $Region = $DeployBoundRegion; $Domain = $DeployBoundDomain
    Write-Host "`n[0.1] Verificando acceso a Cloudflare API..." -ForegroundColor Yellow
    $CfZoneName = Test-CloudflareAccess
    $cfInitTimer.Stop()
    Write-Host " -> Acceso a Cloudflare verificado (Zona: $CfZoneName) en $($cfInitTimer.Elapsed.ToString('mm\:ss\.fff'))." -ForegroundColor Green
}

$RunnersPhaseDuration = $null
if ($Runners) {
    $RunnersScriptPath = Join-Path $ScriptsDir "github-runners.ps1"
    if (-not (Test-Path $RunnersScriptPath)) {
        throw "No se encontro el script de GitHub Runners en: $RunnersScriptPath"
    }
    $ghInitTimer = [System.Diagnostics.Stopwatch]::StartNew()
    . $RunnersScriptPath
    # Restaurar $Region y $Domain porque el bloque param() del script cargado por dot-source pisa las variables del ambito actual
    $Region = $DeployBoundRegion; $Domain = $DeployBoundDomain
    Write-Host "`n[0.2] Verificando acceso y permisos admin en GitHub CLI ('gh')..." -ForegroundColor Yellow
    [void](Test-GitHubRunnerAccess)
    $ghInitTimer.Stop()
    Write-Host " -> Acceso a GitHub y permisos admin verificados en $($ghInitTimer.Elapsed.ToString('mm\:ss\.fff'))." -ForegroundColor Green
}

$DbExportDuration  = $null
$DbSecretDuration  = $null
$DbRestoreDuration = $null
$FreshDumpPath     = ""
$SecretEnsured     = $false
if ($Database) {
    $DbScriptPath = Join-Path $ScriptsDir "database-restore.ps1"
    if (-not (Test-Path $DbScriptPath)) {
        throw "No se encontro el script de Base de Datos en: $DbScriptPath"
    }
    . $DbScriptPath
    # Restaurar $Region y $Domain porque el bloque param() del script cargado por dot-source pisa las variables del ambito actual
    $Region = $DeployBoundRegion; $Domain = $DeployBoundDomain
    Write-Host "`n[0.3] Verificando prerrequisitos de Base de Datos (PostgreSQL 18+, SSM Plugin, AWS CLI)..." -ForegroundColor Yellow
    $dbExportTimer = [System.Diagnostics.Stopwatch]::StartNew()
    if ($DryRun) {
        [void](Test-DatabasePrereqs -AwsRegion $Region)
        $dbExportTimer.Stop()
        $DbExportDuration = "00:00:00 (DRY_RUN)"
        Write-Host " -> [DryRun] Prerrequisitos verificados en $($dbExportTimer.Elapsed.ToString('mm\:ss\.fff')) (se omite Export-DevDatabaseDump)." -ForegroundColor Magenta
    } else {
        [void](Test-DatabasePrereqs -AwsRegion $Region -RequireDevUrl)
        $FreshDumpPath = Export-DevDatabaseDump
        $dbExportTimer.Stop()
        $DbExportDuration = $dbExportTimer.Elapsed.ToString("hh\:mm\:ss\.fff")
        Write-Host " -> Export fresco de desarrollo completado en $DbExportDuration." -ForegroundColor Green
    }
}

$PipelinesResult = $null
if ($Pipelines) {
    $PipelinesScriptPath = Join-Path $ScriptsDir "pipelines.ps1"
    if (-not (Test-Path $PipelinesScriptPath)) {
        throw "No se encontro el script de Pipelines en: $PipelinesScriptPath"
    }
    $pipeInitTimer = [System.Diagnostics.Stopwatch]::StartNew()
    . $PipelinesScriptPath
    # Restaurar $Region y $Domain porque el bloque param() del script cargado por dot-source pisa las variables del ambito actual
    $Region = $DeployBoundRegion; $Domain = $DeployBoundDomain
    Write-Host "`n[0.4] Verificando acceso a GitHub y disparador 'workflow_dispatch' en deploy.yml (main)..." -ForegroundColor Yellow
    [void](Test-PipelinesAccess)
    $pipeInitTimer.Stop()
    Write-Host " -> Workflows deploy.yml (main) verificados en $($pipeInitTimer.Elapsed.ToString('mm\:ss\.fff'))." -ForegroundColor Green
    if (-not $Runners) {
        Write-Host " -> [AVISO] Se activo -Pipelines sin -Runners: los self-hosted runners deben estar ya en linea en la EC2." -ForegroundColor Yellow
    }
}

$ExecutionSummary = @()

foreach ($stackDef in $StackDefinitions) {
    $isSelected = ($Stacks -contains $stackDef.Key) -or ($Stacks -contains $stackDef.StackName)
    if (-not $isSelected) {
        $ExecutionSummary += [PSCustomObject]@{
            Orden     = $ExecutionSummary.Count + 1
            Clave     = $stackDef.Key
            StackName = $stackDef.StackName
            Resultado = "SKIPPED"
        }
        continue
    }

    # Si se va a desplegar 'loadbalancer' y el template crea un certificado ACM, avisar sobre CNAME
    if ($stackDef.Key -eq "loadbalancer" -and -not (Test-TemplateDeclaresParameter -TemplatePath $stackDef.Template -ParameterName "CertificateArn")) {
        Write-Host " [i] Nota: loadbalancer.yaml gestiona MiCertificadoACM. Si el certificado aun no esta validado, CloudFormation esperara el CNAME en Cloudflare." -ForegroundColor Magenta
    }

    if ($stackDef.Key -eq "compute") {
        if ($Database -and -not $SecretEnsured) {
            if ($DryRun) {
                Write-Host " -> [DryRun] Se omite Ensure-DeploymentSecret antes de compute." -ForegroundColor Magenta
                $DbSecretDuration = "00:00:00 (DRY_RUN)"
            } else {
                $secTimer = [System.Diagnostics.Stopwatch]::StartNew()
                [void](Ensure-DeploymentSecret -AwsRegion $Region)
                $secTimer.Stop()
                $DbSecretDuration = $secTimer.Elapsed.ToString("hh\:mm\:ss\.fff")
            }
            $SecretEnsured = $true
        }
        Ensure-ComputeKeyPair -TemplatePath $stackDef.Template
    }

    if ($stackDef.Key -eq "loadbalancer" -and $Cloudflare -and -not $DryRun) {
        $lbWatcherTimer = [System.Diagnostics.Stopwatch]::StartNew()
        Write-Host " -> [Cloudflare] Iniciando job en segundo plano Start-AcmValidationWatcher..." -ForegroundColor Cyan
        $acmJob = Start-Job -ScriptBlock {
            param($ScriptPath, $Stack, $Logical, $Reg)
            . $ScriptPath
            Start-AcmValidationWatcher -StackName $Stack -LogicalId $Logical -Region $Reg
        } -ArgumentList $CfScriptPath, $stackDef.StackName, "MiCertificadoACM", $Region

        try {
            $result = Deploy-CloudFormationStack -Key $stackDef.Key -StackName $stackDef.StackName -TemplatePath $stackDef.Template
        } finally {
            if ($null -ne $acmJob) {
                Receive-Job -Job $acmJob -ErrorAction Continue | Out-Host
                Stop-Job -Job $acmJob -ErrorAction SilentlyContinue
                Remove-Job -Job $acmJob -Force -ErrorAction SilentlyContinue
            }
            $lbWatcherTimer.Stop()
            Write-Host " -> [Cloudflare] Fase loadbalancer + ACM Watcher finalizada en $($lbWatcherTimer.Elapsed.ToString('hh\:mm\:ss'))." -ForegroundColor Cyan
        }

        $rootAliasTimer = [System.Diagnostics.Stopwatch]::StartNew()
        $lbDns = Get-StackOutput -StackName $stackDef.StackName -OutputKey "ALBDNSName"
        if ([string]::IsNullOrWhiteSpace($lbDns)) {
            throw "No se pudo obtener el output 'ALBDNSName' del stack '$($stackDef.StackName)'."
        }
        [void](Set-CloudflareRootAlias -Target $lbDns)
        $rootAliasTimer.Stop()
        Write-Host " -> [Cloudflare] Alias raiz configurado hacia '$lbDns' en $($rootAliasTimer.Elapsed.ToString('mm\:ss\.fff'))." -ForegroundColor Green
    } else {
        $result = Deploy-CloudFormationStack -Key $stackDef.Key -StackName $stackDef.StackName -TemplatePath $stackDef.Template
    }

    # Acciones posteriores al stack de storage (o antes de compute): asegurar artefactos en S3
    if ($stackDef.Key -eq "storage") {
        Publish-BootstrapArtifacts -BucketName $BucketName
    }

    # Accion justo despues del stack database y antes de compute con -Database: crear/actualizar secreto en Secrets Manager
    if ($stackDef.Key -eq "database" -and $Database -and -not $SecretEnsured) {
        if ($DryRun) {
            Write-Host " -> [DryRun] Se omite Ensure-DeploymentSecret tras database." -ForegroundColor Magenta
            $DbSecretDuration = "00:00:00 (DRY_RUN)"
        } else {
            $secTimer = [System.Diagnostics.Stopwatch]::StartNew()
            [void](Ensure-DeploymentSecret -AwsRegion $Region)
            $secTimer.Stop()
            $DbSecretDuration = $secTimer.Elapsed.ToString("hh\:mm\:ss\.fff")
        }
        $SecretEnsured = $true
    }

    # Si el usuario filtro solo 'compute' sin 'storage', asegurar igualmente que los artefactos esten en S3 antes de compute
    if ($stackDef.Key -eq "compute" -and -not (($Stacks -contains "storage") -or ($Stacks -contains "storage-generacion-dorada"))) {
        Publish-BootstrapArtifacts -BucketName $BucketName
    }

    # Accion posterior a compute: registrar la instancia EC2 en el Target Group del ALB (Puerto 80)
    if ($stackDef.Key -eq "compute" -and -not $DryRun) {
        $tgArn  = Get-StackOutput -StackName "balanceador-generacion-dorada" -OutputKey "AppTargetGroupArn"
        $instId = Get-StackOutput -StackName "computo-generacion-dorada" -OutputKey "InstanceId"
        if ($tgArn -and $instId) {
            aws elbv2 register-targets --target-group-arn $tgArn --targets "Id=$instId,Port=80" --region $Region
            if ($LASTEXITCODE -ne 0) {
                throw "Fallo el registro de la instancia '$instId' en el Target Group '$tgArn'."
            }
            Write-Host " -> Instancia EC2 ($instId) registrada en el Target Group (Puerto 80)." -ForegroundColor Green
        }
    }

    # Accion posterior a compute con -Database: abrir tunel SSM y restaurar dump en la RDS nueva
    if ($stackDef.Key -eq "compute" -and $Database) {
        if ($DryRun) {
            Write-Host " -> [DryRun] Se omite Invoke-DatabaseBootstrap (tunel SSM y pg_restore)." -ForegroundColor Magenta
            $DbRestoreDuration = "00:00:00 (DRY_RUN)"
        } else {
            $dbRestTimer = [System.Diagnostics.Stopwatch]::StartNew()
            $dbInstId = Get-StackOutput -StackName $stackDef.StackName -OutputKey "InstanceId"
            if ([string]::IsNullOrWhiteSpace($dbInstId)) {
                throw "No se pudo obtener el output 'InstanceId' del stack '$($stackDef.StackName)' para abrir el tunel SSM."
            }
            [void](Invoke-DatabaseBootstrap -TargetInstanceId $dbInstId -TargetDumpPath $FreshDumpPath -AwsRegion $Region)
            $dbRestTimer.Stop()
            $DbRestoreDuration = $dbRestTimer.Elapsed.ToString("hh\:mm\:ss\.fff")
            Write-Host " -> [Database] Fase Invoke-DatabaseBootstrap completada en $DbRestoreDuration." -ForegroundColor Green
        }
    }

    # Accion posterior a compute con -Runners: registrar los 2 Self-Hosted Runners de GitHub Actions via SSM
    if ($stackDef.Key -eq "compute" -and $Runners) {
        if ($DryRun) {
            Write-Host " -> [DryRun] Se omite el registro de GitHub Actions Runners en la EC2 (acceso ya validado)." -ForegroundColor Magenta
            $RunnersPhaseDuration = "00:00:00 (DRY_RUN)"
        } else {
            $runnersPhaseTimer = [System.Diagnostics.Stopwatch]::StartNew()
            $runnerInstId = Get-StackOutput -StackName $stackDef.StackName -OutputKey "InstanceId"
            if ([string]::IsNullOrWhiteSpace($runnerInstId)) {
                throw "No se pudo obtener el output 'InstanceId' del stack '$($stackDef.StackName)' para registrar los runners."
            }
            [void](Register-AllRunners -TargetInstanceId $runnerInstId -AwsRegion $Region)
            $runnersPhaseTimer.Stop()
            $RunnersPhaseDuration = $runnersPhaseTimer.Elapsed.ToString("hh\:mm\:ss\.fff")
            Write-Host " -> [Runners] Fase completa de registro de runners finalizada en $RunnersPhaseDuration." -ForegroundColor Green
        }
    }

    $ExecutionSummary += [PSCustomObject]@{
        Orden     = $ExecutionSummary.Count + 1
        Clave     = $stackDef.Key
        StackName = $stackDef.StackName
        Resultado = $result
    }
}

# Accion final post-stacks con -Pipelines: disparar workflows deploy.yml (backend y frontend) y ejecutar Smoke Test HTTPS
if ($Pipelines) {
    $effectiveDomain = if (-not [string]::IsNullOrWhiteSpace($Domain)) {
        $Domain.Trim()
    } elseif ($Cloudflare -and (-not [string]::IsNullOrWhiteSpace($CfZoneName))) {
        $CfZoneName.Trim()
    } else {
        ""
    }

    Write-Host "`n[pipelines] Iniciando fase de despliegue de aplicaciones y Smoke Test..." -ForegroundColor Yellow
    if ($DryRun) {
        Write-Host " -> [DryRun] Se omite Invoke-AllPipelines (workflows deploy.yml ya validados; Dominio efectivo: '$(if ($effectiveDomain) { $effectiveDomain } else { '<ninguno>' })')." -ForegroundColor Magenta
        $PipelinesResult = [PSCustomObject]@{
            BackendDuration  = "00:00:00 (DRY_RUN)"
            FrontendDuration = "00:00:00 (DRY_RUN)"
            SmokeDuration    = "00:00:00 (DRY_RUN)"
            TotalDuration    = "00:00:00 (DRY_RUN)"
        }
    } else {
        $PipelinesResult = Invoke-AllPipelines -TargetDomain $effectiveDomain
    }
}

# =====================================================================
# 4. RESUMEN FINAL DE ESTADO DE STACKS
# =====================================================================
Write-Host "`n=================================================================" -ForegroundColor Cyan
Write-Host " RESUMEN FINAL DE DESPLIEGUE                                     " -ForegroundColor Cyan
Write-Host "=================================================================" -ForegroundColor Cyan

$FinalTable = foreach ($row in $ExecutionSummary) {
    $PrevEA = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    $awsStatus = aws cloudformation describe-stacks --stack-name $row.StackName --query "Stacks[0].StackStatus" --output text --region $Region 2>$null
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($awsStatus)) {
        $awsStatus = "NOT_CREATED"
    }
    $ErrorActionPreference = $PrevEA

    [PSCustomObject]@{
        Clave       = $row.Clave
        StackName   = $row.StackName
        AccionLocal = $row.Resultado
        EstadoAWS   = $awsStatus
    }
}

$FinalTable | Format-Table -AutoSize | Out-Host

if ($null -ne $DbExportDuration) {
    Write-Host " Fase DB Export      : $DbExportDuration" -ForegroundColor Green
}
if ($null -ne $DbSecretDuration) {
    Write-Host " Fase DB Secret      : $DbSecretDuration" -ForegroundColor Green
}
if ($null -ne $DbRestoreDuration) {
    Write-Host " Fase DB Restore     : $DbRestoreDuration" -ForegroundColor Green
}
if ($null -ne $RunnersPhaseDuration) {
    Write-Host " Fase GitHub Runners : $RunnersPhaseDuration" -ForegroundColor Green
}
if ($null -ne $PipelinesResult) {
    Write-Host " Pipeline Backend    : $($PipelinesResult.BackendDuration)" -ForegroundColor Green
    Write-Host " Pipeline Frontend   : $($PipelinesResult.FrontendDuration)" -ForegroundColor Green
    Write-Host " Smoke Test HTTPS    : $($PipelinesResult.SmokeDuration)" -ForegroundColor Green
    Write-Host " Fase Pipelines Total: $($PipelinesResult.TotalDuration)" -ForegroundColor Green
}

$AlbDns = Get-StackOutput -StackName "balanceador-generacion-dorada" -OutputKey "ALBDNSName"
if ($AlbDns) {
    Write-Host " DNS del ALB : $AlbDns" -ForegroundColor Green
    Write-Host " URL HTTPS   : https://colegio-generaciondorada.com" -ForegroundColor Green
}
Write-Host "=================================================================" -ForegroundColor Cyan
