<#
.SYNOPSIS
    Automatizacion del disparo de workflows de despliegue (backend y frontend) en GitHub Actions
    y verificacion Smoke Test HTTPS post-despliegue para "La Generacion Dorada".

.DESCRIPTION
    Puede cargarse mediante dot-sourcing (. .\scripts\pipelines.ps1) sin ejecutar logica suelta,
    o ejecutarse directamente pasando -Action (TestAccess | SelfTest | Run).

    Requiere PowerShell 7+ y GitHub CLI ('gh') autenticado.
#>

param(
    [ValidateSet("", "TestAccess", "SelfTest", "Run")]
    [string]$Action = "",
    [string]$Org = "GeneracionDorada-PUCP",
    [string]$BackendRepo = "backend_project",
    [string]$FrontendRepo = "frontend_project",
    [string]$WorkflowName = "deploy.yml",
    [string]$Branch = "main",
    [string]$Domain = "",
    [int]$ExpectedRootCode = 200,
    [int]$ExpectedApiCode = 401,
    [string]$ApiSmokePath = "/api/docentes",
    [int]$PipelineTimeoutMinutes = 20,
    [int]$SmokeTimeoutMinutes = 5
)

function Test-PipelinesAccess {
    param(
        [string]$OrgName = $Org,
        [string[]]$Repos = @($BackendRepo, $FrontendRepo),
        [string]$Workflow = $WorkflowName,
        [string]$RefBranch = $Branch
    )

    $ghCmd = Get-Command gh -ErrorAction SilentlyContinue
    if ($null -eq $ghCmd) {
        throw "No se encontro GitHub CLI ('gh') en el PATH. Instalalo antes de usar -Pipelines."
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
        $endpoint = "repos/$OrgName/$repo/contents/.github/workflows/${Workflow}?ref=$RefBranch"
        $PrevEA = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        $workflowRaw = (gh api -H "Accept: application/vnd.github.raw" $endpoint 2>$null) | Out-String
        $apiCode = $LASTEXITCODE
        $ErrorActionPreference = $PrevEA

        if ($apiCode -ne 0 -or [string]::IsNullOrWhiteSpace($workflowRaw)) {
            throw "No se pudo leer '.github/workflows/$Workflow' en la rama '$RefBranch' de '$OrgName/$repo'."
        }

        if ($workflowRaw -notmatch '(?m)^\s*workflow_dispatch\s*:|\bworkflow_dispatch\b') {
            throw "El archivo '.github/workflows/$Workflow' en '$OrgName/$repo' (rama '$RefBranch') no contiene el disparador 'workflow_dispatch'."
        }
    }

    return $true
}

function Select-DispatchedRun {
    param(
        [AllowNull()][AllowEmptyCollection()][object[]]$Runs,
        [Parameter(Mandatory = $true)][datetime]$DispatchedAt,
        [int]$ToleranceSeconds = 15
    )

    if ($null -eq $Runs -or $Runs.Count -eq 0) {
        return $null
    }

    $minTimeUtc = $DispatchedAt.ToUniversalTime().AddSeconds(-$ToleranceSeconds)

    $candidates = foreach ($r in $Runs) {
        if ($null -eq $r) { continue }
        if ([string]$r.event -ne "workflow_dispatch") { continue }
        if ($null -eq $r.createdAt -or [string]::IsNullOrWhiteSpace([string]$r.createdAt)) { continue }

        $createdUtc = if ($r.createdAt -is [datetime]) {
            $r.createdAt.ToUniversalTime()
        } else {
            ([datetime]::Parse([string]$r.createdAt, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        }

        if ($createdUtc -ge $minTimeUtc) {
            [PSCustomObject]@{
                Run        = $r
                CreatedUtc = $createdUtc
            }
        }
    }

    if (-not $candidates) {
        return $null
    }

    $selected = @($candidates) | Sort-Object -Property CreatedUtc | Select-Object -First 1
    return $selected.Run
}

function Test-SmokeStatusCodes {
    param(
        [int]$ActualRootCode,
        [int]$ActualApiCode,
        [int]$ExpectedRoot = 200,
        [int]$ExpectedApi = 401
    )

    $rootOk = ($ActualRootCode -eq $ExpectedRoot)
    $apiOk  = ($ActualApiCode -eq $ExpectedApi)

    return [PSCustomObject]@{
        Passed      = ($rootOk -and $apiOk)
        RootMatched = $rootOk
        ApiMatched  = $apiOk
    }
}

function Invoke-DeployPipeline {
    param(
        [Parameter(Mandatory = $true)][string]$Repo,
        [string]$OrgName = $Org,
        [string]$Workflow = $WorkflowName,
        [string]$RefBranch = $Branch,
        [int]$TimeoutMinutes = $PipelineTimeoutMinutes
    )

    $fullRepo      = "$OrgName/$Repo"
    $pipelineTimer = [System.Diagnostics.Stopwatch]::StartNew()
    $dispatchTime  = (Get-Date).ToUniversalTime()

    Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [Pipeline] Disparando '$Workflow' (rama '$RefBranch') en '$fullRepo'..." -ForegroundColor Cyan

    $PrevEA = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    $runTriggerOut = (gh workflow run $Workflow --ref $RefBranch -R $fullRepo 2>&1) | Out-String
    $triggerCode   = $LASTEXITCODE
    $ErrorActionPreference = $PrevEA

    if ($triggerCode -ne 0) {
        throw "Fallo al disparar el workflow '$Workflow' en '$fullRepo': $($runTriggerOut.Trim())"
    }

    # 1. Sondear gh run list cada 5 s (timeout 2 min) hasta detectar el run disparado
    $detectDeadline = (Get-Date).AddMinutes(2)
    $matchedRun     = $null

    while ((Get-Date) -lt $detectDeadline) {
        Start-Sleep -Seconds 5
        $PrevEA = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        $listRaw = gh run list `
            --workflow $Workflow `
            --branch $RefBranch `
            --event workflow_dispatch `
            -R $fullRepo `
            --json "databaseId,event,status,conclusion,createdAt" `
            --limit 10 2>$null
        $listCode = $LASTEXITCODE
        $ErrorActionPreference = $PrevEA

        if ($listCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($listRaw)) {
            $runsList   = @($listRaw | ConvertFrom-Json)
            $matchedRun = Select-DispatchedRun -Runs $runsList -DispatchedAt $dispatchTime
            if ($null -ne $matchedRun) {
                break
            }
        }
    }

    if ($null -eq $matchedRun) {
        throw "Timeout de 2 minutos: no se detecto ningun run nuevo de '$Workflow' (workflow_dispatch) en '$fullRepo'."
    }

    $runId      = $matchedRun.databaseId
    $lastStatus = ""
    $queuedSince = Get-Date
    $queuedWarned = $false
    $runDeadline = (Get-Date).AddMinutes($TimeoutMinutes)

    Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [Pipeline] Run detectado en '$fullRepo': ID = $runId (estado inicial: $($matchedRun.status))" -ForegroundColor Green
    $lastStatus = [string]$matchedRun.status

    while ((Get-Date) -lt $runDeadline) {
        $PrevEA = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        $viewRaw = gh run view $runId -R $fullRepo --json "status,conclusion" 2>$null
        $viewCode = $LASTEXITCODE
        $ErrorActionPreference = $PrevEA

        if ($viewCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($viewRaw)) {
            $viewObj       = $viewRaw | ConvertFrom-Json
            $currentStatus = [string]$viewObj.status
            $conclusion    = [string]$viewObj.conclusion

            if ($currentStatus -ne $lastStatus) {
                Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [Pipeline] '$fullRepo' (Run $runId) cambio de estado: $lastStatus -> $currentStatus" -ForegroundColor Cyan
                $lastStatus = $currentStatus
            }

            if ($currentStatus -eq "queued") {
                $queuedMinutes = ((Get-Date) - $queuedSince).TotalMinutes
                if ($queuedMinutes -ge 5 -and (-not $queuedWarned)) {
                    Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [AVISO] El run $runId de '$fullRepo' lleva mas de 5 minutos en estado 'queued'. Probablemente no hay ningun self-hosted runner en linea con los labels requeridos. Se seguira esperando..." -ForegroundColor Yellow
                    $queuedWarned = $true
                }
            }

            if ($currentStatus -eq "completed") {
                $pipelineTimer.Stop()
                if ($conclusion -ne "success") {
                    Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [ERROR] El run $runId en '$fullRepo' concluyo con '$conclusion'. Ultimas 60 lineas de --log-failed:" -ForegroundColor Red
                    $PrevEA = $ErrorActionPreference
                    $ErrorActionPreference = "Continue"
                    $failedLogs = gh run view $runId -R $fullRepo --log-failed 2>&1
                    $ErrorActionPreference = $PrevEA
                    if ($failedLogs) {
                        $failedLogs | Select-Object -Last 60 | ForEach-Object { Write-Host "  $_" -ForegroundColor Red }
                    }
                    throw "El workflow '$Workflow' en '$fullRepo' (Run $runId) fallo con conclusion '$conclusion'."
                }

                Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [Pipeline] '$fullRepo' (Run $runId) completado con SUCCESS en $($pipelineTimer.Elapsed.ToString('mm\:ss\.fff'))." -ForegroundColor Green
                return $pipelineTimer.Elapsed
            }
        }

        Start-Sleep -Seconds 15
    }

    throw "Timeout de $TimeoutMinutes minutos excedido esperando a que finalice el run $runId en '$fullRepo' (ultimo estado: $lastStatus)."
}

function Test-DeploymentSmoke {
    param(
        [Parameter(Mandatory = $true)][string]$TargetDomain,
        [int]$ExpectedRoot = $ExpectedRootCode,
        [int]$ExpectedApi = $ExpectedApiCode,
        [string]$ApiPath = $ApiSmokePath,
        [int]$TimeoutMinutes = $SmokeTimeoutMinutes
    )

    $cleanDomain = ($TargetDomain.Trim() -replace '^https?://', '').TrimEnd('/')
    if ([string]::IsNullOrWhiteSpace($cleanDomain)) {
        throw "Test-DeploymentSmoke requiere un nombre de dominio valido."
    }
    if (-not $ApiPath.StartsWith('/')) {
        $ApiPath = "/$ApiPath"
    }

    $rootUrl = "https://$cleanDomain/"
    $apiUrl  = "https://$cleanDomain$ApiPath"

    $smokeTimer = [System.Diagnostics.Stopwatch]::StartNew()
    $deadline   = (Get-Date).AddMinutes($TimeoutMinutes)
    $lastRoot   = 0
    $lastApi    = 0

    Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [Smoke] Verificando respuestas HTTPS en '$cleanDomain' (/ -> $ExpectedRoot, $ApiPath -> $ExpectedApi) (timeout: $TimeoutMinutes min)..." -ForegroundColor Cyan

    while ((Get-Date) -lt $deadline) {
        $lastRoot = 0
        $lastApi  = 0

        try {
            $rResp = Invoke-WebRequest -Uri $rootUrl -Method GET -SkipHttpErrorCheck -MaximumRedirection 5 -TimeoutSec 10 -ErrorAction Stop
            $lastRoot = [int]$rResp.StatusCode
        } catch {
            $lastRoot = 0
        }

        try {
            $aResp = Invoke-WebRequest -Uri $apiUrl -Method GET -SkipHttpErrorCheck -MaximumRedirection 5 -TimeoutSec 10 -ErrorAction Stop
            $lastApi = [int]$aResp.StatusCode
        } catch {
            $lastApi = 0
        }

        $eval = Test-SmokeStatusCodes -ActualRootCode $lastRoot -ActualApiCode $lastApi -ExpectedRoot $ExpectedRoot -ExpectedApi $ExpectedApi
        Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [Smoke] HTTP / = $lastRoot (esperado $ExpectedRoot) | HTTP $ApiPath = $lastApi (esperado $ExpectedApi)" -ForegroundColor $(if ($eval.Passed) { "Green" } else { "Gray" })

        if ($eval.Passed) {
            $smokeTimer.Stop()
            Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [Smoke] Verificacion HTTPS exitosa en $($smokeTimer.Elapsed.ToString('mm\:ss\.fff'))." -ForegroundColor Green
            return $smokeTimer.Elapsed
        }

        Start-Sleep -Seconds 15
    }

    throw "Smoke Test fallido tras $TimeoutMinutes minutos en '$cleanDomain': ultimo codigo en '/' = $lastRoot (esperado $ExpectedRoot), ultimo codigo en '$ApiPath' = $lastApi (esperado $ExpectedApi)."
}

function Invoke-AllPipelines {
    param(
        [string]$TargetDomain = $Domain,
        [string]$OrgName = $Org,
        [string]$BackRepo = $BackendRepo,
        [string]$FrontRepo = $FrontendRepo,
        [string]$Workflow = $WorkflowName,
        [string]$RefBranch = $Branch,
        [int]$ExpectedRoot = $ExpectedRootCode,
        [int]$ExpectedApi = $ExpectedApiCode,
        [string]$ApiPath = $ApiSmokePath,
        [int]$PipelineTimeoutMin = $PipelineTimeoutMinutes,
        [int]$SmokeTimeoutMin = $SmokeTimeoutMinutes
    )

    $totalTimer = [System.Diagnostics.Stopwatch]::StartNew()

    # 1. Pipeline de Backend
    $backElapsed = Invoke-DeployPipeline `
        -Repo $BackRepo `
        -OrgName $OrgName `
        -Workflow $Workflow `
        -RefBranch $RefBranch `
        -TimeoutMinutes $PipelineTimeoutMin

    # 2. Pipeline de Frontend
    $frontElapsed = Invoke-DeployPipeline `
        -Repo $FrontRepo `
        -OrgName $OrgName `
        -Workflow $Workflow `
        -RefBranch $RefBranch `
        -TimeoutMinutes $PipelineTimeoutMin

    # 3. Smoke Test HTTPS (si hay dominio disponible)
    $smokeElapsedStr = "SKIPPED (NO_DOMAIN)"
    if (-not [string]::IsNullOrWhiteSpace($TargetDomain)) {
        $smokeElapsed = Test-DeploymentSmoke `
            -TargetDomain $TargetDomain `
            -ExpectedRoot $ExpectedRoot `
            -ExpectedApi $ExpectedApi `
            -ApiPath $ApiPath `
            -TimeoutMinutes $SmokeTimeoutMin
        $smokeElapsedStr = $smokeElapsed.ToString("mm\:ss\.fff")
    } else {
        Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [AVISO] No se especifico -Domain ni se activo -Cloudflare: se omite Test-DeploymentSmoke." -ForegroundColor Yellow
    }

    $totalTimer.Stop()

    $table = @(
        [PSCustomObject]@{ Fase = "Pipeline Backend ($OrgName/$BackRepo)";   Resultado = "SUCCESS";                                                             Duracion = $backElapsed.ToString("mm\:ss\.fff") }
        [PSCustomObject]@{ Fase = "Pipeline Frontend ($OrgName/$FrontRepo)"; Resultado = "SUCCESS";                                                             Duracion = $frontElapsed.ToString("mm\:ss\.fff") }
        [PSCustomObject]@{ Fase = "Smoke Test HTTPS";                        Resultado = if ($smokeElapsedStr -like "SKIPPED*") { "SKIPPED" } else { "PASSED" }; Duracion = $smokeElapsedStr }
        [PSCustomObject]@{ Fase = "Total Invoke-AllPipelines";               Resultado = "COMPLETED";                                                           Duracion = $totalTimer.Elapsed.ToString("mm\:ss\.fff") }
    )

    Write-Host "`n -> [Pipelines] Resumen de tiempos de despliegue de aplicaciones:" -ForegroundColor Cyan
    $table | Format-Table -AutoSize | Out-Host

    return [PSCustomObject]@{
        BackendDuration  = $backElapsed.ToString("hh\:mm\:ss\.fff")
        FrontendDuration = $frontElapsed.ToString("hh\:mm\:ss\.fff")
        SmokeDuration    = $smokeElapsedStr
        TotalDuration    = $totalTimer.Elapsed.ToString("hh\:mm\:ss\.fff")
    }
}

# Ejecucion directa solo cuando se invoca con -Action
if (-not [string]::IsNullOrWhiteSpace($Action)) {
    $ErrorActionPreference = "Stop"
    switch ($Action) {
        "TestAccess" {
            [void](Test-PipelinesAccess -OrgName $Org -Repos @($BackendRepo, $FrontendRepo) -Workflow $WorkflowName -RefBranch $Branch)
            Write-Host "Acceso a GitHub y disparador 'workflow_dispatch' en '$WorkflowName' (rama '$Branch') verificados para '$Org/$BackendRepo' y '$Org/$FrontendRepo'." -ForegroundColor Green
        }
        "Run" {
            [void](Test-PipelinesAccess -OrgName $Org -Repos @($BackendRepo, $FrontendRepo) -Workflow $WorkflowName -RefBranch $Branch)
            [void](Invoke-AllPipelines -TargetDomain $Domain -OrgName $Org -BackRepo $BackendRepo -FrontRepo $FrontendRepo -Workflow $WorkflowName -RefBranch $Branch)
        }
        "SelfTest" {
            $failures = @()
            $baseTime = [datetime]::Parse("2026-11-22T18:00:00Z").ToUniversalTime()

            # Caso 1: Run anterior al disparo (> 15 s antes) debe ser ignorado
            $oldRuns = @(
                [PSCustomObject]@{ databaseId = 1001; event = "workflow_dispatch"; createdAt = "2026-11-22T17:59:10Z"; status = "completed"; conclusion = "success" }
            )
            if ($null -ne (Select-DispatchedRun -Runs $oldRuns -DispatchedAt $baseTime)) {
                $failures += "Caso 1 fallo: Select-DispatchedRun selecciono un run anterior a la ventana de tolerancia (-15s)."
            }

            # Caso 2: Run de otro evento (push) aunque tenga hora reciente debe ser ignorado
            $pushRuns = @(
                [PSCustomObject]@{ databaseId = 1002; event = "push"; createdAt = "2026-11-22T18:00:03Z"; status = "in_progress"; conclusion = $null }
            )
            if ($null -ne (Select-DispatchedRun -Runs $pushRuns -DispatchedAt $baseTime)) {
                $failures += "Caso 2 fallo: Select-DispatchedRun selecciono un run con event != 'workflow_dispatch'."
            }

            # Caso 3: Varios candidatos validos -> debe elegir el mas antiguo con createdAt >= (DispatchedAt - 15s)
            $multiRuns = @(
                [PSCustomObject]@{ databaseId = 1005; event = "workflow_dispatch"; createdAt = "2026-11-22T18:00:25Z"; status = "queued"; conclusion = $null }
                [PSCustomObject]@{ databaseId = 1004; event = "workflow_dispatch"; createdAt = "2026-11-22T17:59:50Z"; status = "in_progress"; conclusion = $null }
                [PSCustomObject]@{ databaseId = 1003; event = "workflow_dispatch"; createdAt = "2026-11-22T17:58:00Z"; status = "completed"; conclusion = "success" }
            )
            $picked = Select-DispatchedRun -Runs $multiRuns -DispatchedAt $baseTime
            if ($null -eq $picked -or $picked.databaseId -ne 1004) {
                $pickedId = if ($null -ne $picked) { $picked.databaseId } else { "null" }
                $failures += "Caso 3 fallo: Se esperaba databaseId=1004 (el mas antiguo dentro de la ventana), pero se obtuvo $pickedId."
            }

            # Caso 4: Lista vacia -> debe devolver $null
            if ($null -ne (Select-DispatchedRun -Runs @() -DispatchedAt $baseTime)) {
                $failures += "Caso 4 fallo: Lista vacia no devolvio `$null."
            }

            # Caso 5: Evaluacion pura de codigos HTTP del Smoke Test
            $smokeOk   = Test-SmokeStatusCodes -ActualRootCode 200 -ActualApiCode 401 -ExpectedRoot 200 -ExpectedApi 401
            $smokeFail = Test-SmokeStatusCodes -ActualRootCode 200 -ActualApiCode 502 -ExpectedRoot 200 -ExpectedApi 401
            if (-not $smokeOk.Passed) {
                $failures += "Caso 5a fallo: Test-SmokeStatusCodes (200, 401) debio devolver Passed=true."
            }
            if ($smokeFail.Passed -or (-not $smokeFail.RootMatched) -or $smokeFail.ApiMatched) {
                $failures += "Caso 5b fallo: Test-SmokeStatusCodes (200, 502) no reporto correctamente el fallo en ApiMatched."
            }

            if ($failures.Count -gt 0) {
                Write-Host "FALLO EN SELFTEST:" -ForegroundColor Red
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
