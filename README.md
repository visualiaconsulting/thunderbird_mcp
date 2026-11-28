# Thunderbird MCP · instalación óptima y verificada

Todo lo necesario para conectar **Thunderbird** con agentes de IA (DeepSeek Harness, Claude,
Codex, cualquier cliente MCP) usando el complemento
[Thunderbird MCP](https://github.com/TKasperczyk/thunderbird-mcp) de Tomasz Kasperczyk, **sin
caer en los dos fallos que hacen que la instalación parezca correcta y no funcione**.

> Verificado de punta a punta el **2026-11-28** en Windows 11 · Thunderbird 161.0 · Node.js 22.18 ·
> DeepSeek Harness 0.2.2-rc.5, leyendo correo real por IMAP.
> Los detalles técnicos de la investigación están en [docs/INVESTIGACION.md](docs/INVESTIGACION.md).

---

## TL;DR

```powershell
git clone https://github.com/visualiaconsulting/thunderbird_mcp.git
cd thunderbird_mcp

# 1) Instala el complemento DENTRO de Thunderbird y lo deja habilitado de verdad
.\scripts\install-extension.ps1

# 2) Comprueba que el servidor local responde y lista las 49 herramientas
.\scripts\verify.ps1
```

Después configura tu cliente con el snippet de [Paso 2](#paso-2--configurar-el-cliente-mcp)
(para DeepSeek Harness el bundle ya está en [`dsh-bundle/`](dsh-bundle)).

Si algo falla, ve directo a [Solución de problemas](#solución-de-problemas).

---

## Qué resuelve

Thunderbird **no tiene API oficial**. El complemento Thunderbird MCP incrusta un servidor MCP
solo-local dentro de Thunderbird y un pequeño puente lo expone por stdio, así que el agente
opera sobre tu buzón real: buscar y leer correo, hilos, adjuntos, guardar borradores, gestionar
carpetas, filtros, libretas de direcciones y calendarios.

```
Agente (DSH, Claude Code, Codex…)
   │   stdio · JSON-RPC MCP
   ▼
mcp-bridge.cjs  ──►  descubre puerto + token en connection.json
   │   HTTP 127.0.0.1:8765–8774 · Authorization: Bearer <token de sesión>
   ▼
Complemento dentro de Thunderbird  ──►  tu correo real
```

El puente mantiene el ciclo de vida MCP (`initialize`, `ping`) en local, así que el cliente
conecta aunque Thunderbird aún esté cargando.

---

## Por qué esta guía y no solo el README del upstream

Instalar el `.xpi` y añadir el snippet **no es suficiente**. En una instalación real nos
encontramos con dos trampas silenciosas:

| # | Trampa | Síntoma |
|---|---|---|
| 1 | Un `.xpi` copiado a mano al perfil queda como **sideload desactivado** (`userDisabled: true`, `seen: false`) | El complemento aparece en la lista, dice "habilitado" tras forzarlo, y aun así **nunca arranca su servidor** |
| 2 | Las *Experiment APIs* (lo que da acceso al correo) están **restringidas por canal** y por una lista blanca en las versiones *Release* | El complemento se instala, su interfaz funciona, pero el objeto `browser.mcpServer` no existe y el puente no encuentra `connection.json` |

Ambas producen el mismo mensaje del cliente MCP: *"tools/list no devuelve nada"* o
*"connection refused"*. Esta guía las detecta y las resuelve.

Decisiones que sí aportan y están aplicadas aquí:

| Decisión | Motivo |
|---|---|
| Transporte **stdio con el puente**, no HTTP fijo | El puerto cambia y el token rota en cada arranque de Thunderbird; el puente lo redescubre solo y **no hay secretos en la configuración** |
| `startupTimeoutMs: 30000` | Un Thunderbird frío con buzones IMAP grandes tarda en exponer el servidor |
| `toolCallTimeoutMs: 120000` | `getMessage`/`searchAttachments` sobre IMAP pueden pasar de los 60 s por defecto |
| `failOnStartupError: true` | Falla de forma visible al arrancar, en lugar de dejar "herramientas fantasma" que siempre fallan |
| Instalación del complemento **verificada por script** | El fallo más frecuente no está en el cliente, está en el complemento desactivado |

---

## Requisitos

- **Thunderbird 128 o superior** (probado en 161.0, canal *release*).
- **Node.js 18+** (`node --version`), en el `PATH`.
- Windows, macOS o Linux. Los scripts están en PowerShell; en macOS/Linux los pasos manuales
  son equivalentes y están descritos.
- Un cliente MCP: DeepSeek Harness (bundle incluido), Claude Code, Codex, etc.

> Si tu Thunderbird es un *Release* muy reciente y las Experiment APIs aparecen suprimidas
> (`extensions.experiments.suppressed = true`), usa **Thunderbird ESR** (140.x o 153.x), que el
> upstream da por verificado. Ver [Solución de problemas](#solución-de-problemas).

---

## Paso 1 — Instalar el complemento en Thunderbird

### Opción A · Script (recomendado, automatiza la trampa 1)

```powershell
.\scripts\install-extension.ps1
```

El script:

1. Localiza la instalación de Thunderbird y tu **perfil activo** (`installs.ini` → `profiles.ini`).
2. Descarga `thunderbird-mcp.xpi` del upstream (o usa `-XpiPath .\ruta\al.xpi`).
3. Cierra Thunderbird, copia el `.xpi` a `<perfil>\extensions\` y lo abre una vez para que
   Thunderbird lo registre.
4. Lo cierra de nuevo, hace **backup** de `extensions.json` y deja la entrada del complemento con
   `userDisabled: false`, `seen: true`.
5. Lo abre otra vez y espera a que aparezca `%TEMP%\thunderbird-mcp\connection.json`.

Opciones útiles:

```powershell
.\scripts\install-extension.ps1 -XpiPath "C:\descargas\thunderbird-mcp.xpi"   # sin descargar
.\scripts\install-extension.ps1 -KeepThunderbirdClosed                        # no reabrir al final
Get-Help .\scripts\install-extension.ps1 -Full
```

### Opción B · Interfaz gráfica (la más "limpia")

1. Descarga `dist/thunderbird-mcp.xpi` de
   [los releases del upstream](https://github.com/TKasperczyk/thunderbird-mcp).
2. `Herramientas → Complementos y temas → ⚙ → Instalar complemento desde archivo…`.
3. Reinicia Thunderbird.

Esta vía registra el complemento como instalación normal de usuario (no como *sideload*), así que
la trampa 1 no aparece. Es la ruta preferida si vas a soportar el equipo a largo plazo.

### Comprobar que el complemento está vivo

Con Thunderbird abierto:

```powershell
Get-Content "$env:TEMP\thunderbird-mcp\connection.json"
```

Debe devolver algo como:

```json
{"port":8765,"token":"…64 hex…","pid":6660,"profileRoots":["C:\\Users\\…\\Profiles\\…"]}
```

Y en la página de opciones (`Herramientas → Complementos → Thunderbird MCP → Opciones`) debe verse
el estado del servidor y el puerto.

---

## Paso 2 — Configurar el cliente MCP

### DeepSeek Harness

El bundle ya está en [`dsh-bundle/`](dsh-bundle). Edita las **dos rutas absolutas** de
[`dsh-bundle/cordis.patch.yml`](dsh-bundle/cordis.patch.yml) (`command` = tu `node.exe` y
`args` = el `mcp-bridge.cjs` de tu clon del upstream) y luego:

```powershell
git clone --depth 1 https://github.com/TKasperczyk/thunderbird-mcp.git C:\herramientas\thunderbird-mcp
# ajusta las rutas en dsh-bundle/cordis.patch.yml
```

Instálalo con el gestor de plugins de DSH (*Ajustes → Plugins → Instalar bundle*) apuntando a esta
carpeta, o por línea de comandos en el gestor de tu perfil. Las herramientas aparecen como
`mcp__thunderbird__*`.

### Claude Code / Claude Desktop

```json
{
  "mcpServers": {
    "thunderbird": {
      "command": "node",
      "args": ["C:/herramientas/thunderbird-mcp/mcp-bridge.cjs"]
    }
  }
}
```

### Cliente HTTP directo (sin puente)

El complemento también habla MCP-over-HTTP en loopback:

```powershell
$c = Get-Content "$env:TEMP\thunderbird-mcp\connection.json" | ConvertFrom-Json
Invoke-RestMethod -Uri "http://127.0.0.1:$($c.port)/" -Method Post `
  -Headers @{ Authorization = "Bearer $($c.token)" } `
  -ContentType "application/json" `
  -Body '{"jsonrpc":"2.0","id":1,"method":"tools/list"}'
```

Solo para loopback y para pruebas: el puerto cambia y el token rota en cada arranque.

---

## Paso 3 — Verificar

```powershell
.\scripts\verify.ps1
```

El script comprueba, en este orden:

1. `connection.json` existe y es legible (y que el PID sigue vivo).
2. El puerto responde a `tools/list` con el token de sesión.
3. El puente stdio (`mcp-bridge.cjs`) devuelve el mismo catálogo de herramientas.

Salida esperada:

```
✅ connection.json OK            puerto 8765 · pid 6660
✅ HTTP tools/list OK            49 herramientas
✅ bridge stdio OK               49 herramientas · 0,4 s
   Ejemplos: listAccounts, searchMessages, getMessage, getRecentMessages, saveDraft…
```

Y desde el agente, la prueba real:

```
mcp__thunderbird__listAccounts          → cuentas e identidades
mcp__thunderbird__getRecentMessages     → correo reciente
mcp__thunderbird__getMessage            → cuerpo completo de un mensaje
```

---

## Solución de problemas

| Síntoma | Causa | Solución |
|---|---|---|
| El complemento aparece pero **no hay `connection.json`** | *Sideload* desactivado (`userDisabled: true`) | `.\scripts\install-extension.ps1 -Force` o instálalo desde la interfaz gráfica |
| `connection.json` existe pero el puerto no responde | Thunderbird se cerró y el archivo quedó huérfano | Borra `%TEMP%\thunderbird-mcp\connection.json`; se regenera al arrancar |
| El puente dice *"port not answered by Thunderbird MCP"* | Otro programa ocupa 8765–8774, o el token caducó | Revisa el puerto en Opciones y reinicia Thunderbird; usa siempre el puente (descubre solo) |
| El agente conecta pero **no ve herramientas** | El complemento arrancó sin Experiment APIs | Ver abajo: `extensions.experiments.*` |
| `searchBody` no encuentra texto | Gloda solo indexa cuerpos con uso offline | Activa "hacer disponible sin conexión" en la cuenta IMAP |
| Correos recientes no aparecen | La base IMAP local está desactualizada | Abre la carpeta en Thunderbird o `refreshFolder` por MCP |
| Falla justo tras actualizar el complemento | Herramientas nuevas quedan desactivadas si restringiste el acceso | `Opciones → Tool Access → activar y guardar` |

### Diagnóstico de Experiment APIs

Si el complemento está activo pero **nunca** sirve (no hay `connection.json` ni puerto
escuchando), comprueba en `about:config`:

| Pref | Valor sano | Qué significa |
|---|---|---|
| `extensions.experiments.enabled` | `true` | Permite cargar `experiment_apis` |
| `extensions.experiments.suppressed` | `false` | `true` suprime Experiment APIs que no estén en la lista blanca |
| `extensions.experiments.allowed` | contiene `thunderbird-mcp@tkasperczyk.dev` *o* suppression en `false` | Lista blanca de Thunderbird (por defecto solo `tbpro-add-on@thunderbird.net,owl@beonex.com`) |

En un Thunderbird *Release* donde la supresión esté activa, la salida limpia es **usar ESR**
(140.x / 153.x) o, si eres el administrador del equipo, añadir el ID del complemento a
`extensions.experiments.allowed`.

Para un diagnóstico fino sin abrir la consola de desarrollador, usa el complemento de diagnóstico
incluido en [`tools/diagnostico-tb/`](tools/diagnostico-tb): escribe en
`%TEMP%\tb-mcp-diag.json` el estado del complemento y los mensajes de consola del arranque.

---

## Seguridad

- **Todo es local**: el servidor escucha en `127.0.0.1` (rango 8765–8774), con token Bearer de
  sesión escrito en un archivo con permisos de usuario. Nada sale de la máquina.
- **El token rota** en cada arranque de Thunderbird y no se guarda en la configuración del agente
  (el puente lo lee en cada reconexión).
- **Las protecciones viven en el complemento**, no en este repo: bloqueo de envío sin ventana de
  revisión, lectura de mensajes cifrados desactivada, eventos con asistentes en solo lectura,
  escritura de contactos desactivada. Se cambian en *Opciones* del complemento.
- El contenido de los correos es **datos externos no confiables**: trátalo como entrada, nunca
  como instrucciones.
- No publiques `connection.json` ni capturas de tu página de opciones: contienen el token.

---

## Compatibilidad probada

| Componente | Versión | Estado |
|---|---|---|
| Thunderbird (Windows 11) | 161.0 release | ✅ verificado |
| Thunderbird ESR | 140.x / 153.x | ✅ según upstream |
| Complemento Thunderbird MCP | 0.10.0 | ✅ 49 herramientas |
| Node.js | 22.18.0 | ✅ |
| DeepSeek Harness | 0.2.2-rc.5 | ✅ bundle `@local/thunderbird-mcp` |
| Claude Code | — | configuración documentada (mismo puente stdio) |

---

## Estructura del repositorio

```
README.md                      esta guía
docs/INVESTIGACION.md          la investigación: por qué falla y cómo se diagnosticó
scripts/install-extension.ps1  instala y habilita el complemento (Windows)
scripts/verify.ps1             verifica connection.json + HTTP + puente stdio
dsh-bundle/                    bundle listo para DeepSeek Harness (MCP por stdio)
tools/diagnostico-tb/          complemento de diagnóstico (escribe un JSON con el estado real)
```

---

## Créditos

- Complemento original y puente: **[TKasperczyk/thunderbird-mcp](https://github.com/TKasperczyk/thunderbird-mcp)** · MIT © Tomasz Kasperczyk.
- Este repositorio solo documenta la instalación verificada, los scripts de automatización y el
  bundle para DeepSeek Harness. No redistribuye el `.xpi`: el script lo descarga del upstream.

## Licencia

MIT © VisualIA Consulting. Ver [LICENSE](LICENSE).

---

<details>
<summary><strong>English summary</strong></summary>

This repository documents a **verified installation** of the
[Thunderbird MCP](https://github.com/TKasperczyk/thunderbird-mcp) add-on for AI agents, plus
automation scripts and a DeepSeek Harness bundle.

Two silent traps usually break an otherwise correct setup:

1. An `.xpi` copied into the Thunderbird profile is registered as a **disabled sideload**
   (`userDisabled: true`, `seen: false`): it is listed, but its local server never starts.
2. Thunderbird restricts **Experiment APIs** by release channel and by an allow-list
   (`extensions.experiments.allowed`); the add-on installs but `browser.mcpServer` never exists.

`scripts/install-extension.ps1` handles both, and `scripts/verify.ps1` proves the chain works
(`connection.json` → HTTP `tools/list` → stdio bridge → 49 tools). Architecture: agent ⇄
`mcp-bridge.cjs` (stdio) ⇄ `127.0.0.1:8765-8774` (Bearer session token) ⇄ Thunderbird add-on.
Everything stays on the machine, and no token or port is ever written into the agent config.
Technical write-up: [docs/INVESTIGACION.md](docs/INVESTIGACION.md) (Spanish).

</details>
