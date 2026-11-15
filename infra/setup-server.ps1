#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Script de aprovisionamiento automatizado para el servidor EC2 Windows Server 2022 (app-srv-01).
    Proyecto: Sistema de Informacion Web - La Generacion Dorada.

.DESCRIPTION
    Ejecuta de forma secuencial y desatendida:
    1. Creacion de la estructura de directorios (C:\apps\backend, C:\Apache24\htdocs, C:\nssm).
    2. Instalacion silenciosa de Node.js 24 LTS (x64).
    3. Instalacion de prerrequisito Visual C++ Redistributable x64 (requerido por Apache Lounge).
    4. Descarga, extraccion, configuracion (mod_rewrite, mod_proxy, SPA y /api) e instalacion
       como servicio de Apache HTTP Server 2.4.
    5. Descarga de NSSM y registro del servicio de Windows 'NodeBackend' con redireccion de logs
       a C:\apps\backend\app.log.
#>

$ErrorActionPreference = "Stop"
# Desactivar la barra de progreso acelera drasticamente Invoke-WebRequest en Windows Server
$ProgressPreference = "SilentlyContinue"
# Forzar TLS 1.2+ para descargas HTTPS seguras
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

Write-Host "=================================================================" -ForegroundColor Cyan
Write-Host " INICIANDO CONFIGURACION AUTOMATIZADA DE APP-SRV-01 (WINDOWS)    " -ForegroundColor Cyan
Write-Host "=================================================================" -ForegroundColor Cyan

# =====================================================================
# 0. ESTRUCTURA DE CARPETAS BASE
# =====================================================================
Write-Host "`n[1/5] Creando estructura de directorios..." -ForegroundColor Yellow

$TempDir    = "C:\temp\installers"
$BackendDir = "C:\apps\backend"
$ApacheDir  = "C:\Apache24"
$HtdocsDir  = "C:\Apache24\htdocs"
$NssmDir    = "C:\nssm"

New-Item -ItemType Directory -Path $TempDir -Force | Out-Null
New-Item -ItemType Directory -Path $BackendDir -Force | Out-Null
New-Item -ItemType Directory -Path $NssmDir -Force | Out-Null

Write-Host " -> Directorios base creados correctamente." -ForegroundColor Green

# =====================================================================
# 1. INSTALACION DE NODE.JS 24 LTS
# =====================================================================
Write-Host "`n[2/5] Descargando e instalando Node.js 24 LTS..." -ForegroundColor Yellow

$NodeMsiPath = Join-Path $TempDir "node-v24-x64.msi"

# Obtener dinamicamente el nombre exacto del ultimo instalador .msi de la rama v24.x
try {
    $ShaSumsContent = (Invoke-WebRequest -Uri "https://nodejs.org/dist/latest-v24.x/SHASUMS256.txt" -UseBasicParsing).Content
    if ($ShaSumsContent -match "(node-v24\.\d+\.\d+-x64\.msi)") {
        $NodeFileName = $Matches[1]
        $NodeUrl = "https://nodejs.org/dist/latest-v24.x/$NodeFileName"
    } else {
        throw "No se encontro el patron MSI en SHASUMS256.txt"
    }
} catch {
    # URL de respaldo directa de la rama 24
    $NodeUrl = "https://nodejs.org/dist/v24.0.0/node-v24.0.0-x64.msi"
}

Write-Host " -> Descargando desde: $NodeUrl"
Invoke-WebRequest -Uri $NodeUrl -OutFile $NodeMsiPath -UseBasicParsing

Write-Host " -> Ejecutando instalador silencioso de Node.js..."
Start-Process -FilePath "msiexec.exe" -ArgumentList "/i `"$NodeMsiPath`" /qn /norestart" -Wait -NoNewWindow
Start-Sleep -Seconds 5

# Actualizar variable PATH en la sesion actual de PowerShell
$env:Path = [System.Environment]::GetEnvironmentVariable("Path", "Machine") + ";" + [System.Environment]::GetEnvironmentVariable("Path", "User")

$NodeExe = "C:\Program Files\nodejs\node.exe"
if (Test-Path $NodeExe) {
    $NodeVersion = & $NodeExe -v
    Write-Host " -> Node.js instalado correctamente (Version: $NodeVersion)." -ForegroundColor Green
} else {
    throw "Error critico: No se encontro node.exe en $NodeExe tras la instalacion."
}

# =====================================================================
# 2. INSTALACION Y CONFIGURACION DE APACHE HTTP SERVER 2.4
# =====================================================================
Write-Host "`n[3/5] Instalando y configurando Apache 2.4 (win64)..." -ForegroundColor Yellow

# 2.1 Instalar Visual C++ Redistributable 2015-2022 x64 (Requisito de Apache Lounge VS17)
$VcRedistPath = Join-Path $TempDir "vc_redist.x64.exe"
Write-Host " -> Instalando prerrequisito Microsoft Visual C++ Redistributable x64..."
Invoke-WebRequest -Uri "https://aka.ms/vs/17/release/vc_redist.x64.exe" -OutFile $VcRedistPath -UseBasicParsing
Start-Process -FilePath $VcRedistPath -ArgumentList "/install /quiet /norestart" -Wait -NoNewWindow
Start-Sleep -Seconds 3

# 2.2 Descargar el ZIP de Apache Lounge (win64 VS17)
$ApacheZipPath = Join-Path $TempDir "apache24.zip"
$BrowserAgent  = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"

Write-Host " -> Obteniendo enlace oficial de Apache Lounge (win64 VS17)..."
$DownloadPage = (Invoke-WebRequest -Uri "https://www.apachelounge.com/download/" -UserAgent $BrowserAgent -UseBasicParsing).Content
if ($DownloadPage -match "(/download/VS17/binaries/httpd-2\.4\.\d+-\d+-win64-VS17\.zip)") {
    $ApacheUrl = "https://www.apachelounge.com" + $Matches[1]
} else {
    throw "No se pudo detectar automaticamente el ZIP de Apache Lounge en la pagina de descargas."
}

Write-Host " -> Descargando Apache desde: $ApacheUrl"
Invoke-WebRequest -Uri $ApacheUrl -OutFile $ApacheZipPath -UserAgent $BrowserAgent -UseBasicParsing

# 2.3 Extraer en C:\ (el ZIP ya contiene la carpeta raiz 'Apache24')
Write-Host " -> Extrayendo Apache en C:\Apache24..."
Expand-Archive -Path $ApacheZipPath -DestinationPath "C:\" -Force
Start-Sleep -Seconds 3

# Asegurar que exista C:\Apache24\htdocs
if (-not (Test-Path $HtdocsDir)) {
    New-Item -ItemType Directory -Path $HtdocsDir -Force | Out-Null
}

# 2.4 Modificar C:\Apache24\conf\httpd.conf
$HttpdConfPath = "C:\Apache24\conf\httpd.conf"
Write-Host " -> Configurando $HttpdConfPath (mod_rewrite, mod_proxy, SPA y /api)..."

# Hacer backup del archivo original
Copy-Item -Path $HttpdConfPath -Destination "$HttpdConfPath.bak" -Force

$ConfContent = Get-Content -Path $HttpdConfPath -Raw

# a) Definir ServerName para evitar advertencias AH00558 al iniciar el servicio
$ConfContent = $ConfContent -replace '(?m)^#?ServerName\s+www\.example\.com:80', 'ServerName localhost:80'

# b) Descomentar modulos requeridos (rewrite, proxy y proxy_http)
$ConfContent = $ConfContent -replace '(?m)^#\s*(LoadModule\s+rewrite_module\s+modules/mod_rewrite\.so)', '$1'
$ConfContent = $ConfContent -replace '(?m)^#\s*(LoadModule\s+proxy_module\s+modules/mod_proxy\.so)', '$1'
$ConfContent = $ConfContent -replace '(?m)^#\s*(LoadModule\s+proxy_http_module\s+modules/mod_proxy_http\.so)', '$1'

# c) Cambiar AllowOverride None por AllowOverride All en el bloque <Directory "${SRVROOT}/htdocs">
$ConfContent = [regex]::Replace(
    $ConfContent,
    '(<Directory "\$\{SRVROOT\}/htdocs">[\s\S]*?)AllowOverride None',
    '$1AllowOverride All'
)

# d) Anadir reglas de SPA en C:/Apache24/htdocs y Proxy Inverso (/api -> localhost:3000/api)
#    (Solo se agrega si no fue agregado previamente para que el script sea idempotente)
if ($ConfContent -notmatch "ProxyPass /api http://localhost:3000/api") {
    $CustomApacheConfig = @"

# =====================================================================
# CONFIGURACION PERSONALIZADA - LA GENERACION DORADA
# =====================================================================

# 1. Reglas para SPA (Vue 3) en C:/Apache24/htdocs
<Directory "C:/Apache24/htdocs">
    Options Indexes FollowSymLinks
    AllowOverride All
    Require all granted

    RewriteEngine On
    RewriteBase /
    RewriteRule ^index\.html$ - [L]
    RewriteCond %{REQUEST_FILENAME} !-f
    RewriteCond %{REQUEST_FILENAME} !-d
    RewriteCond %{REQUEST_URI} !^/api
    RewriteRule ^ index.html [L]
</Directory>

# 2. Proxy Inverso hacia Backend NestJS (Node.js en localhost:3000)
ProxyRequests Off
ProxyPreserveHost On
ProxyPass /api http://localhost:3000/api
ProxyPassReverse /api http://localhost:3000/api
"@
    $ConfContent += $CustomApacheConfig
}

Set-Content -Path $HttpdConfPath -Value $ConfContent -Encoding UTF8

# 2.5 Instalar e iniciar Apache como servicio de Windows
$HttpdExe = "C:\Apache24\bin\httpd.exe"
$ApacheService = Get-Service -Name "Apache2.4" -ErrorAction SilentlyContinue

if (-not $ApacheService) {
    Write-Host " -> Registrando servicio de Windows Apache2.4..."
    & $HttpdExe -k install
    Start-Sleep -Seconds 5
}

# Asegurar que el Firewall de Windows permita trafico entrante en los puertos 80 y 443
if (-not (Get-NetFirewallRule -DisplayName "Apache HTTP 80" -ErrorAction SilentlyContinue)) {
    New-NetFirewallRule -DisplayName "Apache HTTP 80" -Direction Inbound -LocalPort 80 -Protocol TCP -Action Allow | Out-Null
}
if (-not (Get-NetFirewallRule -DisplayName "Apache HTTPS 443" -ErrorAction SilentlyContinue)) {
    New-NetFirewallRule -DisplayName "Apache HTTPS 443" -Direction Inbound -LocalPort 443 -Protocol TCP -Action Allow | Out-Null
}

Write-Host " -> Reiniciando servicio Apache2.4..."
Restart-Service -Name "Apache2.4" -Force
Start-Sleep -Seconds 3
Write-Host " -> Servicio Apache2.4 en ejecucion." -ForegroundColor Green

# =====================================================================
# 3. INSTALACION DE NSSM Y SERVICIO NODEBACKEND
# =====================================================================
Write-Host "`n[4/5] Descargando NSSM y configurando el servicio NodeBackend..." -ForegroundColor Yellow

$NssmZipPath = Join-Path $TempDir "nssm.zip"
$NssmExePath = Join-Path $NssmDir "nssm.exe"

# Descargar NSSM 2.24 (con fallback a espejo en GitHub si nssm.cc tarda en responder)
try {
    Invoke-WebRequest -Uri "https://nssm.cc/release/nssm-2.24.zip" -OutFile $NssmZipPath -UseBasicParsing -TimeoutSec 30
} catch {
    Write-Host " -> Usando espejo alternativo para NSSM..."
    Invoke-WebRequest -Uri "https://github.com/kirillkovalenko/nssm/releases/download/2.24/nssm-2.24.zip" -OutFile $NssmZipPath -UseBasicParsing
}

$NssmExtractDir = Join-Path $TempDir "nssm_extracted"
Expand-Archive -Path $NssmZipPath -DestinationPath $NssmExtractDir -Force
Start-Sleep -Seconds 2

# Copiar el binario de 64 bits a C:\nssm\nssm.exe
$ExtractedNssmExe = Get-ChildItem -Path $NssmExtractDir -Filter "nssm.exe" -Recurse |
    Where-Object { $_.FullName -match "win64" } |
    Select-Object -First 1

if (-not $ExtractedNssmExe) {
    throw "No se encontro el ejecutable win64\nssm.exe dentro del archivo descargado."
}

Copy-Item -Path $ExtractedNssmExe.FullName -Destination $NssmExePath -Force
Start-Sleep -Seconds 2

# Si el servicio NodeBackend ya existe de una ejecucion previa, detenerlo y eliminarlo para reconfigurar limpio
$ExistingNodeService = Get-Service -Name "NodeBackend" -ErrorAction SilentlyContinue
if ($ExistingNodeService) {
    Write-Host " -> El servicio NodeBackend ya existe. Reconfigurando..."
    & $NssmExePath stop NodeBackend confirm | Out-Null
    Start-Sleep -Seconds 2
    & $NssmExePath remove NodeBackend confirm | Out-Null
    Start-Sleep -Seconds 2
}

$BackendEntryPoint = "C:\apps\backend\dist\main.js"
$BackendLogFile    = "C:\apps\backend\app.log"

Write-Host " -> Registrando servicio 'NodeBackend' con NSSM..."
& $NssmExePath install NodeBackend $NodeExe $BackendEntryPoint
Start-Sleep -Seconds 2

& $NssmExePath set NodeBackend AppDirectory $BackendDir
& $NssmExePath set NodeBackend AppStdout $BackendLogFile
& $NssmExePath set NodeBackend AppStderr $BackendLogFile
# 4 = OPEN_ALWAYS (agrega nuevas lineas al archivo de log sin sobrescribir el historial)
& $NssmExePath set NodeBackend AppStdoutCreationDisposition 4
& $NssmExePath set NodeBackend AppStderrCreationDisposition 4
& $NssmExePath set NodeBackend Start SERVICE_AUTO_START
Start-Sleep -Seconds 2

# Si el codigo compilado ya fue desplegado en C:\apps\backend\dist\main.js, iniciar el servicio de inmediato
if (Test-Path $BackendEntryPoint) {
    Write-Host " -> Iniciando servicio NodeBackend..."
    Start-Service -Name "NodeBackend"
    Start-Sleep -Seconds 3
    Write-Host " -> Servicio NodeBackend iniciado." -ForegroundColor Green
} else {
    Write-Host " -> Servicio NodeBackend registrado y listo (se iniciara al copiar $BackendEntryPoint)." -ForegroundColor Green
}

# =====================================================================
# 4. VERIFICACION FINAL
# =====================================================================
Write-Host "`n[5/5] Verificando estado final..." -ForegroundColor Yellow
Get-Service -Name "Apache2.4", "NodeBackend" -ErrorAction SilentlyContinue | Format-Table Name, Status, StartType -AutoSize

Write-Host "=================================================================" -ForegroundColor Cyan
Write-Host " CONFIGURACION DEL SERVIDOR COMPLETADA EXITOSAMENTE              " -ForegroundColor Cyan
Write-Host "=================================================================" -ForegroundColor Cyan
