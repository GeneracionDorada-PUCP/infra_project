<#
.SYNOPSIS
    Automatizacion del registro de Self-Hosted Runners de GitHub Actions en EC2 Windows Server via AWS SSM.

.DESCRIPTION
    Puede cargarse mediante dot-sourcing (. .\scripts\github-runners.ps1) sin ejecutar logica suelta,
    o ejecutarse directamente pasando -Action (TestAccess | Register | Status | ValidateScript | RemoveRunners).

    Configura dos runners como servicios de Windows (NT AUTHORITY\SYSTEM) con el label 'prod-gd':
    - Backend : C:\actions-runner          -> GeneracionDorada-PUCP/backend_project  (ec2-backend-<AccountId>)
    - Frontend: C:\actions-runner-frontend -> GeneracionDorada-PUCP/frontend_project (ec2-frontend-<AccountId>)
#>

param(
    [ValidateSet("", "TestAccess", "Register", "Status", "ValidateScript", "RemoveRunners")]
    [string]$Action = "",
    [string]$Org = "GeneracionDorada-PUCP",
    [string]$BackendRepo = "backend_project",
    [string]$FrontendRepo = "frontend_project",
    [string]$BackendFolder = "C:\actions-runner",
    [string]$FrontendFolder = "C:\actions-runner-frontend",
    [string]$RunnerLabel = "prod-gd",
    [string]$ComputeStackName = "computo-generacion-dorada",
    [string]$InstanceId = "",
    [string]$Region = "us-east-1",
    [switch]$Force
)

function Test-GitHubRunnerAccess {
    param(
        [string]$OrgName = $Org,
        [string[]]$Repos = @($BackendRepo, $FrontendRepo)
    )

    $ghCmd = Get-Command gh -ErrorAction SilentlyContinue
    if ($null -eq $ghCmd) {
        throw "No se encontro GitHub CLI ('gh') en el PATH. Instalalo antes de usar -Runners."
    }

    $PrevEA = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    $null = gh auth status 2>&1
    $authCode = $LASTEXITCODE
    $ErrorActionPreference = $PrevEA

    if ($authCode -ne 0) {
        throw "GitHub CLI ('gh') no tiene una sesion activa. Ejecuta 'gh auth login' antes de continuar."
    }

    foreach ($repo in $Repos) {
        $PrevEA = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        $repoJsonRaw = gh api "repos/$OrgName/$repo" 2>$null
        $apiCode = $LASTEXITCODE
        $ErrorActionPreference = $PrevEA

        if ($apiCode -ne 0 -or [string]::IsNullOrWhiteSpace($repoJsonRaw)) {
            throw "No se pudo acceder al repositorio '$OrgName/$repo' mediante 'gh api'. Verifica que exista y tengas permisos."
        }

        $repoData = $repoJsonRaw | ConvertFrom-Json
        $isAdmin  = ($null -ne $repoData.permissions) -and ($repoData.permissions.admin -eq $true)
        if (-not $isAdmin) {
            throw "Permisos insuficientes en '$OrgName/$repo': se requiere permiso 'admin' (permissions.admin = true) para registrar runners."
        }
    }

    return $true
}

function Get-RunnerRegistrationToken {
    param(
        [Parameter(Mandatory = $true)][string]$Repo,
        [string]$OrgName = $Org
    )

    $PrevEA = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    $tokenJsonRaw = gh api -X POST "repos/$OrgName/$Repo/actions/runners/registration-token" 2>$null
    $apiCode = $LASTEXITCODE
    $ErrorActionPreference = $PrevEA

    if ($apiCode -ne 0 -or [string]::IsNullOrWhiteSpace($tokenJsonRaw)) {
        throw "No se pudo generar el registration-token para '$OrgName/$Repo'. Verifica tus permisos de administrador en el repositorio."
    }

    $tokenObj = $tokenJsonRaw | ConvertFrom-Json
    if ([string]::IsNullOrWhiteSpace($tokenObj.token)) {
        throw "La respuesta de GitHub API para '$OrgName/$Repo' no incluyo un token valido."
    }

    return $tokenObj.token
}

function Get-LatestRunnerReleaseInfo {
    $PrevEA = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    $relRaw = gh api "repos/actions/runner/releases/latest" 2>$null
    $apiCode = $LASTEXITCODE
    $ErrorActionPreference = $PrevEA

    if ($apiCode -ne 0 -or [string]::IsNullOrWhiteSpace($relRaw)) {
        throw "No se pudo consultar la ultima version de 'actions/runner' en GitHub API."
    }

    $relObj = $relRaw | ConvertFrom-Json
    $tag    = ([string]$relObj.tag_name).Trim()
    $ver    = $tag.TrimStart('v')
    if ([string]::IsNullOrWhiteSpace($ver)) {
        throw "No se pudo determinar el tag_name del release de actions/runner."
    }

    $fileName = "actions-runner-win-x64-$ver.zip"
    $sha256   = ""
    $bodyText = [string]$relObj.body
    if (-not [string]::IsNullOrWhiteSpace($bodyText)) {
        $pattern = "$([regex]::Escape($fileName)).*?([0-9a-fA-F]{64})"
        if ($bodyText -match "(?s)$pattern") {
            $sha256 = $Matches[1].ToLowerInvariant()
        }
    }

    return [PSCustomObject]@{
        Version  = $ver
        FileName = $fileName
        Sha256   = $sha256
    }
}

function Invoke-SsmPowerShell {
    param(
        [Parameter(Mandatory = $true)][string]$TargetInstanceId,
        [Parameter(Mandatory = $true)][string[]]$Commands,
        [string]$AwsRegion = $Region,
        [int]$TimeoutSeconds = 600,
        [string]$SecretToRedact = ""
    )

    $tempFile = Join-Path ([System.IO.Path]::GetTempPath()) ("ssm-params-" + [guid]::NewGuid().ToString("N") + ".json")
    $cmdId    = $null

    try {
        $payloadJson = @{ commands = $Commands } | ConvertTo-Json -Depth 4 -Compress
        [System.IO.File]::WriteAllText($tempFile, $payloadJson, (New-Object System.Text.UTF8Encoding $false))

        $cmdId = (aws ssm send-command `
            --instance-ids $TargetInstanceId `
            --document-name "AWS-RunPowerShellScript" `
            --parameters "file://$tempFile" `
            --region $AwsRegion `
            --query "Command.CommandId" `
            --output text)
        if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($cmdId)) {
            throw "Fallo al enviar comando SSM a la instancia '$TargetInstanceId'."
        }
    } finally {
        if (Test-Path -LiteralPath $tempFile) {
            Remove-Item -LiteralPath $tempFile -Force -ErrorAction SilentlyContinue
        }
    }

    $cmdId = $cmdId.Trim()
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)

    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 5
        $PrevEA = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        $invRaw = aws ssm get-command-invocation `
            --command-id $cmdId `
            --instance-id $TargetInstanceId `
            --region $AwsRegion `
            --output json 2>$null
        $invCode = $LASTEXITCODE
        $ErrorActionPreference = $PrevEA

        if ($invCode -ne 0 -or [string]::IsNullOrWhiteSpace($invRaw)) {
            continue
        }

        $inv = $invRaw | ConvertFrom-Json
        if ($inv.Status -in @("Pending", "InProgress", "Delayed")) {
            continue
        }

        $stdOut = [string]$inv.StandardOutputContent
        $stdErr = [string]$inv.StandardErrorContent
        if (-not [string]::IsNullOrWhiteSpace($SecretToRedact)) {
            $escaped = [regex]::Escape($SecretToRedact)
            $stdOut  = $stdOut -replace $escaped, "***"
            $stdErr  = $stdErr -replace $escaped, "***"
        }

        if ($inv.Status -ne "Success") {
            throw "El comando SSM ($cmdId) fallo con estado '$($inv.Status)'.`nSTDOUT: $($stdOut.Trim())`nSTDERR: $($stdErr.Trim())"
        }

        return [PSCustomObject]@{
            CommandId = $cmdId
            Status    = $inv.Status
            StdOut    = $stdOut.Trim()
            StdErr    = $stdErr.Trim()
        }
    }

    throw "Timeout de $TimeoutSeconds s esperando la ejecucion del comando SSM ($cmdId) en '$TargetInstanceId'."
}

function Wait-InstanceReadyForRunners {
    param(
        [Parameter(Mandatory = $true)][string]$TargetInstanceId,
        [string]$AwsRegion = $Region,
        [int]$TimeoutMinutes = 15
    )

    $deadline  = (Get-Date).AddMinutes($TimeoutMinutes)
    $ssmOnline = $false

    Write-Host " -> [Runners] Esperando a que SSM este Online y finalice el bootstrap en '$TargetInstanceId' (timeout: $TimeoutMinutes min)..." -ForegroundColor Cyan

    while ((Get-Date) -lt $deadline) {
        if (-not $ssmOnline) {
            $PrevEA = $ErrorActionPreference
            $ErrorActionPreference = "Continue"
            $ssmRaw = aws ssm describe-instance-information `
                --filters "Key=InstanceIds,Values=$TargetInstanceId" `
                --region $AwsRegion `
                --output json 2>$null
            $ssmCode = $LASTEXITCODE
            $ErrorActionPreference = $PrevEA

            if ($ssmCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($ssmRaw)) {
                $ssmData = $ssmRaw | ConvertFrom-Json
                if ($ssmData.InstanceInformationList -and $ssmData.InstanceInformationList.Count -gt 0) {
                    $ping = $ssmData.InstanceInformationList[0].PingStatus
                    if ($ping -eq "Online") {
                        $ssmOnline = $true
                        Write-Host "    [$(Get-Date -Format 'HH:mm:ss')] Agente SSM en linea (PingStatus = Online). Verificando fin de setup-server.ps1..." -ForegroundColor Green
                    }
                }
            }
        }

        if ($ssmOnline) {
            # Senal real de setup-server.ps1:
            # 1) Servicio 'NodeBackend' registrado en el paso [6/7] (linea 325 de setup-server.ps1)
            # 2) Mensaje final 'CONFIGURACION DEL SERVIDOR COMPLETADA EXITOSAMENTE' en C:\setup-server.log (linea 354)
            $probeCmd = @(
                '$nodeSvc = Get-Service -Name "NodeBackend" -ErrorAction SilentlyContinue',
                '$apacheSvc = Get-Service -Name "Apache2.4" -ErrorAction SilentlyContinue',
                '$gitOk = Test-Path "C:\Program Files\Git\cmd\git.exe"',
                '$logDone = (Test-Path "C:\setup-server.log") -and ((Get-Content "C:\setup-server.log" -Raw) -match "CONFIGURACION DEL SERVIDOR COMPLETADA EXITOSAMENTE")',
                'if ($null -ne $nodeSvc -and $null -ne $apacheSvc -and $gitOk -and $logDone) { Write-Output "BOOTSTRAP_READY" } else { Write-Output "BOOTSTRAP_PENDING:Node=$($null -ne $nodeSvc),Apache=$($null -ne $apacheSvc),Git=$gitOk,LogDone=$logDone" }'
            )

            $probeRes = Invoke-SsmPowerShell -TargetInstanceId $TargetInstanceId -Commands $probeCmd -AwsRegion $AwsRegion -TimeoutSeconds 90
            if ($probeRes.StdOut -match "BOOTSTRAP_READY") {
                Write-Host "    [$(Get-Date -Format 'HH:mm:ss')] Bootstrap de EC2 finalizado (NodeBackend, Apache2.4, Git y setup-server.log verificados)." -ForegroundColor Green
                return
            }
            Write-Host "    [$(Get-Date -Format 'HH:mm:ss')] Bootstrap en progreso ($($probeRes.StdOut))..." -ForegroundColor Gray
        }

        Start-Sleep -Seconds 10
    }

    throw "Timeout de $TimeoutMinutes minutos esperando a que la instancia '$TargetInstanceId' termine su bootstrap y este lista para runners."
}

function Get-RunnerRemoteCommands {
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory = $true)][string]$Folder,
        [Parameter(Mandatory = $true)][string]$RepoUrl,
        [Parameter(Mandatory = $true)][string]$RunnerName,
        [Parameter(Mandatory = $true)][string]$Label,
        [Parameter(Mandatory = $true)][string]$RunnerVersion,
        [AllowEmptyString()][string]$ExpectedSha256 = "",
        [bool]$ForceReconfig = $false,
        [Parameter(Mandatory = $true)][string]$RegToken
    )

    $safeFolder   = $Folder -replace "'", "''"
    $safeRepoUrl  = $RepoUrl -replace "'", "''"
    $safeName     = $RunnerName -replace "'", "''"
    $safeLabel    = $Label -replace "'", "''"
    $safeVersion  = $RunnerVersion -replace "'", "''"
    $safeSha256   = $ExpectedSha256 -replace "'", "''"
    $safeToken    = $RegToken -replace "'", "''"
    $forceLiteral = if ($ForceReconfig) { '$true' } else { '$false' }

    return [string[]]@(
        '$ErrorActionPreference = "Stop"',
        '$ProgressPreference = "SilentlyContinue"',
        '[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12',
        '$env:Path = [System.Environment]::GetEnvironmentVariable("Path", "Machine") + ";" + [System.Environment]::GetEnvironmentVariable("Path", "User")',
        "`$Folder = '$safeFolder'",
        "`$RepoUrl = '$safeRepoUrl'",
        "`$RunnerName = '$safeName'",
        "`$Label = '$safeLabel'",
        "`$RunnerVersion = '$safeVersion'",
        "`$ExpectedSha256 = '$safeSha256'",
        "`$ForceReconfig = $forceLiteral",
        "`$RegToken = '$safeToken'",
        '$DotRunner = Join-Path $Folder ".runner"',
        '$ConfigCmd = Join-Path $Folder "config.cmd"',
        'if ((Test-Path -LiteralPath $DotRunner) -and (-not $ForceReconfig)) {',
        '    $existingSvc = Get-Service -Name "actions.runner.*" -ErrorAction SilentlyContinue | Where-Object { $_.Name -like "*$RunnerName*" } | Select-Object -First 1',
        '    if ($null -ne $existingSvc -and $existingSvc.Status -ne "Running") { Start-Service -Name $existingSvc.Name }',
        '    Write-Output "RUNNER_ALREADY_CONFIGURED: El runner en $Folder ya esta configurado."',
        '    exit 0',
        '}',
        'if ((Test-Path -LiteralPath $DotRunner) -and $ForceReconfig -and (Test-Path -LiteralPath $ConfigCmd)) {',
        '    Set-Location -LiteralPath $Folder',
        '    $rmOut = & ".\config.cmd" remove --token $RegToken 2>&1 | Out-String',
        '    $rmOut = $rmOut -replace [regex]::Escape($RegToken), "***"',
        '    Write-Output $rmOut.Trim()',
        '}',
        'if (-not (Test-Path -LiteralPath $ConfigCmd)) {',
        '    New-Item -ItemType Directory -Path $Folder -Force | Out-Null',
        '    $ZipName = "actions-runner-win-x64-$RunnerVersion.zip"',
        '    $ZipUrl  = "https://github.com/actions/runner/releases/download/v$RunnerVersion/$ZipName"',
        '    $ZipPath = Join-Path "C:\temp\installers" $ZipName',
        '    New-Item -ItemType Directory -Path "C:\temp\installers" -Force | Out-Null',
        '    if (-not (Test-Path -LiteralPath $ZipPath)) {',
        '        Invoke-WebRequest -Uri $ZipUrl -OutFile $ZipPath -UseBasicParsing',
        '    }',
        '    if (-not [string]::IsNullOrWhiteSpace($ExpectedSha256)) {',
        '        $actualHash = (Get-FileHash -Path $ZipPath -Algorithm SHA256).Hash.ToLowerInvariant()',
        '        if ($actualHash -ne $ExpectedSha256.ToLowerInvariant()) {',
        '            throw "Verificacion SHA-256 fallida para $ZipName (Esperado: $ExpectedSha256, Actual: $actualHash)."',
        '        }',
        '    }',
        '    Expand-Archive -Path $ZipPath -DestinationPath $Folder -Force',
        '}',
        'Set-Location -LiteralPath $Folder',
        '$cfgOut = & ".\config.cmd" --unattended --url $RepoUrl --token $RegToken --name $RunnerName --labels $Label --runasservice --windowslogonaccount "NT AUTHORITY\SYSTEM" --replace 2>&1 | Out-String',
        '$cfgExit = $LASTEXITCODE',
        '$safeCfgOut = $cfgOut -replace [regex]::Escape($RegToken), "***"',
        'if ($cfgExit -ne 0) {',
        '    throw "config.cmd fallo con codigo $cfgExit : $safeCfgOut"',
        '}',
        '$svc = Get-Service -Name "actions.runner.*" -ErrorAction SilentlyContinue | Where-Object { $_.Name -like "*$RunnerName*" } | Select-Object -First 1',
        'if ($null -eq $svc) {',
        '    throw "No se encontro el servicio de Windows para el runner $RunnerName tras ejecutar config.cmd."',
        '}',
        'if ($svc.Status -ne "Running") {',
        '    Start-Service -Name $svc.Name',
        '    Start-Sleep -Seconds 3',
        '    $svc.Refresh()',
        '}',
        'if ($svc.Status -ne "Running") {',
        '    throw "El servicio $($svc.Name) no quedo en estado Running (Estado actual: $($svc.Status))."',
        '}',
        'Write-Output "RUNNER_CONFIGURED_OK: Servicio $($svc.Name) en estado $($svc.Status)."'
    )
}

function Register-GitHubRunner {
    param(
        [Parameter(Mandatory = $true)][string]$TargetInstanceId,
        [Parameter(Mandatory = $true)][string]$Repo,
        [Parameter(Mandatory = $true)][string]$Folder,
        [Parameter(Mandatory = $true)][string]$RunnerName,
        [string]$OrgName = $Org,
        [string]$Label = $RunnerLabel,
        [string]$RunnerVersion = "",
        [string]$RunnerSha256 = "",
        [string]$AwsRegion = $Region,
        [switch]$ForceReconfig
    )

    if ([string]::IsNullOrWhiteSpace($RunnerVersion)) {
        $relInfo       = Get-LatestRunnerReleaseInfo
        $RunnerVersion = $relInfo.Version
        $RunnerSha256  = $relInfo.Sha256
    }

    $regToken  = Get-RunnerRegistrationToken -Repo $Repo -OrgName $OrgName
    $forceBool = [bool]($ForceReconfig -or $Force)

    try {
        Write-Host " -> [Runners] Configurando runner '$RunnerName' en '$Folder' para '$OrgName/$Repo' (v$RunnerVersion)..." -ForegroundColor Cyan

        $remoteCommands = Get-RunnerRemoteCommands `
            -Folder $Folder `
            -RepoUrl "https://github.com/$OrgName/$Repo" `
            -RunnerName $RunnerName `
            -Label $Label `
            -RunnerVersion $RunnerVersion `
            -ExpectedSha256 $RunnerSha256 `
            -ForceReconfig $forceBool `
            -RegToken $regToken

        $ssmRes = Invoke-SsmPowerShell `
            -TargetInstanceId $TargetInstanceId `
            -Commands $remoteCommands `
            -AwsRegion $AwsRegion `
            -TimeoutSeconds 600 `
            -SecretToRedact $regToken

        Write-Host "    $($ssmRes.StdOut)" -ForegroundColor Green
    } finally {
        $regToken = $null
    }
}

function Confirm-RunnerOnline {
    param(
        [Parameter(Mandatory = $true)][string]$Repo,
        [Parameter(Mandatory = $true)][string]$RunnerName,
        [string]$OrgName = $Org,
        [string]$ExpectedLabel = $RunnerLabel,
        [int]$TimeoutMinutes = 3
    )

    $deadline = (Get-Date).AddMinutes($TimeoutMinutes)
    Write-Host " -> [Runners] Verificando que '$RunnerName' aparezca 'online' con label '$ExpectedLabel' en '$OrgName/$Repo'..." -ForegroundColor Cyan

    while ((Get-Date) -lt $deadline) {
        $PrevEA = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        $runnersRaw = gh api "repos/$OrgName/$Repo/actions/runners" 2>$null
        $apiCode = $LASTEXITCODE
        $ErrorActionPreference = $PrevEA

        if ($apiCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($runnersRaw)) {
            $runnersData = $runnersRaw | ConvertFrom-Json
            $matchRunner = @($runnersData.runners) | Where-Object { $_.name -eq $RunnerName } | Select-Object -First 1

            if ($null -ne $matchRunner) {
                $labels = @($matchRunner.labels | ForEach-Object { $_.name })
                $hasLabel = $labels -contains $ExpectedLabel
                if ($matchRunner.status -eq "online" -and $hasLabel) {
                    Write-Host " -> [Runners] Runner '$RunnerName' confirmado ONLINE en '$OrgName/$Repo' (labels: $($labels -join ', '))." -ForegroundColor Green
                    return $true
                }
            }
        }

        Start-Sleep -Seconds 10
    }

    throw "Timeout de $TimeoutMinutes minutos: el runner '$RunnerName' no aparecio con status='online' y label='$ExpectedLabel' en '$OrgName/$Repo'."
}

function Resolve-ComputeInstanceId {
    param(
        [string]$ProvidedInstanceId = $InstanceId,
        [string]$StackName = $ComputeStackName,
        [string]$AwsRegion = $Region
    )

    if (-not [string]::IsNullOrWhiteSpace($ProvidedInstanceId)) {
        return $ProvidedInstanceId.Trim()
    }

    # Lee el Output real 'InstanceId' definido en templates/compute.yaml (linea 86)
    $instId = (aws cloudformation describe-stacks `
        --stack-name $StackName `
        --query "Stacks[0].Outputs[?OutputKey=='InstanceId'].OutputValue" `
        --output text `
        --region $AwsRegion)
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($instId) -or $instId -eq "None") {
        throw "No se pudo obtener el output 'InstanceId' del stack '$StackName'."
    }
    return $instId.Trim()
}

function Get-GitHubRunnersStatus {
    param(
        [string]$OrgName = $Org,
        [string[]]$Repos = @($BackendRepo, $FrontendRepo)
    )

    $rows = foreach ($repo in $Repos) {
        $raw = gh api "repos/$OrgName/$repo/actions/runners" 2>$null
        if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($raw)) {
            $data = $raw | ConvertFrom-Json
            foreach ($r in @($data.runners)) {
                [PSCustomObject]@{
                    Repo   = "$OrgName/$repo"
                    Name   = $r.name
                    Status = $r.status
                    Busy   = $r.busy
                    Labels = (@($r.labels | ForEach-Object { $_.name }) -join ", ")
                }
            }
        }
    }
    return $rows
}

function Register-AllRunners {
    param(
        [string]$TargetInstanceId = $InstanceId,
        [string]$OrgName = $Org,
        [string]$BackRepo = $BackendRepo,
        [string]$FrontRepo = $FrontendRepo,
        [string]$BackFolder = $BackendFolder,
        [string]$FrontFolder = $FrontendFolder,
        [string]$Label = $RunnerLabel,
        [string]$AwsRegion = $Region,
        [switch]$ForceReconfig
    )

    $totalTimer = [System.Diagnostics.Stopwatch]::StartNew()
    $TargetInstanceId = Resolve-ComputeInstanceId -ProvidedInstanceId $TargetInstanceId -AwsRegion $AwsRegion

    $accountId = (aws sts get-caller-identity --query "Account" --output text --region $AwsRegion)
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($accountId)) {
        throw "No se pudo obtener el AccountId de AWS mediante 'aws sts get-caller-identity'."
    }
    $accountId = $accountId.Trim()

    $backendRunnerName  = "ec2-backend-$accountId"
    $frontendRunnerName = "ec2-frontend-$accountId"

    $relInfo = Get-LatestRunnerReleaseInfo
    Write-Host " -> [Runners] Release detectado de actions/runner: v$($relInfo.Version) | Instancia: $TargetInstanceId" -ForegroundColor Cyan

    # 1. Esperar a que la instancia tenga SSM Online y bootstrap completo
    $waitTimer = [System.Diagnostics.Stopwatch]::StartNew()
    Wait-InstanceReadyForRunners -TargetInstanceId $TargetInstanceId -AwsRegion $AwsRegion
    $waitTimer.Stop()

    # 2. Registrar y confirmar Runner de Backend
    $backTimer = [System.Diagnostics.Stopwatch]::StartNew()
    Register-GitHubRunner `
        -TargetInstanceId $TargetInstanceId `
        -Repo $BackRepo `
        -Folder $BackFolder `
        -RunnerName $backendRunnerName `
        -OrgName $OrgName `
        -Label $Label `
        -RunnerVersion $relInfo.Version `
        -RunnerSha256 $relInfo.Sha256 `
        -AwsRegion $AwsRegion `
        -ForceReconfig:($ForceReconfig -or $Force)
    [void](Confirm-RunnerOnline -Repo $BackRepo -RunnerName $backendRunnerName -OrgName $OrgName -ExpectedLabel $Label)
    $backTimer.Stop()

    # 3. Registrar y confirmar Runner de Frontend
    $frontTimer = [System.Diagnostics.Stopwatch]::StartNew()
    Register-GitHubRunner `
        -TargetInstanceId $TargetInstanceId `
        -Repo $FrontRepo `
        -Folder $FrontFolder `
        -RunnerName $frontendRunnerName `
        -OrgName $OrgName `
        -Label $Label `
        -RunnerVersion $relInfo.Version `
        -RunnerSha256 $relInfo.Sha256 `
        -AwsRegion $AwsRegion `
        -ForceReconfig:($ForceReconfig -or $Force)
    [void](Confirm-RunnerOnline -Repo $FrontRepo -RunnerName $frontendRunnerName -OrgName $OrgName -ExpectedLabel $Label)
    $frontTimer.Stop()

    $totalTimer.Stop()

    $timings = @(
        [PSCustomObject]@{ Fase = "Wait-InstanceReadyForRunners"; Destino = $TargetInstanceId;   Duracion = $waitTimer.Elapsed.ToString("mm\:ss\.fff") }
        [PSCustomObject]@{ Fase = "Runner Backend ($backendRunnerName)";   Destino = "$OrgName/$BackRepo";  Duracion = $backTimer.Elapsed.ToString("mm\:ss\.fff") }
        [PSCustomObject]@{ Fase = "Runner Frontend ($frontendRunnerName)"; Destino = "$OrgName/$FrontRepo"; Duracion = $frontTimer.Elapsed.ToString("mm\:ss\.fff") }
        [PSCustomObject]@{ Fase = "Total Register-AllRunners";             Destino = "Ambos Runners";       Duracion = $totalTimer.Elapsed.ToString("mm\:ss\.fff") }
    )

    Write-Host "`n -> [Runners] Tiempos de registro de GitHub Actions Runners:" -ForegroundColor Cyan
    $timings | Format-Table -AutoSize | Out-Host
    return $totalTimer.Elapsed
}

function Remove-GitHubRunners {
    param(
        [string]$OrgName = $Org,
        [string]$BackRepo = $BackendRepo,
        [string]$FrontRepo = $FrontendRepo,
        [string]$AwsRegion = $Region
    )

    $accountId = (aws sts get-caller-identity --query "Account" --output text --region $AwsRegion)
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($accountId)) {
        throw "No se pudo obtener el AccountId de AWS mediante 'aws sts get-caller-identity'."
    }
    $accountId = $accountId.Trim()

    $targets = @(
        @{ Repo = $BackRepo;  RunnerName = "ec2-backend-$accountId" }
        @{ Repo = $FrontRepo; RunnerName = "ec2-frontend-$accountId" }
    )

    foreach ($t in $targets) {
        $repoFull   = "$OrgName/$($t.Repo)"
        $targetName = $t.RunnerName

        $PrevEA = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        $raw = gh api "repos/$repoFull/actions/runners" 2>$null
        $listCode = $LASTEXITCODE
        $ErrorActionPreference = $PrevEA

        if ($listCode -ne 0 -or [string]::IsNullOrWhiteSpace($raw)) {
            throw "No se pudo listar los runners de '$repoFull' mediante 'gh api'."
        }

        $data = $raw | ConvertFrom-Json
        $matches = @($data.runners) | Where-Object { $_.name -eq $targetName }

        if (-not $matches -or $matches.Count -eq 0) {
            Write-Host " -> [Runners] El runner '$targetName' no existe en '$repoFull' (nada que eliminar)." -ForegroundColor Gray
            continue
        }

        foreach ($runner in $matches) {
            Write-Host " -> [Runners] Eliminando runner '$($runner.name)' (ID: $($runner.id), status: $($runner.status)) de '$repoFull'..." -ForegroundColor Cyan
            $PrevEA = $ErrorActionPreference
            $ErrorActionPreference = "Continue"
            $null = gh api -X DELETE "repos/$repoFull/actions/runners/$($runner.id)" 2>$null
            $delCode = $LASTEXITCODE
            $ErrorActionPreference = $PrevEA

            if ($delCode -ne 0) {
                throw "Fallo la eliminacion del runner '$($runner.name)' (ID: $($runner.id)) en '$repoFull'."
            }
            Write-Host " -> [Runners] Runner '$($runner.name)' (ID: $($runner.id)) eliminado de '$repoFull'." -ForegroundColor Green
        }
    }
}

# Ejecucion directa solo cuando se invoca con -Action
if (-not [string]::IsNullOrWhiteSpace($Action)) {
    $ErrorActionPreference = "Stop"
    switch ($Action) {
        "TestAccess" {
            [void](Test-GitHubRunnerAccess -OrgName $Org -Repos @($BackendRepo, $FrontendRepo))
            Write-Host "Acceso y permisos admin en GitHub verificados para '$Org/$BackendRepo' y '$Org/$FrontendRepo'." -ForegroundColor Green
        }
        "Register" {
            [void](Test-GitHubRunnerAccess -OrgName $Org -Repos @($BackendRepo, $FrontendRepo))
            [void](Register-AllRunners -TargetInstanceId $InstanceId -AwsRegion $Region -ForceReconfig:$Force)
        }
        "RemoveRunners" {
            [void](Test-GitHubRunnerAccess -OrgName $Org -Repos @($BackendRepo, $FrontendRepo))
            Remove-GitHubRunners -OrgName $Org -BackRepo $BackendRepo -FrontRepo $FrontendRepo -AwsRegion $Region
        }
        "Status" {
            [void](Test-GitHubRunnerAccess -OrgName $Org -Repos @($BackendRepo, $FrontendRepo))
            $statusRows = Get-GitHubRunnersStatus -OrgName $Org -Repos @($BackendRepo, $FrontendRepo)
            if ($statusRows) {
                $statusRows | Format-Table -AutoSize | Out-Host
            } else {
                Write-Host "No hay runners registrados actualmente en '$Org/$BackendRepo' ni '$Org/$FrontendRepo'." -ForegroundColor Yellow
            }
        }
        "ValidateScript" {
            $testToken = "TOKEN_DE_PRUEBA_123"
            $cmds = Get-RunnerRemoteCommands `
                -Folder 'C:\actions-runner' `
                -RepoUrl 'https://github.com/GeneracionDorada-PUCP/backend_project' `
                -RunnerName 'ec2-backend-000000000000' `
                -Label 'prod-gd' `
                -RunnerVersion '2.999.0' `
                -ExpectedSha256 '' `
                -ForceReconfig $false `
                -RegToken $testToken

            $scriptText = $cmds -join [Environment]::NewLine
            $failures   = @()

            # (a) Validar con Parser::ParseInput
            $tokens = $null
            $parseErrors = $null
            [void][System.Management.Automation.Language.Parser]::ParseInput($scriptText, [ref]$tokens, [ref]$parseErrors)
            if ($parseErrors -and $parseErrors.Count -gt 0) {
                foreach ($err in $parseErrors) {
                    $failures += "Error de sintaxis en linea $($err.Extent.StartLineNumber): $($err.Message)"
                }
            }

            # (b) Verificar asignaciones remotas exactas e imprimirlas con el token enmascarado como ***
            $expectedAssignments = @(
                '$Folder = ''C:\actions-runner''',
                '$RepoUrl = ''https://github.com/GeneracionDorada-PUCP/backend_project''',
                '$RunnerName = ''ec2-backend-000000000000''',
                '$Label = ''prod-gd''',
                '$RunnerVersion = ''2.999.0''',
                '$ExpectedSha256 = ''''',
                '$ForceReconfig = $false',
                '$RegToken = ''TOKEN_DE_PRUEBA_123'''
            )

            $actualAssignments = @($cmds[4..11])
            Write-Host "Asignaciones remotas generadas (token enmascarado):" -ForegroundColor Cyan
            foreach ($line in $actualAssignments) {
                $maskedLine = $line -replace [regex]::Escape($testToken), "***"
                Write-Host "  $maskedLine"
            }

            for ($i = 0; $i -lt $expectedAssignments.Count; $i++) {
                $exp = $expectedAssignments[$i]
                $act = if ($i -lt $actualAssignments.Count) { $actualAssignments[$i] } else { "<faltante>" }
                if ($act -cne $exp) {
                    $expMasked = $exp -replace [regex]::Escape($testToken), "***"
                    $actMasked = $act -replace [regex]::Escape($testToken), "***"
                    $failures += "Asignacion #$(($i + 1)) no coincide. Esperado: [$expMasked] | Actual: [$actMasked]"
                }
            }

            # (c) Comprobar que 'TOKEN_DE_PRUEBA_123' aparece exactamente 1 sola vez en todo el script
            $tokenOccurrences = ([regex]::Matches($scriptText, [regex]::Escape($testToken))).Count
            if ($tokenOccurrences -ne 1) {
                $failures += "El token de prueba debia aparecer exactamente 1 vez en el script, pero aparecio $tokenOccurrences veces."
            }

            if ($failures.Count -gt 0) {
                Write-Host "FALLO EN VALIDACION:" -ForegroundColor Red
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
