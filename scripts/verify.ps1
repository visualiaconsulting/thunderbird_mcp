#Requires -Version 5.1
<#
.SYNOPSIS
    Verifica la cadena completa de Thunderbird MCP: connection.json -> HTTP tools/list ->
    puente stdio. Devuelve exit code 0 solo si todo responde.

.DESCRIPTION
    Comprueba, en orden:

      1. Que existe %TEMP%\thunderbird-mcp\connection.json y que su PID sigue vivo.
      2. Que el servidor local del complemento responde a MCP tools/list con el token.
      3. Que mcp-bridge.cjs (lo que usa el agente) devuelve el mismo catálogo.

    Es la prueba que importa: un complemento puede estar "habilitado" en la lista y no
    servir nada.

.PARAMETER BridgePath
    Ruta a mcp-bridge.cjs. Si se omite, se busca en el clon del upstream junto al repo.

.PARAMETER TimeoutSeconds
    Timeout por petición HTTP.

.EXAMPLE
    .\verify.ps1

.EXAMPLE
    .\verify.ps1 -BridgePath C:\herramientas\thunderbird-mcp\mcp-bridge.cjs
#>
[CmdletBinding()]
param(
    [string]$BridgePath,
    [int]$TimeoutSeconds = 20
)

$ErrorActionPreference = 'Stop'
$script:Failures = 0

function Write-Step { param([string]$Message) Write-Host "`n>- $Message" -ForegroundColor Cyan }
function Write-Ok   { param([string]$Message) Write-Host "  OK  $Message" -ForegroundColor Green }
function Write-Bad  { param([string]$Message) Write-Host "  X   $Message" -ForegroundColor Red; $script:Failures++ }
function Write-Info { param([string]$Message) Write-Host "      $Message" -ForegroundColor DarkGray }

function Find-Bridge {
    param([string]$Hint)
    if ($Hint) {
        if (Test-Path $Hint) { return (Resolve-Path $Hint).Path }
        return $null
    }
    $here = if ($PSScriptRoot) { Split-Path $PSScriptRoot -Parent } else { (Get-Location).Path }
    $candidates = @(
        (Join-Path $here 'thunderbird-mcp\mcp-bridge.cjs')
        (Join-Path $here '..\thunderbird-mcp\mcp-bridge.cjs')
        (Join-Path (Get-Location).Path 'thunderbird-mcp\mcp-bridge.cjs')
        'C:\herramientas\thunderbird-mcp\mcp-bridge.cjs'
        (Join-Path $env:USERPROFILE 'thunderbird-mcp\mcp-bridge.cjs')
    )
    foreach ($candidate in $candidates) {
        if ($candidate -and (Test-Path $candidate)) { return (Resolve-Path $candidate).Path }
    }
    return $null
}

function Get-ToolNames {
    param($ToolsListResponse)
    $names = @()
    if ($ToolsListResponse -and $ToolsListResponse.result -and $ToolsListResponse.result.tools) {
        $names = @($ToolsListResponse.result.tools | ForEach-Object { $_.name })
    }
    return $names
}

Write-Host 'Thunderbird MCP - verificación' -ForegroundColor White
Write-Host '--------------------------------' -ForegroundColor DarkGray

# -- 1. connection.json -------------------------------------------------------
Write-Step 'Archivo de conexión del complemento'
$connectionPath = Join-Path $env:TEMP 'thunderbird-mcp\connection.json'
$connection = $null

if (-not (Test-Path $connectionPath)) {
    Write-Bad "No existe $connectionPath"
    Write-Info 'El complemento no está instalado, está desactivado, o Thunderbird está cerrado.'
    Write-Info 'Soluciones: .\scripts\install-extension.ps1 -- y comprueba que Thunderbird esté abierto.'
} else {
    try {
        $connection = Get-Content $connectionPath -Raw | ConvertFrom-Json
        if (-not $connection.port -or -not $connection.token) { throw 'faltan port/token' }
        $alive = $false
        if ($connection.pid) {
            $alive = [bool](Get-Process -Id $connection.pid -ErrorAction SilentlyContinue)
        }
        if ($alive) {
            Write-Ok "connection.json OK - puerto $($connection.port) - pid $($connection.pid) vivo"
        } else {
            Write-Bad "connection.json apunta a un proceso muerto (pid $($connection.pid))"
            Write-Info 'Archivo huérfano: bórralo y reinicia Thunderbird.'
        }
    } catch {
        Write-Bad "connection.json ilegible: $($_.Exception.Message)"
    }
}

# -- 2. HTTP tools/list ------------------------------------------------------
Write-Step 'Servidor MCP dentro de Thunderbird (HTTP loopback)'
$httpTools = @()
if ($connection -and $connection.port -and $connection.token) {
    $uri = "http://127.0.0.1:$($connection.port)/"
    $headers = @{ Authorization = "Bearer $($connection.token)" }
    $body = '{"jsonrpc":"2.0","id":1,"method":"tools/list"}'
    try {
        $response = Invoke-RestMethod -Uri $uri -Method Post -Headers $headers `
            -ContentType 'application/json' -Body $body -TimeoutSec $TimeoutSeconds
        $httpTools = Get-ToolNames $response
        if ($httpTools.Count -gt 0) {
            Write-Ok "tools/list OK - $($httpTools.Count) herramientas"
            Write-Info ('Ejemplos: ' + (($httpTools | Select-Object -First 8) -join ', '))
        } else {
            Write-Bad 'tools/list respondió sin herramientas'
        }
    } catch {
        Write-Bad "sin respuesta en $uri -> $($_.Exception.Message)"
        Write-Info 'Revisa que Thunderbird siga abierto y que el puerto no esté ocupado por otro programa.'
    }
} else {
    Write-Bad 'omitido: falta connection.json'
}

# -- 3. Puente stdio --------------------------------------------------------
Write-Step 'Puente stdio (lo que usa el agente)'
$bridge = Find-Bridge -Hint $BridgePath
if (-not $bridge) {
    Write-Bad 'no se encontró mcp-bridge.cjs'
    Write-Info 'Clona el upstream: git clone https://github.com/TKasperczyk/thunderbird-mcp.git'
    Write-Info 'o pasa -BridgePath <ruta>\mcp-bridge.cjs'
} elseif (-not (Get-Command node -ErrorAction SilentlyContinue)) {
    Write-Bad 'node no está en el PATH'
} else {
    try {
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $raw = '{"jsonrpc":"2.0","id":1,"method":"tools/list"}' | & node $bridge 2>&1 | Out-String
        $sw.Stop()

        $line = ($raw -split "`r?`n") | Where-Object { $_ -match '^\s*\{' } | Select-Object -First 1
        if (-not $line) {
            Write-Bad 'el puente no devolvió JSON'
            Write-Info ($raw.Trim() -split "`r?`n" | Select-Object -First 3) -join ' | '
        } else {
            $bridgeTools = Get-ToolNames ($line | ConvertFrom-Json)
            $seconds = [math]::Round($sw.Elapsed.TotalSeconds, 1)
            if ($bridgeTools.Count -gt 0) {
                Write-Ok "bridge OK - $($bridgeTools.Count) herramientas - $seconds s"
                if ($httpTools.Count -gt 0 -and $httpTools.Count -ne $bridgeTools.Count) {
                    Write-Bad "discrepancia de catálogos: HTTP $($httpTools.Count) vs puente $($bridgeTools.Count)"
                }
            } else {
                Write-Bad 'el puente conectó pero no listó herramientas'
            }
        }
    } catch {
        Write-Bad "el puente falló: $($_.Exception.Message)"
    }
}

# -- Resumen ----------------------------------------------------------------
Write-Host ''
if ($script:Failures -eq 0) {
    Write-Host 'VERIFICACIÓN CORRECTA -- el agente puede usar las herramientas mcp__thunderbird__*' -ForegroundColor Green
    Write-Host 'Prueba real sugerida:' -ForegroundColor White
    Write-Host '  listAccounts -> getRecentMessages -> getMessage' -ForegroundColor DarkGray
    exit 0
} else {
    Write-Host "VERIFICACIÓN CON $($script:Failures) FALLO(S) -- revisa README.md -> Solución de problemas" -ForegroundColor Red
    exit 1
}
