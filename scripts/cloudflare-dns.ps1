<#
.SYNOPSIS
    Utilidades de automatizacion DNS en Cloudflare y validacion ACM para "La Generacion Dorada".

.DESCRIPTION
    Puede cargarse mediante dot-sourcing (. .\scripts\cloudflare-dns.ps1) sin ejecutar logica suelta,
    o invocarse directamente pasando el parametro -Action (TestAccess | UpsertCname | UpsertRoot | RemoveCname).

    Requiere las variables de entorno:
    - CLOUDFLARE_API_TOKEN
    - CLOUDFLARE_ZONE_ID
#>

param(
    [ValidateSet("", "TestAccess", "UpsertCname", "UpsertRoot", "RemoveCname")]
    [string]$Action = "",
    [string]$Name = "",
    [string]$Target = "",
    [string]$StackName = "balanceador-generacion-dorada",
    [string]$LogicalId = "MiCertificadoACM",
    [string]$Region = "us-east-1"
)

function Invoke-CloudflareApi {
    param(
        [Parameter(Mandatory = $true)][string]$Method,
        [Parameter(Mandatory = $true)][string]$Endpoint,
        [object]$Body = $null
    )

    if ([string]::IsNullOrWhiteSpace($env:CLOUDFLARE_API_TOKEN) -or [string]::IsNullOrWhiteSpace($env:CLOUDFLARE_ZONE_ID)) {
        throw "Faltan variables de entorno requeridas: CLOUDFLARE_API_TOKEN y/o CLOUDFLARE_ZONE_ID."
    }

    $uri = "https://api.cloudflare.com/client/v4$Endpoint"
    $headers = @{
        "Authorization" = "Bearer $($env:CLOUDFLARE_API_TOKEN)"
        "Content-Type"  = "application/json"
    }

    $reqParams = @{
        Method      = $Method
        Uri         = $uri
        Headers     = $headers
        ErrorAction = "Stop"
    }

    if ($null -ne $Body) {
        $reqParams["Body"] = ($Body | ConvertTo-Json -Depth 5 -Compress)
    }

    try {
        $response = Invoke-RestMethod @reqParams
    } catch {
        $errBody = $_.ErrorDetails.Message
        if (-not [string]::IsNullOrWhiteSpace($errBody)) {
            $parsedErr = $null
            try { $parsedErr = $errBody | ConvertFrom-Json } catch {}
            if ($null -ne $parsedErr -and $parsedErr.errors) {
                $cfErrors = ($parsedErr.errors | ForEach-Object { "[$($_.code)] $($_.message)" }) -join "; "
                throw "Error de Cloudflare API ($Method $Endpoint): $cfErrors"
            }
        }
        throw "Fallo la peticion a Cloudflare API ($Method $Endpoint): $($_.Exception.Message)"
    }

    if (-not $response.success) {
        $cfErrors = if ($response.errors) {
            ($response.errors | ForEach-Object { "[$($_.code)] $($_.message)" }) -join "; "
        } else {
            "Respuesta con success=false sin detalle de error."
        }
        throw "Fallo en Cloudflare API ($Method $Endpoint): $cfErrors"
    }

    return $response
}

function Test-CloudflareAccess {
    if ([string]::IsNullOrWhiteSpace($env:CLOUDFLARE_API_TOKEN)) {
        throw "Falta la variable de entorno CLOUDFLARE_API_TOKEN."
    }
    if ([string]::IsNullOrWhiteSpace($env:CLOUDFLARE_ZONE_ID)) {
        throw "Falta la variable de entorno CLOUDFLARE_ZONE_ID."
    }

    $zoneId = $env:CLOUDFLARE_ZONE_ID.Trim()
    $resp = Invoke-CloudflareApi -Method "GET" -Endpoint "/zones/$zoneId"
    $zoneName = $resp.result.name

    if ([string]::IsNullOrWhiteSpace($zoneName)) {
        throw "Cloudflare respondio con exito pero no devolvio el nombre de la zona para el ID proporcionado."
    }

    return $zoneName
}

function Set-CloudflareCname {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][string]$Target
    )

    if ([string]::IsNullOrWhiteSpace($env:CLOUDFLARE_API_TOKEN) -or [string]::IsNullOrWhiteSpace($env:CLOUDFLARE_ZONE_ID)) {
        throw "Faltan variables de entorno requeridas: CLOUDFLARE_API_TOKEN y/o CLOUDFLARE_ZONE_ID."
    }

    $zoneId      = $env:CLOUDFLARE_ZONE_ID.Trim()
    $cleanName   = $Name.Trim().TrimEnd('.')
    $cleanTarget = $Target.Trim().TrimEnd('.')

    if ([string]::IsNullOrWhiteSpace($cleanName) -or [string]::IsNullOrWhiteSpace($cleanTarget)) {
        throw "Set-CloudflareCname requiere valores no vacios para -Name y -Target."
    }

    $encodedName = [System.Uri]::EscapeDataString($cleanName)
    $listResp = Invoke-CloudflareApi -Method "GET" -Endpoint "/zones/$zoneId/dns_records?type=CNAME&name=$encodedName"

    $existing = @($listResp.result) | Where-Object { $_.name -ieq $cleanName -and $_.type -eq "CNAME" } | Select-Object -First 1

    $payload = @{
        type    = "CNAME"
        name    = $cleanName
        content = $cleanTarget
        proxied = $false
        ttl     = 60
    }

    if ($null -eq $existing) {
        Write-Host " -> [Cloudflare] Creando CNAME '$cleanName' -> '$cleanTarget' (proxied=false, ttl=60)..." -ForegroundColor Cyan
        [void](Invoke-CloudflareApi -Method "POST" -Endpoint "/zones/$zoneId/dns_records" -Body $payload)
        Write-Host " -> [Cloudflare] Registro CNAME '$cleanName' creado exitosamente." -ForegroundColor Green
        return "CREATED"
    }

    $currentContent = ([string]$existing.content).Trim().TrimEnd('.')
    $currentProxied = [bool]$existing.proxied
    $currentTtl     = [int]$existing.ttl

    if ($currentContent -ieq $cleanTarget -and ($currentProxied -eq $false) -and ($currentTtl -eq 60)) {
        Write-Host " -> [Cloudflare] El CNAME '$cleanName' ya apunta a '$cleanTarget' (sin cambios)." -ForegroundColor Green
        return "UNCHANGED"
    }

    Write-Host " -> [Cloudflare] Actualizando CNAME '$cleanName' -> '$cleanTarget' (proxied=false, ttl=60)..." -ForegroundColor Cyan
    [void](Invoke-CloudflareApi -Method "PUT" -Endpoint "/zones/$zoneId/dns_records/$($existing.id)" -Body $payload)
    Write-Host " -> [Cloudflare] Registro CNAME '$cleanName' actualizado exitosamente." -ForegroundColor Green
    return "UPDATED"
}

function Set-CloudflareRootAlias {
    param(
        [Parameter(Mandatory = $true)][string]$Target
    )

    $zoneName = Test-CloudflareAccess
    Write-Host " -> [Cloudflare] Configurando alias CNAME raiz (apex '$zoneName') hacia '$($Target.Trim().TrimEnd('.'))'..." -ForegroundColor Cyan
    return (Set-CloudflareCname -Name $zoneName -Target $Target)
}

function Remove-CloudflareCname {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][string]$ExpectedTarget
    )

    if ([string]::IsNullOrWhiteSpace($env:CLOUDFLARE_API_TOKEN) -or [string]::IsNullOrWhiteSpace($env:CLOUDFLARE_ZONE_ID)) {
        throw "Faltan variables de entorno requeridas: CLOUDFLARE_API_TOKEN y/o CLOUDFLARE_ZONE_ID."
    }

    $zoneId              = $env:CLOUDFLARE_ZONE_ID.Trim()
    $cleanName           = $Name.Trim().TrimEnd('.')
    $cleanExpectedTarget = $ExpectedTarget.Trim().TrimEnd('.')

    if ([string]::IsNullOrWhiteSpace($cleanName) -or [string]::IsNullOrWhiteSpace($cleanExpectedTarget)) {
        throw "Remove-CloudflareCname requiere valores no vacios para -Name y -ExpectedTarget."
    }

    $encodedName = [System.Uri]::EscapeDataString($cleanName)
    $listResp = Invoke-CloudflareApi -Method "GET" -Endpoint "/zones/$zoneId/dns_records?type=CNAME&name=$encodedName"

    $existing = @($listResp.result) | Where-Object { $_.name -ieq $cleanName -and $_.type -eq "CNAME" } | Select-Object -First 1

    if ($null -eq $existing) {
        Write-Host " -> [Cloudflare] El CNAME '$cleanName' no existe en la zona (nada que eliminar)." -ForegroundColor Gray
        return "NOT_FOUND"
    }

    $currentContent = ([string]$existing.content).Trim().TrimEnd('.')
    if ($currentContent -ine $cleanExpectedTarget) {
        Write-Host " -> [Cloudflare] [AVISO] El CNAME '$cleanName' apunta a '$currentContent' (no coincide con '$cleanExpectedTarget' de esta cuenta). No se modifica." -ForegroundColor Yellow
        return "SKIPPED_MISMATCH"
    }

    Write-Host " -> [Cloudflare] Eliminando CNAME '$cleanName' -> '$currentContent' (ID: $($existing.id))..." -ForegroundColor Cyan
    [void](Invoke-CloudflareApi -Method "DELETE" -Endpoint "/zones/$zoneId/dns_records/$($existing.id)")
    Write-Host " -> [Cloudflare] Registro CNAME '$cleanName' eliminado exitosamente." -ForegroundColor Green
    return "DELETED"
}

function Start-AcmValidationWatcher {
    param(
        [string]$StackName = "balanceador-generacion-dorada",
        [string]$LogicalId = "MiCertificadoACM",
        [string]$Region = "us-east-1"
    )

    $deadline     = (Get-Date).AddMinutes(20)
    $certArn      = $null
    $cnameCreated = $false

    Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [ACM-Watcher] Iniciando vigilancia de '$LogicalId' en el stack '$StackName' (timeout: 20 min)..." -ForegroundColor Cyan

    while ((Get-Date) -lt $deadline) {
        # Paso 1: Detectar el ARN fisico del certificado en CloudFormation
        if ([string]::IsNullOrWhiteSpace($certArn)) {
            $PrevEA = $ErrorActionPreference
            $ErrorActionPreference = "Continue"
            $physId = aws cloudformation describe-stack-resources `
                --stack-name $StackName `
                --logical-resource-id $LogicalId `
                --query "StackResources[0].PhysicalResourceId" `
                --output text `
                --region $Region 2>$null
            $cfnCode = $LASTEXITCODE
            $ErrorActionPreference = $PrevEA

            if ($cfnCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($physId) -and $physId -ne "None" -and $physId -like "arn:aws:acm:*") {
                $certArn = $physId.Trim()
                Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [ACM-Watcher] Hito 1: ARN de certificado detectado: $certArn" -ForegroundColor Green
            }
        }

        # Paso 2 y 3: Consultar ACM para obtener el ResourceRecord CNAME y esperar estado ISSUED
        if (-not [string]::IsNullOrWhiteSpace($certArn)) {
            $PrevEA = $ErrorActionPreference
            $ErrorActionPreference = "Continue"
            $certRaw = aws acm describe-certificate `
                --certificate-arn $certArn `
                --region $Region `
                --output json 2>$null
            $acmCode = $LASTEXITCODE
            $ErrorActionPreference = $PrevEA

            if ($acmCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($certRaw)) {
                $certObj = $certRaw | ConvertFrom-Json
                $cert    = $certObj.Certificate

                if (-not $cnameCreated -and $cert.DomainValidationOptions -and $cert.DomainValidationOptions.Count -gt 0) {
                    $rr = $cert.DomainValidationOptions[0].ResourceRecord
                    if ($null -ne $rr -and -not [string]::IsNullOrWhiteSpace($rr.Name) -and -not [string]::IsNullOrWhiteSpace($rr.Value)) {
                        $upsertResult = Set-CloudflareCname -Name $rr.Name -Target $rr.Value
                        $cnameCreated = $true
                        Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [ACM-Watcher] Hito 2: CNAME de validacion ACM configurado en Cloudflare ($upsertResult)." -ForegroundColor Green
                    }
                }

                if ($cert.Status -eq "ISSUED") {
                    Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [ACM-Watcher] Hito 3: Certificado ACM emitido exitosamente (Status = ISSUED)." -ForegroundColor Green
                    return
                }

                if ($cert.Status -in @("FAILED", "VALIDATION_TIMED_OUT", "REVOKED")) {
                    throw "[$(Get-Date -Format 'HH:mm:ss')] [ACM-Watcher] El certificado '$certArn' entro en estado de fallo: $($cert.Status)."
                }
            }
        }

        Start-Sleep -Seconds 10
    }

    throw "[$(Get-Date -Format 'HH:mm:ss')] [ACM-Watcher] Timeout de 20 minutos excedido esperando la validacion y emision del certificado '$LogicalId' en '$StackName'."
}

# Ejecucion directa solo cuando se invoca con -Action
if (-not [string]::IsNullOrWhiteSpace($Action)) {
    $ErrorActionPreference = "Stop"
    switch ($Action) {
        "TestAccess" {
            $zone = Test-CloudflareAccess
            Write-Host "Acceso a Cloudflare verificado correctamente. Zona: $zone" -ForegroundColor Green
        }
        "UpsertCname" {
            if ([string]::IsNullOrWhiteSpace($Name) -or [string]::IsNullOrWhiteSpace($Target)) {
                throw "La accion 'UpsertCname' requiere los parametros -Name y -Target."
            }
            [void](Set-CloudflareCname -Name $Name -Target $Target)
        }
        "UpsertRoot" {
            if ([string]::IsNullOrWhiteSpace($Target)) {
                throw "La accion 'UpsertRoot' requiere el parametro -Target."
            }
            [void](Set-CloudflareRootAlias -Target $Target)
        }
        "RemoveCname" {
            if ([string]::IsNullOrWhiteSpace($Name) -or [string]::IsNullOrWhiteSpace($Target)) {
                throw "La accion 'RemoveCname' requiere los parametros -Name y -Target (valor esperado del CNAME)."
            }
            [void](Remove-CloudflareCname -Name $Name -ExpectedTarget $Target)
        }
    }
}
