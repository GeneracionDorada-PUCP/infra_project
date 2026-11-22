<#
.SYNOPSIS
    Automatizacion de exportacion de dump PostgreSQL 18+, gestion de secreto en AWS Secrets Manager
    y restauracion en Amazon RDS via tunel SSM para "La Generacion Dorada".

.DESCRIPTION
    Puede cargarse mediante dot-sourcing (. .\scripts\database-restore.ps1) sin ejecutar logica suelta,
    o ejecutarse directamente pasando -Action (TestPrereqs | ParseTest | Export | EnsureSecret | Restore).

    Reglas de seguridad:
    - DEV_DATABASE_URL se lee exclusivamente de $env:DEV_DATABASE_URL.
    - Ninguna contrasena ni URL completa se imprime en consola, logs ni lineas de comando.
    - PGPASSWORD se asigna en memoria solo durante llamadas a psql/pg_dump/pg_restore y se limpia en finally.
    - El secreto de Secrets Manager se pasa mediante archivo temporal (--secret-string file://...) borrado en finally.
#>

param(
    [ValidateSet("", "TestPrereqs", "ParseTest", "Export", "EnsureSecret", "Restore")]
    [string]$Action = "",
    [string]$DumpPath = "",
    [string]$DumpDir = "$env:USERPROFILE\.gd-dumps",
    [string]$EnvFilePath = "",
    [string]$SecretName = "produccion/generacion-dorada-env",
    [string]$PgBinDir = "C:\Users\Franklin\AppData\Local\Programs\pgAdmin 4\runtime",
    [string]$DatabaseStackName = "base-datos-generacion-dorada",
    [string]$ComputeStackName = "computo-generacion-dorada",
    [string]$InstanceId = "",
    [string]$Region = "us-east-1"
)

if ([string]::IsNullOrWhiteSpace($EnvFilePath)) {
    $repoRoot   = Split-Path $PSScriptRoot -Parent
    $parentRoot = Split-Path $repoRoot -Parent
    $EnvFilePath = Join-Path $parentRoot ".env"
}

function Parse-DatabaseUrl {
    param(
        [Parameter(Mandatory = $true)][string]$Url
    )

    $trimmed = $Url.Trim()
    if (($trimmed.StartsWith('"') -and $trimmed.EndsWith('"')) -or ($trimmed.StartsWith("'") -and $trimmed.EndsWith("'"))) {
        $trimmed = $trimmed.Substring(1, $trimmed.Length - 2).Trim()
    }

    if ($trimmed -notmatch '^(?<scheme>postgres(?:ql)?):\/\/(?<authority>[^\/?#]+)\/(?<db>[^?#]+)(?<query>\?[^#]*)?$') {
        throw "Formato de URL de base de datos invalido. Se esperaba postgres[ql]://usuario:clave@host[:puerto]/base[?parametros]."
    }

    $scheme    = $Matches["scheme"]
    $authority = $Matches["authority"]
    $rawDb     = $Matches["db"]
    $query     = if ($Matches["query"]) { $Matches["query"] } else { "" }

    $lastAt = $authority.LastIndexOf('@')
    if ($lastAt -le 0 -or $lastAt -ge ($authority.Length - 1)) {
        throw "La URL de base de datos no contiene credenciales y host separados por '@'."
    }

    $userInfo = $authority.Substring(0, $lastAt)
    $hostPort = $authority.Substring($lastAt + 1)

    $firstColon = $userInfo.IndexOf(':')
    if ($firstColon -le 0) {
        throw "La URL de base de datos debe incluir usuario y clave separados por ':'."
    }

    $encodedUser = $userInfo.Substring(0, $firstColon)
    $encodedPass = $userInfo.Substring($firstColon + 1)

    if ($hostPort -notmatch '^(?<host>\[[^\]]+\]|[^:]+)(?::(?<port>\d+))?$') {
        throw "El segmento de host/puerto en la URL de base de datos es invalido."
    }

    $hostName = $Matches["host"]
    $hasPort  = -not [string]::IsNullOrWhiteSpace($Matches["port"])
    $portNum  = if ($hasPort) { [int]$Matches["port"] } else { 5432 }

    if ([string]::IsNullOrWhiteSpace($hostName) -or [string]::IsNullOrWhiteSpace($rawDb)) {
        throw "El host o el nombre de la base de datos estan vacios en la URL."
    }

    return [PSCustomObject]@{
        Scheme          = $scheme
        User            = [System.Uri]::UnescapeDataString($encodedUser)
        Password        = [System.Uri]::UnescapeDataString($encodedPass)
        EncodedUser     = $encodedUser
        EncodedPassword = $encodedPass
        Host            = $hostName
        Port            = $portNum
        HasExplicitPort = $hasPort
        Database        = [System.Uri]::UnescapeDataString($rawDb)
        EncodedDatabase = $rawDb
        Query           = $query
    }
}

function Set-DatabaseUrlHost {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][string]$NewHost
    )

    $cleanHost = $NewHost.Trim()
    if ([string]::IsNullOrWhiteSpace($cleanHost)) {
        throw "El nuevo host para DATABASE_URL no puede estar vacio."
    }

    $parsed   = Parse-DatabaseUrl -Url $Url
    $portPart = if ($parsed.HasExplicitPort) { ":$($parsed.Port)" } else { "" }

    return "$($parsed.Scheme)://$($parsed.EncodedUser):$($parsed.EncodedPassword)@$cleanHost$portPart/$($parsed.EncodedDatabase)$($parsed.Query)"
}

function Resolve-PgTools {
    param([string]$PreferredBinDir = $PgBinDir)

    $candidateDirs = [System.Collections.Generic.List[string]]::new()
    if (-not [string]::IsNullOrWhiteSpace($PreferredBinDir) -and (Test-Path -LiteralPath $PreferredBinDir)) {
        $candidateDirs.Add($PreferredBinDir)
    }

    $defaultPgAdminDir = Join-Path $env:LOCALAPPDATA "Programs\pgAdmin 4\runtime"
    if ((Test-Path -LiteralPath $defaultPgAdminDir) -and (-not $candidateDirs.Contains($defaultPgAdminDir))) {
        $candidateDirs.Add($defaultPgAdminDir)
    }

    $progFilesPg = "C:\Program Files\PostgreSQL"
    if (Test-Path -LiteralPath $progFilesPg) {
        Get-ChildItem -LiteralPath $progFilesPg -Directory -ErrorAction SilentlyContinue | ForEach-Object {
            $binPath = Join-Path $_.FullName "bin"
            if ((Test-Path -LiteralPath $binPath) -and (-not $candidateDirs.Contains($binPath))) {
                $candidateDirs.Add($binPath)
            }
        }
    }

    $pathPgDump = Get-Command pg_dump -ErrorAction SilentlyContinue
    if ($null -ne $pathPgDump) {
        $pathDir = Split-Path $pathPgDump.Source -Parent
        if (-not $candidateDirs.Contains($pathDir)) {
            $candidateDirs.Add($pathDir)
        }
    }

    $validCandidates = @()
    foreach ($dir in $candidateDirs) {
        $pgDumpExe    = Join-Path $dir "pg_dump.exe"
        $pgRestoreExe = Join-Path $dir "pg_restore.exe"
        $psqlExe      = Join-Path $dir "psql.exe"

        if ((Test-Path -LiteralPath $pgDumpExe) -and (Test-Path -LiteralPath $pgRestoreExe) -and (Test-Path -LiteralPath $psqlExe)) {
            $verOut = (& $pgDumpExe --version 2>$null) | Out-String
            if ($verOut -match '(\d+)\.(\d+)') {
                $major = [int]$Matches[1]
                $minor = [int]$Matches[2]
                $validCandidates += [PSCustomObject]@{
                    BinDir     = $dir
                    PgDump     = $pgDumpExe
                    PgRestore  = $pgRestoreExe
                    Psql       = $psqlExe
                    Major      = $major
                    Minor      = $minor
                    VersionStr = "$major.$minor"
                }
            }
        }
    }

    if ($validCandidates.Count -eq 0) {
        throw "No se encontraron pg_dump.exe, pg_restore.exe y psql.exe. Instala pgAdmin 4 v8+/PostgreSQL 18+ o indica la ruta con -PgBinDir."
    }

    $best = $validCandidates | Sort-Object -Property Major, Minor -Descending | Select-Object -First 1
    if ($best.Major -lt 18) {
        throw "Se requiere PostgreSQL client tools version mayor >= 18, pero la version mas alta encontrada es $($best.VersionStr) en '$($best.BinDir)'."
    }

    return $best
}

function Test-DatabasePrereqs {
    param(
        [string]$PreferredBinDir = $PgBinDir,
        [string]$AwsRegion = $Region,
        [switch]$RequireDevUrl
    )

    Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [DB-Prereqs] Verificando herramientas y prerrequisitos..." -ForegroundColor Cyan

    # (a) pg_dump, pg_restore y psql >= 18
    $pg = Resolve-PgTools -PreferredBinDir $PreferredBinDir
    Write-Host " -> [a] Herramientas PostgreSQL v$($pg.VersionStr) verificadas en '$($pg.BinDir)'." -ForegroundColor Green

    # (b) DEV_DATABASE_URL (requerido cuando se va a exportar o si ya esta definido en sesion)
    if ($RequireDevUrl -or (-not [string]::IsNullOrWhiteSpace($env:DEV_DATABASE_URL))) {
        if ([string]::IsNullOrWhiteSpace($env:DEV_DATABASE_URL)) {
            throw "Falta la variable de entorno de sesion DEV_DATABASE_URL para exportar la base de desarrollo. Definela con: `$env:DEV_DATABASE_URL = 'postgresql://...'"
        }
        $parsedDev = Parse-DatabaseUrl -Url $env:DEV_DATABASE_URL
        Write-Host " -> [b] DEV_DATABASE_URL presente y con formato valido (Base: '$($parsedDev.Database)', Puerto: $($parsedDev.Port))." -ForegroundColor Green
    } else {
        Write-Host " -> [b] DEV_DATABASE_URL no requerida para esta accion." -ForegroundColor Gray
    }

    # (c) session-manager-plugin disponible
    $ssmPluginCmd = Get-Command session-manager-plugin -ErrorAction SilentlyContinue
    $ssmDefaultExe = "C:\Program Files\Amazon\SessionManagerPlugin\bin\session-manager-plugin.exe"
    if ($null -eq $ssmPluginCmd -and (-not (Test-Path -LiteralPath $ssmDefaultExe))) {
        throw "No se encontro 'session-manager-plugin'. Instala el plugin de AWS Session Manager para poder abrir el tunel SSM hacia RDS."
    }
    Write-Host " -> [c] AWS Session Manager Plugin disponible." -ForegroundColor Green

    # (d) aws sts get-caller-identity
    $PrevEA = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    $acct = (aws sts get-caller-identity --query "Account" --output text --region $AwsRegion 2>$null)
    $stsCode = $LASTEXITCODE
    $ErrorActionPreference = $PrevEA

    if ($stsCode -ne 0 -or [string]::IsNullOrWhiteSpace($acct)) {
        throw "AWS CLI no tiene una sesion activa valida ('aws sts get-caller-identity' fallo). Actualiza tus credenciales de AWS Academy."
    }
    Write-Host " -> [d] Sesion de AWS CLI activa (Cuenta: $($acct.Trim()))." -ForegroundColor Green

    return $pg
}

function Export-DevDatabaseDump {
    param(
        [string]$TargetDumpPath = $DumpPath,
        [string]$TargetDumpDir = $DumpDir,
        [string]$PreferredBinDir = $PgBinDir
    )

    if ([string]::IsNullOrWhiteSpace($env:DEV_DATABASE_URL)) {
        throw "No se puede exportar: la variable de entorno DEV_DATABASE_URL no esta definida en la sesion actual."
    }

    $pg = Resolve-PgTools -PreferredBinDir $PreferredBinDir
    $db = Parse-DatabaseUrl -Url $env:DEV_DATABASE_URL

    if ([string]::IsNullOrWhiteSpace($TargetDumpPath)) {
        New-Item -ItemType Directory -Path $TargetDumpDir -Force | Out-Null
        $stamp = Get-Date -Format "yyyyMMdd_HHmmss"
        $TargetDumpPath = Join-Path $TargetDumpDir "colegio_demo_$stamp.dump"
    } else {
        $parentDir = Split-Path $TargetDumpPath -Parent
        if (-not [string]::IsNullOrWhiteSpace($parentDir)) {
            New-Item -ItemType Directory -Path $parentDir -Force | Out-Null
        }
    }

    $checkSql = "SELECT current_setting('server_version'), CASE WHEN to_regclass('public._prisma_migrations') IS NULL THEN 0 ELSE (SELECT count(*) FROM public._prisma_migrations WHERE finished_at IS NULL AND rolled_back_at IS NULL) END;"

    try {
        $env:PGPASSWORD = $db.Password

        Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [DB-Export] Verificando estado de la base de desarrollo ('$($db.Database)')..." -ForegroundColor Cyan
        $PrevEA = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        $psqlOut = (& $pg.Psql -h $db.Host -p $db.Port -U $db.User -d $db.Database -t -A -F "|" -c $checkSql 2>&1) | Out-String
        $psqlCode = $LASTEXITCODE
        $ErrorActionPreference = $PrevEA

        if ($psqlCode -ne 0) {
            $safeErr = $psqlOut -replace [regex]::Escape($db.Password), "***"
            throw "No se pudo conectar a la base de desarrollo con psql: $($safeErr.Trim())"
        }

        $parts = ($psqlOut.Trim() -split '\|')
        $serverVersion = $parts[0].Trim()
        $failedCount   = if ($parts.Count -ge 2) { [int]$parts[1].Trim() } else { 0 }

        Write-Host " -> Version del servidor PostgreSQL origen: $serverVersion | Migraciones fallidas: $failedCount" -ForegroundColor Green
        if ($failedCount -gt 0) {
            throw "ABORTADO: La base de desarrollo tiene $failedCount migracion(es) fallida(s) en _prisma_migrations (finished_at IS NULL AND rolled_back_at IS NULL), lo que bloquearia Prisma (P3009)."
        }

        Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [DB-Export] Ejecutando pg_dump (-Fc --no-owner --no-privileges)..." -ForegroundColor Cyan
        $PrevEA = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        $dumpOut = (& $pg.PgDump -h $db.Host -p $db.Port -U $db.User -d $db.Database -Fc --no-owner --no-privileges --file $TargetDumpPath 2>&1) | Out-String
        $dumpCode = $LASTEXITCODE
        $ErrorActionPreference = $PrevEA

        if ($dumpCode -ne 0 -or (-not (Test-Path -LiteralPath $TargetDumpPath))) {
            $safeDumpErr = $dumpOut -replace [regex]::Escape($db.Password), "***"
            throw "Fallo pg_dump: $($safeDumpErr.Trim())"
        }
    } finally {
        $env:PGPASSWORD = $null
    }

    # Validar el dump generado con pg_restore --list
    $PrevEA = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    $listLines = & $pg.PgRestore --list $TargetDumpPath 2>&1
    $listCode  = $LASTEXITCODE
    $ErrorActionPreference = $PrevEA

    if ($listCode -ne 0) {
        throw "El archivo dump generado en '$TargetDumpPath' no es legible por 'pg_restore --list'."
    }

    $tableDataEntries = @($listLines | Where-Object { $_ -match '\bTABLE DATA\b' }).Count
    if ($tableDataEntries -le 0) {
        throw "El archivo dump '$TargetDumpPath' no contiene entradas 'TABLE DATA'."
    }

    $fileSizeKb = [math]::Round(((Get-Item -LiteralPath $TargetDumpPath).Length / 1KB), 2)
    Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [DB-Export] Dump validado exitosamente: Tamano = $fileSizeKb KB | Entradas TABLE DATA = $tableDataEntries | Ruta = $TargetDumpPath" -ForegroundColor Green

    return $TargetDumpPath
}

function Get-RdsEndpointFromStack {
    param(
        [string]$StackName = $DatabaseStackName,
        [string]$AwsRegion = $Region
    )

    # Lee el Output real 'DBEndpointAddress' definido en templates/database.yaml (linea 69)
    $endpoint = (aws cloudformation describe-stacks `
        --stack-name $StackName `
        --query "Stacks[0].Outputs[?OutputKey=='DBEndpointAddress'].OutputValue" `
        --output text `
        --region $AwsRegion)
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($endpoint) -or $endpoint -eq "None") {
        throw "No se pudo obtener el output 'DBEndpointAddress' del stack '$StackName'."
    }
    return $endpoint.Trim()
}

function Ensure-DeploymentSecret {
    param(
        [string]$LocalEnvPath = $EnvFilePath,
        [string]$TargetSecretName = $SecretName,
        [string]$DbStackName = $DatabaseStackName,
        [string]$AwsRegion = $Region
    )

    if (-not (Test-Path -LiteralPath $LocalEnvPath)) {
        throw "No se encontro el archivo .env local en '$LocalEnvPath'."
    }

    $rdsEndpoint = Get-RdsEndpointFromStack -StackName $DbStackName -AwsRegion $AwsRegion
    $envLines    = Get-Content -LiteralPath $LocalEnvPath -Encoding UTF8
    $foundDbUrl  = $false

    $updatedLines = foreach ($line in $envLines) {
        if ($line -match '^(?<prefix>\s*DATABASE_URL\s*=\s*)(?<quote>["'']?)(?<url>postgres(?:ql)?://[^"''\r\n]+)(?<endquote>["'']?)\s*$') {
            $foundDbUrl = $true
            $newUrl = Set-DatabaseUrlHost -Url $Matches["url"] -NewHost $rdsEndpoint
            "$($Matches['prefix'])$($Matches['quote'])$newUrl$($Matches['endquote'])"
        } else {
            $line
        }
    }

    if (-not $foundDbUrl) {
        throw "El archivo '$LocalEnvPath' no contiene una linea DATABASE_URL valida."
    }

    # setup-server.ps1 (lineas 65-76) lee SecretString y lo escribe como texto .env completo en UTF-8 sin BOM
    $updatedEnvText = $updatedLines -join "`n"
    $tempSecretFile = Join-Path ([System.IO.Path]::GetTempPath()) ("gd-secret-" + [guid]::NewGuid().ToString("N") + ".env")

    try {
        [System.IO.File]::WriteAllText($tempSecretFile, $updatedEnvText, (New-Object System.Text.UTF8Encoding $false))

        $PrevEA = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        aws secretsmanager describe-secret --secret-id $TargetSecretName --region $AwsRegion >$null 2>&1
        $secretExists = ($LASTEXITCODE -eq 0)
        $ErrorActionPreference = $PrevEA

        if ($secretExists) {
            aws secretsmanager put-secret-value `
                --secret-id $TargetSecretName `
                --secret-string "file://$tempSecretFile" `
                --region $AwsRegion >$null
            if ($LASTEXITCODE -ne 0) {
                throw "Fallo al actualizar el secreto '$TargetSecretName' en AWS Secrets Manager."
            }
            Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [SecretsManager] Secreto actualizado: $TargetSecretName" -ForegroundColor Green
            return "UPDATED"
        } else {
            aws secretsmanager create-secret `
                --name $TargetSecretName `
                --secret-string "file://$tempSecretFile" `
                --region $AwsRegion >$null
            if ($LASTEXITCODE -ne 0) {
                throw "Fallo al crear el secreto '$TargetSecretName' en AWS Secrets Manager."
            }
            Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [SecretsManager] Secreto creado: $TargetSecretName" -ForegroundColor Green
            return "CREATED"
        }
    } finally {
        if (Test-Path -LiteralPath $tempSecretFile) {
            Remove-Item -LiteralPath $tempSecretFile -Force -ErrorAction SilentlyContinue
        }
    }
}

function Get-FreeLocalTcpPort {
    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $listener.Start()
    $port = ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port
    $listener.Stop()
    return $port
}

function Open-SsmTunnel {
    param(
        [Parameter(Mandatory = $true)][string]$TargetInstanceId,
        [Parameter(Mandatory = $true)][string]$RemoteHost,
        [int]$RemotePort = 5432,
        [int]$LocalPort = 0,
        [string]$AwsRegion = $Region,
        [int]$TimeoutSeconds = 90
    )

    # 1. Esperar a que el agente SSM de la instancia este PingStatus Online
    $ssmDeadline = (Get-Date).AddMinutes(10)
    $ssmOnline   = $false
    Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [SSM-Tunnel] Verificando que el agente SSM de '$TargetInstanceId' este Online..." -ForegroundColor Cyan

    while ((Get-Date) -lt $ssmDeadline) {
        $PrevEA = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        $ssmRaw = aws ssm describe-instance-information `
            --filters "Key=InstanceIds,Values=$TargetInstanceId" `
            --region $AwsRegion `
            --output json 2>$null
        $ssmCode = $LASTEXITCODE
        $ErrorActionPreference = $PrevEA

        if ($ssmCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($ssmRaw)) {
            $ssmObj = $ssmRaw | ConvertFrom-Json
            if ($ssmObj.InstanceInformationList -and $ssmObj.InstanceInformationList.Count -gt 0) {
                if ($ssmObj.InstanceInformationList[0].PingStatus -eq "Online") {
                    $ssmOnline = $true
                    break
                }
            }
        }
        Start-Sleep -Seconds 5
    }

    if (-not $ssmOnline) {
        throw "Timeout esperando a que el agente SSM de la instancia '$TargetInstanceId' reporte PingStatus = Online."
    }

    if ($LocalPort -le 0) {
        $LocalPort = Get-FreeLocalTcpPort
    }

    $stdOutFile = Join-Path ([System.IO.Path]::GetTempPath()) ("ssm-tunnel-out-" + [guid]::NewGuid().ToString("N") + ".log")
    $stdErrFile = Join-Path ([System.IO.Path]::GetTempPath()) ("ssm-tunnel-err-" + [guid]::NewGuid().ToString("N") + ".log")

    $ssmArgs = @(
        "ssm", "start-session",
        "--target", $TargetInstanceId,
        "--document-name", "AWS-StartPortForwardingSessionToRemoteHost",
        "--parameters", "host=$RemoteHost,portNumber=$RemotePort,localPortNumber=$LocalPort",
        "--region", $AwsRegion
    )

    Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [SSM-Tunnel] Abriendo tunel local 127.0.0.1:$LocalPort -> ${RemoteHost}:$RemotePort via '$TargetInstanceId'..." -ForegroundColor Cyan
    $proc = Start-Process -FilePath "aws" `
        -ArgumentList $ssmArgs `
        -NoNewWindow `
        -PassThru `
        -RedirectStandardOutput $stdOutFile `
        -RedirectStandardError $stdErrFile

    $tunnelObj = [PSCustomObject]@{
        Process    = $proc
        LocalPort  = $LocalPort
        StdOutFile = $stdOutFile
        StdErrFile = $stdErrFile
    }

    $portDeadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $portDeadline) {
        if ($proc.HasExited) {
            $errText = if (Test-Path -LiteralPath $stdErrFile) { Get-Content -LiteralPath $stdErrFile -Raw } else { "" }
            Close-SsmTunnel -Tunnel $tunnelObj
            throw "El proceso de tunel SSM termino prematuramente: $($errText.Trim())"
        }

        $tcpClient = [System.Net.Sockets.TcpClient]::new()
        try {
            $asyncRes = $tcpClient.BeginConnect("127.0.0.1", $LocalPort, $null, $null)
            if ($asyncRes.AsyncWaitHandle.WaitOne(1000, $false) -and $tcpClient.Connected) {
                $tcpClient.EndConnect($asyncRes)
                $tcpClient.Close()
                Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [SSM-Tunnel] Tunel SSM activo y escuchando en 127.0.0.1:$LocalPort." -ForegroundColor Green
                return $tunnelObj
            }
        } catch {
        } finally {
            $tcpClient.Dispose()
        }

        Start-Sleep -Seconds 2
    }

    Close-SsmTunnel -Tunnel $tunnelObj
    throw "Timeout de $TimeoutSeconds s esperando a que el tunel SSM escuche en 127.0.0.1:$LocalPort."
}

function Close-SsmTunnel {
    param([Parameter(Mandatory = $true)][object]$Tunnel)

    if ($null -ne $Tunnel.Process) {
        $parentPid = $Tunnel.Process.Id
        try {
            $childProcs = Get-CimInstance Win32_Process -Filter "ParentProcessId = $parentPid" -ErrorAction SilentlyContinue
            foreach ($child in @($childProcs)) {
                Stop-Process -Id $child.ProcessId -Force -ErrorAction SilentlyContinue
            }
        } catch {}

        if (-not $Tunnel.Process.HasExited) {
            Stop-Process -Id $parentPid -Force -ErrorAction SilentlyContinue
        }
    }

    foreach ($f in @($Tunnel.StdOutFile, $Tunnel.StdErrFile)) {
        if (-not [string]::IsNullOrWhiteSpace($f) -and (Test-Path -LiteralPath $f)) {
            Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue
        }
    }

    Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [SSM-Tunnel] Tunel SSM cerrado y procesos hijos detenidos." -ForegroundColor Gray
}

function Resolve-LatestDumpPath {
    param(
        [string]$ExplicitPath = $DumpPath,
        [string]$SearchDir = $DumpDir
    )

    if (-not [string]::IsNullOrWhiteSpace($ExplicitPath)) {
        if (-not (Test-Path -LiteralPath $ExplicitPath)) {
            throw "No existe el archivo dump especificado en -DumpPath: '$ExplicitPath'."
        }
        return $ExplicitPath
    }

    if (-not (Test-Path -LiteralPath $SearchDir)) {
        throw "No existe el directorio de dumps '$SearchDir' y no se especifico -DumpPath."
    }

    $latest = Get-ChildItem -LiteralPath $SearchDir -Filter "colegio_demo_*.dump" -File |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1

    if ($null -eq $latest) {
        throw "No se encontro ningun archivo 'colegio_demo_*.dump' en '$SearchDir'."
    }

    return $latest.FullName
}

function Get-LocalEnvDatabaseInfo {
    param([string]$LocalEnvPath = $EnvFilePath)

    if (-not (Test-Path -LiteralPath $LocalEnvPath)) {
        throw "No se encontro el archivo .env local en '$LocalEnvPath'."
    }

    foreach ($line in (Get-Content -LiteralPath $LocalEnvPath -Encoding UTF8)) {
        if ($line -match '^\s*DATABASE_URL\s*=\s*["'']?(?<url>postgres(?:ql)?://[^"''\r\n]+)["'']?\s*$') {
            return (Parse-DatabaseUrl -Url $Matches["url"])
        }
    }

    throw "No se encontro DATABASE_URL dentro de '$LocalEnvPath'."
}

function Restore-DatabaseDump {
    param(
        [Parameter(Mandatory = $true)][int]$LocalPort,
        [string]$TargetDumpPath = $DumpPath,
        [string]$LocalEnvPath = $EnvFilePath,
        [string]$PreferredBinDir = $PgBinDir
    )

    $pg       = Resolve-PgTools -PreferredBinDir $PreferredBinDir
    $dbInfo   = Get-LocalEnvDatabaseInfo -LocalEnvPath $LocalEnvPath
    $dumpFile = Resolve-LatestDumpPath -ExplicitPath $TargetDumpPath

    Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [DB-Restore] Preparando restauracion desde '$dumpFile' hacia 127.0.0.1:$LocalPort/$($dbInfo.Database)..." -ForegroundColor Cyan

    $countTablesSql = "SELECT count(*) FROM information_schema.tables WHERE table_schema = 'public' AND table_type = 'BASE TABLE';"
    $verifySql      = "SELECT (SELECT count(*) FROM information_schema.tables WHERE table_schema = 'public' AND table_type = 'BASE TABLE'), CASE WHEN to_regclass('public._prisma_migrations') IS NULL THEN 0 ELSE (SELECT count(*) FROM public._prisma_migrations) END, CASE WHEN to_regclass('public._prisma_migrations') IS NULL THEN 0 ELSE (SELECT count(*) FROM public._prisma_migrations WHERE finished_at IS NULL AND rolled_back_at IS NULL) END;"

    try {
        $env:PGPASSWORD = $dbInfo.Password

        # (1) Comprobar si la base ya tiene tablas en el esquema public
        $PrevEA = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        $tblOut = (& $pg.Psql -h "127.0.0.1" -p $LocalPort -U $dbInfo.User -d $dbInfo.Database -t -A -c $countTablesSql 2>&1) | Out-String
        $tblCode = $LASTEXITCODE
        $ErrorActionPreference = $PrevEA

        if ($tblCode -ne 0) {
            $safeErr = $tblOut -replace [regex]::Escape($dbInfo.Password), "***"
            throw "No se pudo consultar la base destino a traves del tunel SSM: $($safeErr.Trim())"
        }

        $existingTables = [int]($tblOut.Trim())
        if ($existingTables -gt 0) {
            Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [DB-Restore] La base '$($dbInfo.Database)' ya cuenta con $existingTables tablas en 'public' (ya restaurada). Se omite pg_restore." -ForegroundColor Green
            return "ALREADY_RESTORED"
        }

        # (2) Ejecutar pg_restore --no-owner --no-privileges --single-transaction --exit-on-error
        Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [DB-Restore] Ejecutando pg_restore (--no-owner --no-privileges --single-transaction --exit-on-error)..." -ForegroundColor Cyan
        $PrevEA = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        $restoreOut = (& $pg.PgRestore -h "127.0.0.1" -p $LocalPort -U $dbInfo.User -d $dbInfo.Database --no-owner --no-privileges --single-transaction --exit-on-error $dumpFile 2>&1) | Out-String
        $restoreCode = $LASTEXITCODE
        $ErrorActionPreference = $PrevEA

        if ($restoreCode -ne 0) {
            $safeRestErr = $restoreOut -replace [regex]::Escape($dbInfo.Password), "***"
            throw "Fallo pg_restore (ExitCode: $restoreCode):`n$($safeRestErr.Trim())"
        }

        # (3) Verificar conteos con psql
        $PrevEA = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        $verOut = (& $pg.Psql -h "127.0.0.1" -p $LocalPort -U $dbInfo.User -d $dbInfo.Database -t -A -F "|" -c $verifySql 2>&1) | Out-String
        $verCode = $LASTEXITCODE
        $ErrorActionPreference = $PrevEA

        if ($verCode -ne 0) {
            $safeVerErr = $verOut -replace [regex]::Escape($dbInfo.Password), "***"
            throw "Fallo la verificacion posterior a pg_restore: $($safeVerErr.Trim())"
        }

        $vParts      = $verOut.Trim() -split '\|'
        $publicCount = [int]$vParts[0].Trim()
        $migTotal    = [int]$vParts[1].Trim()
        $migFailed   = [int]$vParts[2].Trim()

        Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [DB-Restore] Verificacion post-restore: Tablas en public = $publicCount | Filas en _prisma_migrations = $migTotal | Migraciones fallidas = $migFailed" -ForegroundColor Green

        if ($publicCount -le 0) {
            throw "La restauracion finalizo pero no se encontraron tablas en el esquema 'public'."
        }
        if ($migFailed -gt 0) {
            throw "Se detectaron $migFailed migraciones fallidas en _prisma_migrations tras la restauracion."
        }

        return "RESTORED"
    } finally {
        $env:PGPASSWORD = $null
    }
}

function Invoke-DatabaseBootstrap {
    param(
        [string]$TargetInstanceId = $InstanceId,
        [string]$TargetDumpPath = $DumpPath,
        [string]$LocalEnvPath = $EnvFilePath,
        [string]$DbStackName = $DatabaseStackName,
        [string]$CompStackName = $ComputeStackName,
        [string]$PreferredBinDir = $PgBinDir,
        [string]$AwsRegion = $Region
    )

    $totalTimer = [System.Diagnostics.Stopwatch]::StartNew()

    if ([string]::IsNullOrWhiteSpace($TargetInstanceId)) {
        # Lee el Output real 'InstanceId' definido en templates/compute.yaml (linea 86)
        $TargetInstanceId = (aws cloudformation describe-stacks `
            --stack-name $CompStackName `
            --query "Stacks[0].Outputs[?OutputKey=='InstanceId'].OutputValue" `
            --output text `
            --region $AwsRegion)
        if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($TargetInstanceId) -or $TargetInstanceId -eq "None") {
            throw "No se pudo obtener el output 'InstanceId' del stack '$CompStackName'."
        }
        $TargetInstanceId = $TargetInstanceId.Trim()
    }

    $rdsEndpoint = Get-RdsEndpointFromStack -StackName $DbStackName -AwsRegion $AwsRegion

    $tunnelTimer = [System.Diagnostics.Stopwatch]::StartNew()
    $tunnel      = $null
    $restoreTimer = [System.Diagnostics.Stopwatch]::New()

    try {
        $tunnel = Open-SsmTunnel -TargetInstanceId $TargetInstanceId -RemoteHost $rdsEndpoint -RemotePort 5432 -AwsRegion $AwsRegion
        $tunnelTimer.Stop()

        $restoreTimer.Start()
        $restoreStatus = Restore-DatabaseDump `
            -LocalPort $tunnel.LocalPort `
            -TargetDumpPath $TargetDumpPath `
            -LocalEnvPath $LocalEnvPath `
            -PreferredBinDir $PreferredBinDir
        $restoreTimer.Stop()
    } finally {
        if ($null -ne $tunnel) {
            Close-SsmTunnel -Tunnel $tunnel
        }
    }

    $totalTimer.Stop()

    $summary = @(
        [PSCustomObject]@{ Fase = "Apertura Tunel SSM";       Detalle = "127.0.0.1:$($tunnel.LocalPort) -> ${rdsEndpoint}:5432"; Duracion = $tunnelTimer.Elapsed.ToString("mm\:ss\.fff") }
        [PSCustomObject]@{ Fase = "Restore Base de Datos";    Detalle = $restoreStatus;                                          Duracion = $restoreTimer.Elapsed.ToString("mm\:ss\.fff") }
        [PSCustomObject]@{ Fase = "Total Database Bootstrap"; Detalle = $TargetInstanceId;                                       Duracion = $totalTimer.Elapsed.ToString("mm\:ss\.fff") }
    )

    Write-Host "`n -> [Database] Tiempos de Invoke-DatabaseBootstrap:" -ForegroundColor Cyan
    $summary | Format-Table -AutoSize | Out-Host

    return $totalTimer.Elapsed
}

# Ejecucion directa solo cuando se invoca con -Action
if (-not [string]::IsNullOrWhiteSpace($Action)) {
    $ErrorActionPreference = "Stop"
    switch ($Action) {
        "TestPrereqs" {
            [void](Test-DatabasePrereqs -PreferredBinDir $PgBinDir -AwsRegion $Region)
        }
        "Export" {
            [void](Test-DatabasePrereqs -PreferredBinDir $PgBinDir -AwsRegion $Region -RequireDevUrl)
            [void](Export-DevDatabaseDump -TargetDumpPath $DumpPath -TargetDumpDir $DumpDir -PreferredBinDir $PgBinDir)
        }
        "EnsureSecret" {
            [void](Ensure-DeploymentSecret -LocalEnvPath $EnvFilePath -TargetSecretName $SecretName -DbStackName $DatabaseStackName -AwsRegion $Region)
        }
        "Restore" {
            [void](Test-DatabasePrereqs -PreferredBinDir $PgBinDir -AwsRegion $Region)
            [void](Invoke-DatabaseBootstrap -TargetInstanceId $InstanceId -TargetDumpPath $DumpPath -LocalEnvPath $EnvFilePath -DbStackName $DatabaseStackName -CompStackName $ComputeStackName -PreferredBinDir $PgBinDir -AwsRegion $Region)
        }
        "ParseTest" {
            $failures = @()
            $rawSecretPass = "P@ss:w/rd#2026%Test!"
            $encSecretPass = "P%40ss%3Aw%2Frd%232026%25Test!"
            $syntheticUrl  = "postgresql://admin_user:$encSecretPass@dev-db.old-account.us-east-1.rds.amazonaws.com:5432/colegio_db?schema=public&sslmode=require"
            $newRdsHost    = "db-generaciondorada-01.new-account.us-east-1.rds.amazonaws.com"

            $parsed = Parse-DatabaseUrl -Url $syntheticUrl

            if ($parsed.Scheme -cne "postgresql") { $failures += "Scheme incorrecto: $($parsed.Scheme)" }
            if ($parsed.User -cne "admin_user") { $failures += "User incorrecto: $($parsed.User)" }
            if ($parsed.Password -cne $rawSecretPass) { $failures += "La decodificacion URL de la clave con caracteres especiales fallo." }
            if ($parsed.EncodedPassword -cne $encSecretPass) { $failures += "No se preservo la clave codificada original." }
            if ($parsed.Host -cne "dev-db.old-account.us-east-1.rds.amazonaws.com") { $failures += "Host incorrecto: $($parsed.Host)" }
            if ($parsed.Port -ne 5432) { $failures += "Port incorrecto: $($parsed.Port)" }
            if ($parsed.Database -cne "colegio_db") { $failures += "Database incorrecta: $($parsed.Database)" }
            if ($parsed.Query -cne "?schema=public&sslmode=require") { $failures += "Query incorrecta: $($parsed.Query)" }

            $updatedUrl = Set-DatabaseUrlHost -Url $syntheticUrl -NewHost $newRdsHost
            $expectedUpdatedUrl = "postgresql://admin_user:$encSecretPass@${newRdsHost}:5432/colegio_db?schema=public&sslmode=require"

            if ($updatedUrl -cne $expectedUpdatedUrl) {
                $failures += "Set-DatabaseUrlHost no produjo la URL esperada al cambiar el host."
            }

            $reparsed = Parse-DatabaseUrl -Url $updatedUrl
            if ($reparsed.Host -cne $newRdsHost -or $reparsed.Password -cne $rawSecretPass -or $reparsed.Query -cne $parsed.Query) {
                $failures += "La verificacion de ida y vuelta (round-trip) fallo tras Set-DatabaseUrlHost."
            }

            # Preparar salida de resumen asegurandonos de que no contenga la clave de prueba ni codificada ni decodificada
            $summaryText = "Scheme=$($reparsed.Scheme) | User=$($reparsed.User) | Host=$($reparsed.Host) | Port=$($reparsed.Port) | DB=$($reparsed.Database) | Query=$($reparsed.Query)"
            if ($summaryText.Contains($rawSecretPass) -or $summaryText.Contains($encSecretPass)) {
                $failures += "Fuga de clave detectada en la salida de prueba."
            }

            Write-Host "Resultado ParseTest (sin secretos): $summaryText" -ForegroundColor Cyan

            if ($failures.Count -gt 0) {
                Write-Host "FALLO EN PARSETEST:" -ForegroundColor Red
                foreach ($f in $failures) {
                    Write-Host " - $f" -ForegroundColor Red
                }
                exit 1
            }

            Write-Host "OK" -ForegroundColor Green
            exit 0
        }
    }
}
