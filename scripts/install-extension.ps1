#Requires -Version 5.1
<#
.SYNOPSIS
    Instala el complemento "Thunderbird MCP" en un perfil de Thunderbird y lo deja
    HABILITADO de verdad (no solo presente en la carpeta de extensiones).

.DESCRIPTION
    Un .xpi copiado a mano al perfil queda registrado por Thunderbird como instalación
    foránea (sideload) y se desactiva solo: userDisabled = true, seen = false. El
    complemento aparece en la lista pero su servidor MCP nunca arranca, y el cliente
    solo ve "connection refused".

    Este script reproduce el flujo que sí funciona:

      1. localiza Thunderbird y el perfil activo
      2. cierra Thunderbird
      3. descarga/copia el .xpi a <perfil>\extensions\
      4. abre Thunderbird para que registre el complemento
      5. cierra, hace backup de extensions.json y deja userDisabled=false / seen=true
      6. abre Thunderbird y espera a que aparezca connection.json

    Al final verifica el resultado real, no el estado del archivo.

.PARAMETER XpiPath
    Ruta a un thunderbird-mcp.xpi ya descargado. Si se omite, se descarga del upstream.

.PARAMETER XpiUrl
    URL del .xpi. Por defecto, el del repositorio oficial.

.PARAMETER ProfilePath
    Ruta del perfil de Thunderbird. Si se omite, se detecta el perfil activo.

.PARAMETER AddonId
    ID del complemento. Normalmente no hace falta cambiarlo.

.PARAMETER TimeoutSeconds
    Espera máxima por registro/arranque del complemento en cada fase.

.PARAMETER KeepThunderbirdClosed
    No reabrir Thunderbird al terminar.

.PARAMETER Force
    Vuelve a copiar el .xpi y a habilitar el complemento aunque ya estuviera activo.

.EXAMPLE
    .\install-extension.ps1

.EXAMPLE
    .\install-extension.ps1 -XpiPath "C:\descargas\thunderbird-mcp.xpi"

.EXAMPLE
    .\install-extension.ps1 -KeepThunderbirdClosed -Force
#>
[CmdletBinding()]
param(
    [string]$XpiPath,
    [string]$XpiUrl = 'https://raw.githubusercontent.com/TKasperczyk/thunderbird-mcp/main/dist/thunderbird-mcp.xpi',
    [string]$ProfilePath,
    [string]$AddonId = 'thunderbird-mcp@tkasperczyk.dev',
    [int]$TimeoutSeconds = 120,
    [switch]$KeepThunderbirdClosed,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$script:Warnings = New-Object System.Collections.Generic.List[string]

function Write-Step { param([string]$Message) Write-Host "`n>- $Message" -ForegroundColor Cyan }
function Write-Ok   { param([string]$Message) Write-Host "  OK  $Message" -ForegroundColor Green }
function Write-Warn { param([string]$Message) Write-Host "  !   $Message" -ForegroundColor Yellow; $script:Warnings.Add($Message) }
function Write-Fail { param([string]$Message) Write-Host "  X   $Message" -ForegroundColor Red }

function Get-ThunderbirdExe {
    $candidates = @(
        (Join-Path $env:ProgramFiles 'Mozilla Thunderbird\thunderbird.exe')
        if (${env:ProgramFiles(x86)}) { Join-Path ${env:ProgramFiles(x86)} 'Mozilla Thunderbird\thunderbird.exe' }
        (Join-Path $env:LOCALAPPDATA 'Mozilla Thunderbird\thunderbird.exe')
    )
    foreach ($candidate in $candidates) {
        if ($candidate -and (Test-Path $candidate)) { return $candidate }
    }
    foreach ($key in @('HKLM:\SOFTWARE\Mozilla\Thunderbird', 'HKLM:\SOFTWARE\WOW6432Node\Mozilla\Thunderbird')) {
        if (Test-Path $key) {
            $main = (Get-ItemProperty $key -ErrorAction SilentlyContinue).Main
            if ($main) {
                $exe = Join-Path $main 'thunderbird.exe'
                if (Test-Path $exe) { return $exe }
            }
        }
    }
    return $null
}

function Get-ActiveProfilePath {
    $root = Join-Path $env:APPDATA 'Thunderbird'
    if (-not (Test-Path $root)) { throw "No existe $root. ¿Está Thunderbird instalado para este usuario?" }

    # installs.ini apunta al perfil que usa esta instalación (el que se abre por defecto).
    $installsIni = Join-Path $root 'installs.ini'
    if (Test-Path $installsIni) {
        $lines = Get-Content $installsIni
        foreach ($line in $lines) {
            if ($line -match '^Default=(.+)$') {
                $relative = $Matches[1].Trim()
                $full = Join-Path $root ($relative -replace '/', '\')
                if (Test-Path $full) { return (Resolve-Path $full).Path }
            }
        }
    }

    # profiles.ini: sección con Default=1, o el primer perfil relativo.
    $profilesIni = Join-Path $root 'profiles.ini'
    if (Test-Path $profilesIni) {
        $content = Get-Content $profilesIni -Raw
        $sections = [regex]::Matches($content, '(?ms)^\[(.+?)\](.*?)(?=^\[|\Z)')
        $fallback = $null
        foreach ($section in $sections) {
            $name = $section.Groups[1].Value
            $body = $section.Groups[2].Value
            if ($name -notlike 'Profile*') { continue }
            if ($body -notmatch 'Path=([^\r\n]+)') { continue }
            $candidate = $Matches[1].Trim()
            $full = if ($candidate -match '^[A-Za-z]:') { $candidate } else { Join-Path $root ($candidate -replace '/', '\') }
            if (-not (Test-Path $full)) { continue }
            if ($body -match 'Default=1') { return (Resolve-Path $full).Path }
            if (-not $fallback) { $fallback = (Resolve-Path $full).Path }
        }
        if ($fallback) { return $fallback }
    }
    throw 'No se pudo detectar ningún perfil de Thunderbird.'
}

function Stop-ThunderbirdProcess {
    $processes = Get-Process -Name thunderbird -ErrorAction SilentlyContinue
    if (-not $processes) { Write-Ok 'Thunderbird ya estaba cerrado'; return }
    Write-Host '  cerrando Thunderbird...'
    & taskkill /IM thunderbird.exe *> $null
    $deadline = (Get-Date).AddSeconds(45)
    while ((Get-Date) -lt $deadline -and (Get-Process -Name thunderbird -ErrorAction SilentlyContinue)) {
        Start-Sleep -Milliseconds 400
    }
    if (Get-Process -Name thunderbird -ErrorAction SilentlyContinue) {
        Write-Warn 'Thunderbird no cerró solo; forzando el cierre'
        & taskkill /IM thunderbird.exe /F *> $null
        Start-Sleep -Seconds 3
    }
    if (Get-Process -Name thunderbird -ErrorAction SilentlyContinue) {
        throw 'No se pudo cerrar Thunderbird. Ciérralo a mano y vuelve a ejecutar el script.'
    }
    Write-Ok 'Thunderbird cerrado'
}

function Start-ThunderbirdProcess {
    param([string]$Exe)
    Start-Process -FilePath $Exe | Out-Null
}

function Get-ExtensionsJson {
    param([string]$Profile)
    $path = Join-Path $Profile 'extensions.json'
    if (-not (Test-Path $path)) { return $null }
    try { return (Get-Content $path -Raw | ConvertFrom-Json) } catch { return $null }
}

function Find-AddonEntry {
    param($ExtensionsJson, [string]$Id)
    if (-not $ExtensionsJson -or -not $ExtensionsJson.addons) { return $null }
    return ($ExtensionsJson.addons | Where-Object { $_.id -eq $Id } | Select-Object -First 1)
}

function Wait-AddonRegistered {
    param([string]$Profile, [string]$Id, [int]$Seconds)
    $deadline = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $deadline) {
        $entry = Find-AddonEntry -ExtensionsJson (Get-ExtensionsJson -Profile $Profile) -Id $Id
        if ($entry) { return $entry }
        Start-Sleep -Milliseconds 1000
    }
    return $null
}

function Wait-ConnectionFile {
    param([int]$Seconds)
    $path = Join-Path $env:TEMP 'thunderbird-mcp\connection.json'
    $deadline = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $deadline) {
        if (Test-Path $path) {
            try { return (Get-Content $path -Raw | ConvertFrom-Json) } catch { }
        }
        Start-Sleep -Milliseconds 1000
    }
    return $null
}

# -----------------------------------------------------------------------------
Write-Host 'Thunderbird MCP - instalación del complemento' -ForegroundColor White
Write-Host '-------------------------------------------------' -ForegroundColor DarkGray

Write-Step 'Localizando Thunderbird y el perfil'
$exe = Get-ThunderbirdExe
if (-not $exe) { throw 'No se encontró thunderbird.exe. Instala Thunderbird 128+ primero.' }
Write-Ok "Thunderbird: $exe"

$profile = if ($ProfilePath) { (Resolve-Path $ProfilePath).Path } else { Get-ActiveProfilePath }
Write-Ok "Perfil: $profile"

$extensionsDir = Join-Path $profile 'extensions'
$destination = Join-Path $extensionsDir "$AddonId.xpi"

Write-Step 'Cerrando Thunderbird'
Stop-ThunderbirdProcess

if (-not (Test-Path $extensionsDir)) {
    New-Item -ItemType Directory -Path $extensionsDir -Force | Out-Null
    Write-Ok "Creada $extensionsDir"
}

Write-Step 'Preparando el .xpi'
if ($XpiPath) {
    if (-not (Test-Path $XpiPath)) { throw "No existe el .xpi indicado: $XpiPath" }
    $source = (Resolve-Path $XpiPath).Path
    Write-Ok "Usando archivo local: $source"
} else {
    $tempXpi = Join-Path $env:TEMP "thunderbird-mcp-$([guid]::NewGuid().ToString('N')).xpi"
    Write-Host "  descargando $XpiUrl"
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -Uri $XpiUrl -OutFile $tempXpi -UseBasicParsing -TimeoutSec 120
        $source = $tempXpi
        Write-Ok "Descargado ($([math]::Round((Get-Item $tempXpi).Length / 1KB)) KB)"
    } catch {
        throw "No se pudo descargar el .xpi ($($_.Exception.Message)). Descárgalo a mano desde https://github.com/TKasperczyk/thunderbird-mcp y usa -XpiPath."
    }
}

if ((Test-Path $destination) -and -not $Force) {
    $existingHash = (Get-FileHash $destination -Algorithm SHA256).Hash
    $newHash = if (Test-Path $source) { (Get-FileHash $source -Algorithm SHA256).Hash } else { $null }
    if ($existingHash -eq $newHash) {
        Write-Ok '.xpi ya presente e idéntico (usa -Force para reemplazarlo igualmente)'
    } else {
        Copy-Item $source $destination -Force
        Write-Ok '.xpi actualizado en el perfil'
    }
} else {
    Copy-Item $source $destination -Force
    Write-Ok "Copiado a $destination"
}

Write-Step 'Primer arranque: Thunderbird registra el complemento'
Start-ThunderbirdProcess -Exe $exe
$entry = Wait-AddonRegistered -Profile $profile -Id $AddonId -Seconds $TimeoutSeconds
if (-not $entry) {
    Write-Fail "Thunderbird no registró el complemento en $TimeoutSeconds s."
    Write-Host '  Comprueba en Herramientas -> Complementos y temas que aparece el complemento.'
    Write-Host '  Si no aparece, prueba a instalarlo desde la interfaz (instalar desde archivo).'
    throw 'Registro del complemento fallido'
}
Write-Ok "Registrado: versión $($entry.version) - location=$($entry.location)"

$needsPatch = $entry.userDisabled -ne $false -or $entry.seen -ne $true -or $Force
if (-not $needsPatch) {
    Write-Ok 'El complemento ya estaba habilitado; no hace falta tocar extensions.json'
} else {
    Write-Step 'Segundo arranque: habilitando el complemento (fin del sideload desactivado)'
    Stop-ThunderbirdProcess

    $jsonPath = Join-Path $profile 'extensions.json'
    $backupPath = "$jsonPath.bak"
    if (-not (Test-Path $backupPath)) {
        Copy-Item $jsonPath $backupPath -Force
        Write-Ok "Backup: $backupPath"
    }

    $data = Get-Content $jsonPath -Raw | ConvertFrom-Json
    $target = $data.addons | Where-Object { $_.id -eq $AddonId } | Select-Object -First 1
    if (-not $target) { throw 'El complemento desapareció de extensions.json. Reinicia el proceso.' }

    $target.userDisabled = $false
    $target.seen = $true
    $target.active = $true

    $json = $data | ConvertTo-Json -Depth 100 -Compress
    [System.IO.File]::WriteAllText($jsonPath, $json, (New-Object System.Text.UTF8Encoding($false)))
    Write-Ok 'extensions.json: userDisabled=false, seen=true, active=true'
}

if ($needsPatch) {
    Write-Step 'Arranque final: comprobando que el servidor MCP levanta'
    Start-ThunderbirdProcess -Exe $exe
} else {
    # Thunderbird sigue abierto desde el registro: no hace falta reiniciarlo.
    Write-Step 'Comprobando que el servidor MCP levanta (Thunderbird ya estaba abierto)'
}
$connection = Wait-ConnectionFile -Seconds $TimeoutSeconds
if ($connection) {
    Write-Ok "connection.json listo -> puerto $($connection.port) - pid $($connection.pid)"
    Write-Host ''
    Write-Host 'Siguiente paso: .\scripts\verify.ps1 para probar tools/list' -ForegroundColor White
} else {
    Write-Fail "No apareció connection.json en $([math]::Round($TimeoutSeconds / 60, 1)) min."
    Write-Host ''
    Write-Host 'El complemento está instalado pero su servidor no arrancó. Causas habituales:' -ForegroundColor Yellow
    Write-Host '  - Experiment APIs suprimidas -> docs/INVESTIGACION.md, sección 4'
    Write-Host '    (about:config -> extensions.experiments.suppressed / .allowed)'
    Write-Host '  - El complemento sigue desactivado -> Herramientas -> Complementos y temas'
    Write-Host '  - Prueba instalarlo desde la interfaz: instalar complemento desde archivo'
    Write-Host '  - Usa el diagnóstico: tools/diagnostico-tb -> %TEMP%\tb-mcp-diag.json'
    exit 1
}

if ($KeepThunderbirdClosed) {
    Write-Step 'Cerrando Thunderbird (-KeepThunderbirdClosed)'
    Stop-ThunderbirdProcess
}

if ($script:Warnings.Count -gt 0) {
    Write-Host ''
    Write-Host 'Avisos:' -ForegroundColor Yellow
    $script:Warnings | ForEach-Object { Write-Host "  - $_" }
}

Write-Host ''
Write-Host 'Instalación completada.' -ForegroundColor Green
exit 0
