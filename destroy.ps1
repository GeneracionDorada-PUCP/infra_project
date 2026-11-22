<#
.SYNOPSIS
    Script de destruccion controlada (Teardown) de la infraestructura de "La Generacion Dorada".

.DESCRIPTION
    Elimina UNICAMENTE los stacks del proyecto en orden inverso estricto de dependencias:
    1. observabilidad-generacion-dorada
    2. computo-generacion-dorada
    3. balanceador-generacion-dorada
    4. base-datos-generacion-dorada
    5. storage-generacion-dorada (vaciando previamente todas las versiones y delete markers del bucket S3)
    6. seguridad-nat-generacion-dorada
    7. red-generacion-dorada

    Nunca toca otros stacks existentes en la cuenta (ej. stack base de AWS Academy c231142a...).

.PARAMETER Region
    Region de AWS (Default: us-east-1).

.PARAMETER Stacks
    Lista opcional de stacks a eliminar (por clave corta o nombre completo). Deben pertenecer a los 7 permitidos.

.PARAMETER DeleteKeyPair
    Si se especifica, elimina tambien el Key Pair 'llave-generacion-dorada' en EC2.

.PARAMETER DeleteSecret
    Si se especifica, elimina tambien el secreto 'produccion/generacion-dorada-env' con --force-delete-without-recovery.

.PARAMETER DeleteSnapshots
    Si se especifica, elimina los snapshots manuales/finales de RDS cuyo DBInstanceIdentifier sea 'db-generaciondorada-01'.

.PARAMETER Cloudflare
    Si se especifica, elimina en Cloudflare el CNAME raiz (apex) y el CNAME de validacion ACM solo si coinciden con el ALB y el certificado ACM de esta cuenta.

.PARAMETER Runners
    Si se especifica, elimina en GitHub Actions unicamente los runners 'ec2-backend-<AccountId>' y 'ec2-frontend-<AccountId>' de esta cuenta antes de destruir los stacks.
#>

param(
    [string]$Region = "us-east-1",
    [string[]]$Stacks = @(
        "observabilidad-generacion-dorada",
        "computo-generacion-dorada",
        "balanceador-generacion-dorada",
        "base-datos-generacion-dorada",
        "storage-generacion-dorada",
        "seguridad-nat-generacion-dorada",
        "red-generacion-dorada"
    ),
    [switch]$DeleteKeyPair,
    [switch]$DeleteSecret,
    [switch]$DeleteSnapshots,
    [switch]$Cloudflare,
    [switch]$Runners
)

$ErrorActionPreference = "Stop"

# Lista blanca estricta en orden inverso de dependencias
$AllowedStacks = @(
    @{ Key = "observability"; StackName = "observabilidad-generacion-dorada" }
    @{ Key = "compute";       StackName = "computo-generacion-dorada" }
    @{ Key = "loadbalancer";  StackName = "balanceador-generacion-dorada" }
    @{ Key = "database";      StackName = "base-datos-generacion-dorada" }
    @{ Key = "storage";       StackName = "storage-generacion-dorada" }
    @{ Key = "security-nat";  StackName = "seguridad-nat-generacion-dorada" }
    @{ Key = "network";       StackName = "red-generacion-dorada" }
)

# Validar que cualquier valor pasado en -Stacks pertenezca exclusivamente a los 7 stacks permitidos
$ValidTokens = ($AllowedStacks | ForEach-Object { $_.Key; $_.StackName })
foreach ($req in $Stacks) {
    if ($ValidTokens -notcontains $req) {
        throw "Operacion bloqueada: '$req' no pertenece a la lista blanca de stacks del proyecto."
    }
}

Write-Host "=================================================================" -ForegroundColor Red
Write-Host " DESTRUCCION CONTROLADA DE INFRAESTRUCTURA - LA GENERACION DORADA" -ForegroundColor Red
Write-Host "=================================================================" -ForegroundColor Red

# ---------------------------------------------------------------------
# 1. OBTENER ACCOUNT ID Y LISTAR STACKS REALES EN LA CUENTA
# ---------------------------------------------------------------------
Write-Host "`n[1] Verificando cuenta de AWS y stacks existentes..." -ForegroundColor Yellow
$AccountId = (aws sts get-caller-identity --query "Account" --output text --region $Region)
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($AccountId)) {
    throw "No se pudo autenticar con AWS CLI. Verifica tus credenciales activas de AWS Academy."
}
$BucketName = "infra-generacion-dorada-$AccountId"

$ActiveStacksJson = aws cloudformation list-stacks `
    --query "StackSummaries[?StackStatus!='DELETE_COMPLETE'].{StackName:StackName,StackStatus:StackStatus}" `
    --region $Region `
    --output json
if ($LASTEXITCODE -ne 0) {
    throw "Fallo al consultar list-stacks en CloudFormation."
}

$ActiveStacks = $ActiveStacksJson | ConvertFrom-Json
$ActiveStackMap = @{}
foreach ($s in $ActiveStacks) {
    $ActiveStackMap[$s.StackName] = $s.StackStatus
}

# Determinar cuales de los stacks solicitados existen actualmente en AWS
$TargetStacks = foreach ($def in $AllowedStacks) {
    $isSelected = ($Stacks -contains $def.Key) -or ($Stacks -contains $def.StackName)
    if ($isSelected) {
        [PSCustomObject]@{
            Key       = $def.Key
            StackName = $def.StackName
            Exists    = $ActiveStackMap.ContainsKey($def.StackName)
            Status    = if ($ActiveStackMap.ContainsKey($def.StackName)) { $ActiveStackMap[$def.StackName] } else { "NOT_FOUND" }
        }
    }
}

Write-Host " -> Cuenta AWS : $AccountId (Region: $Region)" -ForegroundColor Cyan
Write-Host " -> Plan de eliminacion (orden estricto):" -ForegroundColor Cyan
$TargetStacks | Format-Table Key, StackName, Exists, Status -AutoSize | Out-Host

if ($DeleteKeyPair) {
    Write-Host " -> [OPCIONAL ACTIVO] Se eliminara el Key Pair EC2: llave-generacion-dorada" -ForegroundColor Magenta
}
if ($DeleteSecret) {
    Write-Host " -> [OPCIONAL ACTIVO] Se eliminara permanentemente el secreto: produccion/generacion-dorada-env" -ForegroundColor Magenta
}
if ($DeleteSnapshots) {
    Write-Host " -> [OPCIONAL ACTIVO] Se eliminaran los snapshots manuales de RDS de: db-generaciondorada-01" -ForegroundColor Magenta
}
if ($Cloudflare) {
    Write-Host " -> [OPCIONAL ACTIVO] Se limpiaran en Cloudflare el CNAME apex y el CNAME de validacion ACM de esta cuenta" -ForegroundColor Magenta
}
if ($Runners) {
    Write-Host " -> [OPCIONAL ACTIVO] Se eliminaran en GitHub Actions los runners: ec2-backend-$AccountId y ec2-frontend-$AccountId" -ForegroundColor Magenta
}

# ---------------------------------------------------------------------
# 2. CONFIRMACION ESCRIBIENDO EL ACCOUNT ID
# ---------------------------------------------------------------------
$Confirmation = Read-Host "Para confirmar el borrado, escribe el AccountId de AWS ($AccountId)"
if ($Confirmation -ne $AccountId) {
    Write-Host "Confirmacion cancelada (el valor ingresado no coincide con $AccountId). No se borro ningun recurso." -ForegroundColor Yellow
    exit 0
}

# ---------------------------------------------------------------------
# 2.5. VALIDACION PREVIA Y LIMPIEZA DE RECURSOS EXTERNOS (-Cloudflare / -Runners)
# ---------------------------------------------------------------------
$DestroyBoundRegion = $Region
$ScriptsDir = Join-Path $PSScriptRoot "scripts"
$CfZoneName = $null

if ($Cloudflare) {
    $CfScriptPath = Join-Path $ScriptsDir "cloudflare-dns.ps1"
    if (-not (Test-Path -LiteralPath $CfScriptPath)) {
        throw "No se encontro el modulo de Cloudflare en '$CfScriptPath'."
    }
    . $CfScriptPath
    $Region = $DestroyBoundRegion

    Write-Host "`n[Cloudflare] Verificando acceso a Cloudflare API antes de iniciar el borrado..." -ForegroundColor Yellow
    $CfZoneName = Test-CloudflareAccess
    Write-Host " -> [Cloudflare] Acceso verificado correctamente (Zona: $CfZoneName)." -ForegroundColor Green

    if ($TargetStacks.StackName -notcontains "balanceador-generacion-dorada") {
        Write-Host " -> [Cloudflare] [AVISO] El stack 'balanceador-generacion-dorada' no fue incluido en -Stacks; se omitira la limpieza de registros DNS." -ForegroundColor Yellow
    }
}

if ($Runners) {
    $RunnersScriptPath = Join-Path $ScriptsDir "github-runners.ps1"
    if (-not (Test-Path -LiteralPath $RunnersScriptPath)) {
        throw "No se encontro el modulo de GitHub Runners en '$RunnersScriptPath'."
    }
    . $RunnersScriptPath
    $Region = $DestroyBoundRegion

    Write-Host "`n[Runners] Verificando acceso y permisos admin en GitHub antes de iniciar el borrado..." -ForegroundColor Yellow
    [void](Test-GitHubRunnerAccess)
    Write-Host " -> [Runners] Acceso a GitHub verificado. Eliminando runners de la cuenta $AccountId antes de borrar stacks..." -ForegroundColor Cyan
    Remove-GitHubRunners -AwsRegion $Region
}

# ---------------------------------------------------------------------
# 3. FUNCION PARA VACIAR BUCKET S3 CON VERSIONADO
# ---------------------------------------------------------------------
function Clear-VersionedS3Bucket {
    param([string]$TargetBucket)

    $PrevEA = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    aws s3api head-bucket --bucket $TargetBucket --region $Region >$null 2>&1
    $bucketExists = ($LASTEXITCODE -eq 0)
    $ErrorActionPreference = $PrevEA

    if (-not $bucketExists) {
        Write-Host " -> El bucket '$TargetBucket' no existe o ya fue eliminado." -ForegroundColor Gray
        return
    }

    Write-Host " -> Vaciando objetos, versiones y delete markers del bucket '$TargetBucket'..." -ForegroundColor Cyan
    while ($true) {
        $versionsRaw = aws s3api list-object-versions `
            --bucket $TargetBucket `
            --region $Region `
            --output json
        if ($LASTEXITCODE -ne 0) {
            throw "Fallo al listar versiones de objetos en el bucket '$TargetBucket'."
        }

        if ([string]::IsNullOrWhiteSpace($versionsRaw)) {
            break
        }

        $versionsData = $versionsRaw | ConvertFrom-Json
        $itemsToDelete = @()

        if ($versionsData.Versions) {
            foreach ($v in $versionsData.Versions) {
                $itemsToDelete += @{ Key = $v.Key; VersionId = $v.VersionId }
            }
        }
        if ($versionsData.DeleteMarkers) {
            foreach ($dm in $versionsData.DeleteMarkers) {
                $itemsToDelete += @{ Key = $dm.Key; VersionId = $dm.VersionId }
            }
        }

        if ($itemsToDelete.Count -eq 0) {
            break
        }

        foreach ($obj in $itemsToDelete) {
            aws s3api delete-object `
                --bucket $TargetBucket `
                --key $obj.Key `
                --version-id $obj.VersionId `
                --region $Region >$null
            if ($LASTEXITCODE -ne 0) {
                throw "Fallo al eliminar $($obj.Key) (VersionId: $($obj.VersionId)) del bucket '$TargetBucket'."
            }
        }
        Write-Host "    Eliminados $($itemsToDelete.Count) objetos/versiones..." -ForegroundColor Gray
    }
    Write-Host " -> Bucket '$TargetBucket' vaciado por completo." -ForegroundColor Green
}

function Show-FailedStackEvents {
    param([string]$StackName)
    Write-Host "`n[ERROR] El stack '$StackName' fallo al eliminarse. Eventos con fallo:" -ForegroundColor Red
    $eventsRaw = aws cloudformation describe-stack-events `
        --stack-name $StackName `
        --query "StackEvents[?ResourceStatus=='DELETE_FAILED'].{Time:Timestamp,Resource:LogicalResourceId,Type:ResourceType,Reason:ResourceStatusReason}" `
        --region $Region `
        --output json
    if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($eventsRaw)) {
        ($eventsRaw | ConvertFrom-Json) | Format-Table Time, Resource, Type, Reason -Wrap -AutoSize | Out-Host
    }
}

# ---------------------------------------------------------------------
# 4. ELIMINACION SECUENCIAL DE STACKS CON MEDICION DE TIEMPO
# ---------------------------------------------------------------------
$TotalTimer = [System.Diagnostics.Stopwatch]::StartNew()
$Results = @()

foreach ($stackItem in $TargetStacks) {
    $stackName = $stackItem.StackName

    if (-not $stackItem.Exists) {
        Write-Host "`n[$($stackItem.Key)] El stack '$stackName' no existe en la cuenta. Omitiendo..." -ForegroundColor Gray
        if ($stackName -eq "balanceador-generacion-dorada" -and $Cloudflare) {
            Write-Host " -> [Cloudflare] [AVISO] El stack 'balanceador-generacion-dorada' no existe; no se pueden verificar los registros de esta cuenta y se omite la limpieza en Cloudflare." -ForegroundColor Yellow
        }
        $Results += [PSCustomObject]@{
            StackName = $stackName
            Resultado = "SKIPPED (NOT_FOUND)"
            Duracion  = "00:00:00"
        }
        continue
    }

    $StackTimer = [System.Diagnostics.Stopwatch]::StartNew()
    Write-Host "`n[$($stackItem.Key)] Eliminando stack '$stackName'..." -ForegroundColor Yellow

    # Antes de borrar balanceador-generacion-dorada con -Cloudflare, capturar su ALBDNSName y el CNAME de validacion ACM
    $cfAlbDnsName    = $null
    $cfAcmCnameName  = $null
    $cfAcmCnameValue = $null
    if ($stackName -eq "balanceador-generacion-dorada" -and $Cloudflare) {
        Write-Host " -> [Cloudflare] Leyendo ALBDNSName y certificado MiCertificadoACM de '$stackName' antes de eliminarlo..." -ForegroundColor Cyan
        $PrevEA = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        $albDnsRaw = aws cloudformation describe-stacks `
            --stack-name $stackName `
            --query "Stacks[0].Outputs[?OutputKey=='ALBDNSName'].OutputValue" `
            --output text `
            --region $Region 2>$null
        $albExit = $LASTEXITCODE
        $ErrorActionPreference = $PrevEA

        if ($albExit -eq 0 -and -not [string]::IsNullOrWhiteSpace($albDnsRaw) -and $albDnsRaw.Trim() -ne "None") {
            $cfAlbDnsName = $albDnsRaw.Trim()
            Write-Host " -> [Cloudflare] DNS del ALB de esta cuenta: $cfAlbDnsName" -ForegroundColor Cyan
        } else {
            Write-Host " -> [Cloudflare] [AVISO] No se pudo obtener el output 'ALBDNSName' de '$stackName'." -ForegroundColor Yellow
        }

        $PrevEA = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        $certPhysRaw = aws cloudformation describe-stack-resources `
            --stack-name $stackName `
            --logical-resource-id "MiCertificadoACM" `
            --query "StackResources[0].PhysicalResourceId" `
            --output text `
            --region $Region 2>$null
        $certPhysExit = $LASTEXITCODE
        $ErrorActionPreference = $PrevEA

        if ($certPhysExit -eq 0 -and -not [string]::IsNullOrWhiteSpace($certPhysRaw) -and $certPhysRaw.Trim() -ne "None" -and $certPhysRaw.Trim() -like "arn:aws:acm:*") {
            $certArn = $certPhysRaw.Trim()
            $PrevEA = $ErrorActionPreference
            $ErrorActionPreference = "Continue"
            $certJsonRaw = aws acm describe-certificate `
                --certificate-arn $certArn `
                --region $Region `
                --output json 2>$null
            $acmExit = $LASTEXITCODE
            $ErrorActionPreference = $PrevEA

            if ($acmExit -eq 0 -and -not [string]::IsNullOrWhiteSpace($certJsonRaw)) {
                $certObj = $certJsonRaw | ConvertFrom-Json
                if ($certObj.Certificate -and $certObj.Certificate.DomainValidationOptions -and $certObj.Certificate.DomainValidationOptions.Count -gt 0) {
                    $rr = $certObj.Certificate.DomainValidationOptions[0].ResourceRecord
                    if ($null -ne $rr -and -not [string]::IsNullOrWhiteSpace($rr.Name) -and -not [string]::IsNullOrWhiteSpace($rr.Value)) {
                        $cfAcmCnameName  = $rr.Name.Trim()
                        $cfAcmCnameValue = $rr.Value.Trim()
                        Write-Host " -> [Cloudflare] CNAME de validacion ACM de esta cuenta: $cfAcmCnameName -> $cfAcmCnameValue" -ForegroundColor Cyan
                    }
                }
            }
        }

        if ([string]::IsNullOrWhiteSpace($cfAcmCnameName) -or [string]::IsNullOrWhiteSpace($cfAcmCnameValue)) {
            Write-Host " -> [Cloudflare] [AVISO] No se pudo obtener el ResourceRecord CNAME de validacion ACM para 'MiCertificadoACM'." -ForegroundColor Yellow
        }
    }

    # Antes de borrar storage-generacion-dorada, vaciar el bucket S3 (incluidas versiones).
    # Nota: Vaciar y eliminar este bucket tambien borra el ZIP de NSSM y el ZIP de Apache
    # (ademas de setup-server.ps1); deploy.ps1 los vuelve a subir automaticamente.
    if ($stackName -eq "storage-generacion-dorada") {
        Clear-VersionedS3Bucket -TargetBucket $BucketName
    }

    aws cloudformation delete-stack --stack-name $stackName --region $Region
    if ($LASTEXITCODE -ne 0) {
        throw "Fallo la solicitud delete-stack para '$stackName'."
    }

    Write-Host " -> Esperando stack-delete-complete para '$stackName'..." -ForegroundColor Cyan
    $PrevEA = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    aws cloudformation wait stack-delete-complete --stack-name $stackName --region $Region
    $waitExitCode = $LASTEXITCODE
    $ErrorActionPreference = $PrevEA

    $StackTimer.Stop()
    $elapsedStr = $StackTimer.Elapsed.ToString("hh\:mm\:ss")

    if ($waitExitCode -ne 0) {
        Show-FailedStackEvents -StackName $stackName
        throw "DETENIDO: La eliminacion del stack '$stackName' fallo tras $elapsedStr (posible estado DELETE_FAILED)."
    }

    Write-Host " -> Stack '$stackName' eliminado en $elapsedStr." -ForegroundColor Green

    if ($stackName -eq "balanceador-generacion-dorada" -and $Cloudflare) {
        Write-Host " -> [Cloudflare] Verificando y limpiando registros DNS de esta cuenta en la zona '$CfZoneName'..." -ForegroundColor Cyan
        if (-not [string]::IsNullOrWhiteSpace($cfAlbDnsName)) {
            [void](Remove-CloudflareCname -Name $CfZoneName -ExpectedTarget $cfAlbDnsName)
        } else {
            Write-Host " -> [Cloudflare] [AVISO] Se omite revision del apex '$CfZoneName' porque no se disponia de ALBDNSName." -ForegroundColor Yellow
        }

        if (-not [string]::IsNullOrWhiteSpace($cfAcmCnameName) -and -not [string]::IsNullOrWhiteSpace($cfAcmCnameValue)) {
            [void](Remove-CloudflareCname -Name $cfAcmCnameName -ExpectedTarget $cfAcmCnameValue)
        } else {
            Write-Host " -> [Cloudflare] [AVISO] Se omite revision del CNAME de validacion ACM porque no se disponia del ResourceRecord." -ForegroundColor Yellow
        }
    }

    if ($stackName -eq "base-datos-generacion-dorada" -and $DeleteSnapshots) {
        Write-Host " -> Buscando snapshots manuales de RDS para 'db-generaciondorada-01'..." -ForegroundColor Cyan
        $snapsRaw = aws rds describe-db-snapshots `
            --snapshot-type manual `
            --db-instance-identifier "db-generaciondorada-01" `
            --query "DBSnapshots[?DBInstanceIdentifier=='db-generaciondorada-01'].DBSnapshotIdentifier" `
            --region $Region `
            --output json
        if ($LASTEXITCODE -ne 0) {
            throw "Fallo al consultar los snapshots manuales de RDS para 'db-generaciondorada-01'."
        }

        $snapIds = if (-not [string]::IsNullOrWhiteSpace($snapsRaw)) { $snapsRaw | ConvertFrom-Json } else { @() }
        if ($snapIds -and $snapIds.Count -gt 0) {
            foreach ($snapId in $snapIds) {
                Write-Host "    Eliminando snapshot RDS: $snapId ..." -ForegroundColor Yellow
                aws rds delete-db-snapshot --db-snapshot-identifier $snapId --region $Region >$null
                if ($LASTEXITCODE -ne 0) {
                    throw "Fallo al eliminar el snapshot RDS '$snapId'."
                }
                Write-Host " -> Snapshot RDS eliminado: $snapId" -ForegroundColor Green
            }
        } else {
            Write-Host " -> No se encontraron snapshots manuales para 'db-generaciondorada-01'." -ForegroundColor Gray
        }
    }

    $Results += [PSCustomObject]@{
        StackName = $stackName
        Resultado = "DELETED"
        Duracion  = $elapsedStr
    }
}

# ---------------------------------------------------------------------
# 5. ELIMINACION OPCIONAL DE KEY PAIR Y SECRETO
# ---------------------------------------------------------------------
if ($DeleteKeyPair) {
    Write-Host "`n[KeyPair] Eliminando Key Pair 'llave-generacion-dorada' en EC2..." -ForegroundColor Yellow
    aws ec2 delete-key-pair --key-name "llave-generacion-dorada" --region $Region
    if ($LASTEXITCODE -ne 0) {
        throw "Fallo la eliminacion del Key Pair 'llave-generacion-dorada'."
    }
    Write-Host " -> Key Pair 'llave-generacion-dorada' eliminado de AWS." -ForegroundColor Green
}

if ($DeleteSecret) {
    Write-Host "`n[SecretsManager] Eliminando secreto 'produccion/generacion-dorada-env' (--force-delete-without-recovery)..." -ForegroundColor Yellow
    $PrevEA = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    aws secretsmanager delete-secret `
        --secret-id "produccion/generacion-dorada-env" `
        --force-delete-without-recovery `
        --region $Region >$null 2>&1
    $secCode = $LASTEXITCODE
    $ErrorActionPreference = $PrevEA

    if ($secCode -eq 0) {
        Write-Host " -> Secreto 'produccion/generacion-dorada-env' eliminado permanentemente." -ForegroundColor Green
    } else {
        Write-Host " -> El secreto 'produccion/generacion-dorada-env' no existia o ya estaba eliminado." -ForegroundColor Gray
    }
}

$TotalTimer.Stop()
$totalElapsedStr = $TotalTimer.Elapsed.ToString("hh\:mm\:ss")

# ---------------------------------------------------------------------
# 6. RESUMEN DE TIEMPOS Y STACKS RESTANTES EN LA CUENTA
# ---------------------------------------------------------------------
Write-Host "`n=================================================================" -ForegroundColor Cyan
Write-Host " RESUMEN DE DESTRUCCION (Tiempo Total: $totalElapsedStr)" -ForegroundColor Cyan
Write-Host "=================================================================" -ForegroundColor Cyan
$Results | Format-Table -AutoSize | Out-Host

Write-Host "Stacks activos que permanecen en la cuenta ($AccountId):" -ForegroundColor Cyan
$RemainingRaw = aws cloudformation list-stacks `
    --query "StackSummaries[?StackStatus!='DELETE_COMPLETE'].{StackName:StackName,Status:StackStatus}" `
    --region $Region `
    --output json
if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($RemainingRaw)) {
    ($RemainingRaw | ConvertFrom-Json) | Format-Table StackName, Status -AutoSize | Out-Host
}
Write-Host "=================================================================" -ForegroundColor Cyan
