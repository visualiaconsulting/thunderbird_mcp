#Requires -Version 5.1
<#
.SYNOPSIS
    Empaqueta e instala el complemento de diagnóstico (tb-mcp-diag@local) en el perfil
    activo de Thunderbird y deja el informe en %TEMP%\tb-mcp-diag.json.

.DESCRIPTION
    Mismo flujo que scripts/install-extension.ps1 (sideload + habilitación real), aplicado
    a este complemento. Sirve para saber por qué el complemento Thunderbird MCP no levanta
    su servidor.

.PARAMETER KeepThunderbirdClosed
    No reabrir Thunderbird al terminar.
#>
[CmdletBinding()]
param(
    [switch]$KeepThunderbirdClosed
)

$ErrorActionPreference = 'Stop'
$addonId = 'tb-mcp-diag@local'
$sourceDir = $PSScriptRoot

function Write-Step { param([string]$Message) Write-Host "`n>- $Message" -ForegroundColor Cyan }
function Write-Ok { param([string]$Message) Write-Host "  OK  $Message" -ForegroundColor Green }

function Stop-Thunderbird {
    if (-not (Get-Process -Name thunderbird -ErrorAction SilentlyContinue)) { return }
    & taskkill /IM thunderbird.exe *> $null
    $deadline = (Get-Date).AddSeconds(45)
    while ((Get-Date) -lt $deadline -and (Get-Process -Name thunderbird -ErrorAction SilentlyContinue)) {
        Start-Sleep -Milliseconds 400
    }
    if (Get-Process -Name thunderbird -ErrorAction SilentlyContinue) {
        & taskkill /IM thunderbird.exe /F *> $null
        Start-Sleep -Seconds 2
    }
}

function Get-ActiveProfile {
    $root = Join-Path $env:APPDATA 'Thunderbird'
    $installsIni = Join-Path $root 'installs.ini'
    if (Test-Path $installsIni) {
        foreach ($line in (Get-Content $installsIni)) {
            if ($line -match '^Default=(.+)$') {
                $full = Join-Path $root ($Matches[1].Trim() -replace '/', '\')
                if (Test-Path $full) { return (Resolve-Path $full).Path }
            }
        }
    }
    $profiles = Get-ChildItem (Join-Path $root 'Profiles') -Directory -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending
    if (-not $profiles) { throw 'No se encontró ningún perfil de Thunderbird.' }
    return $profiles[0].FullName
}

Write-Host 'Thunderbird MCP - complemento de diagnóstico' -ForegroundColor White
Write-Host '----------------------------------------------' -ForegroundColor DarkGray

Write-Step 'Empaquetando el complemento'
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
$zipPath = Join-Path $env:TEMP "tb-mcp-diag.xpi"
if (Test-Path $zipPath) { Remove-Item $zipPath -Force }
$stream = [System.IO.File]::Open($zipPath, [System.IO.FileMode]::CreateNew)
$archive = New-Object System.IO.Compression.ZipArchive($stream, [System.IO.Compression.ZipArchiveMode]::Create)
foreach ($file in (Get-ChildItem $sourceDir -Recurse -File | Where-Object { $_.Name -notlike '*.ps1' -and $_.Name -ne 'README.md' })) {
    $relative = $file.FullName.Substring($sourceDir.Length + 1) -replace '\\', '/'
    $entry = $archive.CreateEntry($relative, [System.IO.Compression.CompressionLevel]::Optimal)
    $entryStream = $entry.Open()
    $bytes = [System.IO.File]::ReadAllBytes($file.FullName)
    $entryStream.Write($bytes, 0, $bytes.Length)
    $entryStream.Close()
}
$archive.Dispose()
$stream.Close()
Write-Ok "Empaquetado: $zipPath"

Write-Step 'Instalando en el perfil'
$profile = Get-ActiveProfile
Write-Ok "Perfil: $profile"
Stop-Thunderbird
$extensionsDir = Join-Path $profile 'extensions'
if (-not (Test-Path $extensionsDir)) { New-Item -ItemType Directory -Path $extensionsDir -Force | Out-Null }
Copy-Item $zipPath (Join-Path $extensionsDir "$addonId.xpi") -Force
Write-Ok 'Copia colocada en extensions/'

Write-Step 'Registrando el complemento'
$exe = Join-Path $env:ProgramFiles 'Mozilla Thunderbird\thunderbird.exe'
if (-not (Test-Path $exe)) { throw 'No se encontró thunderbird.exe' }
Start-Process $exe | Out-Null

$jsonPath = Join-Path $profile 'extensions.json'
$deadline = (Get-Date).AddSeconds(120)
$registered = $false
while ((Get-Date) -lt $deadline) {
    if (Test-Path $jsonPath) {
        try {
            $data = Get-Content $jsonPath -Raw | ConvertFrom-Json
            if ($data.addons | Where-Object { $_.id -eq $addonId }) { $registered = $true; break }
        } catch { }
    }
    Start-Sleep -Milliseconds 1000
}
if (-not $registered) { throw "Thunderbird no registró $addonId en 120 s." }
Write-Ok 'Registrado'

Write-Step 'Habilitándolo (sideload desactivado por defecto)'
Stop-Thunderbird
$data = Get-Content $jsonPath -Raw | ConvertFrom-Json
$target = $data.addons | Where-Object { $_.id -eq $addonId } | Select-Object -First 1
$target.userDisabled = $false
$target.seen = $true
$target.active = $true
[System.IO.File]::WriteAllText($jsonPath, ($data | ConvertTo-Json -Depth 100 -Compress), (New-Object System.Text.UTF8Encoding($false)))
Write-Ok 'Habilitado en extensions.json'

Write-Step 'Recolectando el informe'
Start-Process $exe | Out-Null
$reportPath = Join-Path $env:TEMP 'tb-mcp-diag.json'
Remove-Item $reportPath -Force -ErrorAction SilentlyContinue
$deadline = (Get-Date).AddSeconds(90)
while ((Get-Date) -lt $deadline -and -not (Test-Path $reportPath)) {
    Start-Sleep -Milliseconds 1000
}

if ($KeepThunderbirdClosed) {
    Stop-Thunderbird
    Write-Ok 'Thunderbird cerrado (-KeepThunderbirdClosed)'
}

Write-Host ''
if (Test-Path $reportPath) {
    Write-Host "Informe listo: $reportPath" -ForegroundColor Green
    Write-Host "  Get-Content `"$reportPath`" | ConvertFrom-Json | ConvertTo-Json -Depth 8" -ForegroundColor DarkGray
    exit 0
} else {
    Write-Host 'No se generó el informe. El complemento de diagnóstico tampoco pudo cargar sus' -ForegroundColor Yellow
    Write-Host 'Experiment APIs: confirma extensions.experiments.suppressed=false y el .xpi habilitado.' -ForegroundColor Yellow
    exit 1
}
