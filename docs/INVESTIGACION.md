# Investigación: por qué una instalación "correcta" de Thunderbird MCP no funciona

Registro técnico de la sesión de instalación y depuración del **2026-11-28** (Windows 11 ·
Thunderbird 161.0 · complemento Thunderbird MCP 0.10.0 · Node.js 22.18 · DeepSeek Harness
0.2.2-rc.5). El objetivo era simple — leer correo de Thunderbird desde un agente — y el resultado
fue una cadena de fallos silenciosos que ninguna documentación cubría de punta a punta.

Este documento explica **qué falla, por qué, cómo se comprobó y cómo diagnosticarlo**, con las
referencias al código de Thunderbird que lo demuestran.

---

## 1. Resumen ejecutivo

| # | Hallazgo | Impacto |
|---|---|---|
| 1 | Un `.xpi` copiado al perfil queda como **sideload desactivado** (`userDisabled: true`, `seen: false`), no como instalación normal | El complemento se lista, pero su `background.js` no arranca y **nunca** se crea `connection.json` |
| 2 | Las **Experiment APIs** están condicionadas por `AddonSettings.EXPERIMENTS_ENABLED` y, en canales recientes, por una **lista blanca** (`extensions.experiments.allowed`) con supresión opcional | El complemento arranca su interfaz pero `browser.mcpServer` no existe: el puente no encuentra nada |
| 3 | En el sandbox `addon_parent`, `const { ExtensionCommon } = ChromeUtils.importESModule(...)` **rompe la carga del módulo** con un error genérico | Depurar con un complemento propio también falla, y el error no dice nada |
| 4 | `IOUtils.writeUTF8Sync` **no existe**; el error queda dentro de un `try/catch` y el diagnóstico escribe silenciosamente en el vacío | Se pierden minutos creyendo que el módulo no cargó |
| 5 | `Services.console.getMessageArray()` **no** contiene los `console.*` de páginas de extensión; hay que leer `nsIConsoleAPIStorage` | Se busca el error donde no está |
| 6 | La sustitución `resource://thunderbird-mcp/` **la registra el propio complemento** al cargar su `api.js` | Si esa sustitución no existe, `start()` falla antes de abrir el puerto |

Consecuencia práctica: **la instalación debe verificar el efecto, no el estado del archivo**. Que el
complemento diga "habilitado" no significa nada; lo único que prueba que funciona es
`connection.json` + puerto escuchando + `tools/list` respondiendo.

---

## 2. Método

1. Instalar y arrancar; si no funciona, **formular una hipótesis comprobable por vez**.
2. Nunca aceptar "el complemento está activo" como prueba: verificar **puerto TCP**, **archivo de
   conexión** y **respuesta MCP**.
3. Cuando el complemento falla en silencio, **construir un canal de observación** propio
   (complemento de diagnóstico con Experiment API) en lugar de adivinar.
4. Confirmar cada conclusión leyendo el código de Thunderbird empaquetado en `omni.ja`
   (el binario instalado es la fuente de verdad, no la documentación).

---

## 3. Hallazgo 1 — El sideload queda desactivado

Al copiar `dist/thunderbird-mcp.xpi` a
`%APPDATA%\Thunderbird\Profiles\<perfil>\extensions\` y abrir Thunderbird, el complemento aparece
en `extensions.json` con esta forma:

```json
{
  "id": "thunderbird-mcp@tkasperczyk.dev",
  "version": "0.10.0",
  "active": false,
  "userDisabled": true,
  "seen": false,
  "foreignInstall": true,
  "signedState": 0,
  "location": "app-profile",
  "path": "…\\extensions\\thunderbird-mcp@tkasperczyk.dev.xpi",
  "installTelemetryInfo": { "source": "app-profile", "method": "sideload" }
}
```

`foreignInstall: true` + `method: "sideload"` es la firma: Thunderbird registra el archivo pero lo
deja **desactivado a propósito** hasta que el usuario lo confirme desde el gestor de complementos.
El complemento está "instalado" y no se ejecuta.

Corrección aplicada:

```jsonc
{
  "userDisabled": false,
  "seen": true,
  "active": true
}
```

con Thunderbird **cerrado** (si está abierto, reescribe `extensions.json` al salir y sobrescribe el
cambio). Es exactamente lo que hace `scripts/install-extension.ps1`, con copia de seguridad
`extensions.json.bak`.

> **Matiz honesto**: en esta sesión, tras habilitarlo, el complemento quedó `active: true` pero su
> servidor no arrancó en los arranques inmediatos siguientes; empezó a servir tras forzar un
> reescaneo de complementos (reemplazar el `.xpi` con Thunderbird cerrado y volver a abrir). En una
> instalación limpia el flujo del script (copiar → abrir → cerrar → habilitar → abrir) fue
> suficiente. Por eso el instalador **verifica** el resultado y no solo el estado del JSON, y por
> eso la instalación desde la interfaz gráfica se documenta como ruta preferida.

---

## 4. Hallazgo 2 — Las Experiment APIs y sus dos puertas

El acceso al correo no usa la API pública de WebExtensions: el complemento declara
`experiment_apis` en su manifiesto, es decir, código con privilegios de chrome. Thunderbird decide
si lo carga en **dos** sitios distintos.

### Puerta A · `AddonSettings.EXPERIMENTS_ENABLED`

`omni.ja → modules/addons/AddonSettings.sys.mjs`:

```js
if (
  !AppConstants.MOZ_REQUIRE_SIGNING ||
  AppConstants.NIGHTLY_BUILD ||
  AppConstants.MOZ_DEV_EDITION ||
  Cu.isInAutomation
) {
  XPCOMUtils.defineLazyPreferenceGetter(AddonSettings, "EXPERIMENTS_ENABLED",
    "extensions.experiments.enabled", true);
} else {
  makeConstant("EXPERIMENTS_ENABLED", false);   // ← versiones oficiales firmadas
}
```

Y su consumidor, `omni.ja → modules/Extension.sys.mjs`:

```js
canUseAPIExperiment() {
  return this.type == "extension" &&
    (this.isPrivileged || lazy.AddonSettings.EXPERIMENTS_ENABLED);
}
```

En Thunderbird, `AppConstants.MOZ_REQUIRE_SIGNING` es **`false`** (los complementos de Thunderbird
no exigen firma, a diferencia de Firefox). Verificado en
`omni.ja → modules/AppConstants.sys.mjs` de la 161.0:

```
MOZ_REQUIRE_SIGNING: false,
NIGHTLY_BUILD: false,
MOZ_DEV_EDITION: false,
MOZ_UPDATE_CHANNEL: "release",
```

Por eso la primera condición se cumple y `EXPERIMENTS_ENABLED` queda como *pref vivo* con valor por
defecto `true`. **En Thunderbird release las Experiment APIs sí están disponibles.** Esto descarta
la explicación fácil ("es la versión release") y obliga a buscar más arriba.

### Puerta B · Supresión por lista blanca (el gate nuevo)

`omni.ja → defaults/pref/all-thunderbird.js`:

```js
pref("extensions.experiments.enabled", true);
pref("extensions.experiments.suppressed", false);
pref("extensions.experiments.allowed", "tbpro-add-on@thunderbird.net,owl@beonex.com");
```

`omni.ja → modules/ExtensionUtilities.sys.mjs`:

```js
const isSuppressedExperiment =
  isExperiment &&
  lazy.EXPERIMENTS_SUPPRESSED &&
  !lazy.EXPERIMENTS_ALLOWED.includes(addon.id) &&
  !addon.temporarilyInstalled;
```

Es decir: si `extensions.experiments.suppressed` pasa a `true` (política, despliegue corporativo o
una actualización de Thunderbird que active la supresión), **cualquier complemento fuera de esa
lista de dos IDs pierde sus Experiment APIs**, aunque esté instalado y activo. Ahí están las 49
herramientas y el servidor local.

Comprobaciones que debe hacer cualquiera que depure esto:

```
extensions.experiments.enabled      → true
extensions.experiments.suppressed   → false        (o el ID en la lista blanca)
extensions.experiments.allowed      → contiene thunderbird-mcp@tkasperczyk.dev
```

Si la supresión está activa y no puedes tocar la política del equipo, la salida es **Thunderbird
ESR** (140.x / 153.x), que el upstream da por verificado, o distribuir el complemento por una vía
que lo registre como instalación de usuario.

---

## 5. Hallazgo 3 — El sandbox `addon_parent` no acepta importESModule + destructuring

Los scripts de Experiment API **no** son módulos ES: se cargan con
`Services.scriptloader.loadSubScriptWithOptions(url, { target: this.global, allowUnsafeURL: true })`
(`omni.ja → modules/ExtensionCommon.sys.mjs`, `SchemaAPIManager.loadModule`).

Ese `target` es un sandbox con **globales inyectados** (`_createExtGlobal`): `ExtensionCommon`,
`ExtensionAPI`, `Services`, `Cc`, `Ci`, `Cu`, `IOUtils`, `PathUtils`, `console`, `ChromeUtils`…

Consecuencia empírica: un `api.js` que empieza así

```js
const { ExtensionCommon } = ChromeUtils.importESModule("resource://gre/modules/ExtensionCommon.sys.mjs");
const { Services }        = ChromeUtils.importESModule("resource://gre/modules/Services.sys.mjs");
var tbDiag = class extends ExtensionCommon.ExtensionAPI { /* … */ };
```

**no carga**, y el síntoma al llamarlo desde el `background.js` es un error sin información:

```
Error: An unexpected error occurred
```

El mismo archivo, usando los globales inyectados, funciona:

```js
var tbDiag = class {                       // sin extends, sin imports
  constructor(extension) { this.extension = extension; }
  getAPI(context) {
    return { tbDiag: { run: async () => JSON.stringify({ pong: true }) } };
  }
};
```

Regla práctica: dentro de `addon_parent` **usa los globales que ya existen** y no re-declares
nombres con `const { … } = ChromeUtils.importESModule(…)`.

> El `api.js` real del complemento (16 700 líneas) sí usa `var mcpServer = class extends
> ExtensionCommon.ExtensionAPI`, exactamente por esto.

---

## 6. Hallazgo 4 y 5 — El diagnóstico se pierde por dos motivos

1. **`IOUtils.writeUTF8Sync` no existe** en este entorno. Al estar dentro de un `try/catch`
   defensivo, el "escribir un archivo como prueba" fallaba en silencio y parecía que el módulo no
   se había cargado. La API correcta es asíncrona: `await IOUtils.writeUTF8(ruta, texto)`.
2. **`Services.console.getMessageArray()` no trae los `console.*` de las páginas de extensión.**
   Solo mostraba mensajes internos (`addons.xpi`, avisos de red). Los `console.log/error` del
   `background.js` y del `api.js` viven en `nsIConsoleAPIStorage`:

```js
const storage = Cc["@mozilla.org/consoleAPI-storage;1"].getService(Ci.nsIConsoleAPIStorage);
storage.getEvents().slice(-80).map(e => `${e.level} ${e.filename}:${e.lineNumber} => ${e.arguments.join(" ")}`);
```

Fue el paso que resolvió el caso: la consola real contenía

```
log …/thunderbird-mcp@tkasperczyk.dev.xpi!/mcp_server/api.js:16200 => Thunderbird MCP server listening on port 8765
log …/thunderbird-mcp@tkasperczyk.dev.xpi!/mcp_server/api.js:16201 => Connection info written to C:\Users\…\Temp\thunderbird-mcp\connection.json
```

Frase clave: **el complemento sí funciona; lo que fallaba era el arranque previo del mismo.**

---

## 7. Hallazgo 6 — La sustitución `resource://` la registra el complemento

Al reconstruir el diagnóstico comprobamos que `resource://thunderbird-mcp/httpd.sys.mjs` **sí**
resuelve y que `ChromeUtils.importESModule` sobre esa ruta devuelve `HttpServer`, `nsHttpServer`,
etc.

No es magia de Thunderbird: el propio `api.js` del complemento registra el mapeo al cargarse

```js
const resProto = Cc["@mozilla.org/network/protocol;1?name=resource"]
  .getService(Ci.nsISubstitutingProtocolHandler);
```

Esto es un indicador de salud muy útil: **si `resource://thunderbird-mcp/` no existe, el `api.js`
del complemento nunca se evaluó**, y el fallo está en las puertas del Hallazgo 2 (o en la carga del
módulo), no en el puente ni en la configuración del cliente.

---

## 8. Anatomía del canal que sí funciona

```
background.js  ── llama ──▶  browser.mcpServer.start()   (Experiment API)
     │                              │
     │                              ├─ registra resource://thunderbird-mcp/
     │                              ├─ importa httpd.sys.mjs
     │                              ├─ escucha en 127.0.0.1:8765…8774
     │                              └─ escribe %TEMP%\thunderbird-mcp\connection.json {port, token, pid}
     │
mcp-bridge.cjs ── relee connection.json en cada fallo de caché ──▶ POST http://127.0.0.1:<port>/
                                                                Authorization: Bearer <token>
```

`connection.json` observado (token recortado):

```json
{"port":8765,"token":"<64 hex>","pid":6660,"profileRoots":["C:\\Users\\<usuario>\\AppData\\Roaming\\Thunderbird\\Profiles\\<perfil>","C:\\Users\\<usuario>\\AppData\\Roaming\\Thunderbird\\Profiles"]}
```

Notas verificadas:

- El puerto es **el primero libre** desde 8765 (10 intentos); nunca debe codificarse.
- El token **rota** en cada arranque; el puente lo redescubre y el cliente nunca lo ve.
- El PID permite distinguir un `connection.json` huérfano de uno vivo (borrarlo es seguro).
- El puente responde `initialize`/`ping` por sí mismo, así que el cliente MCP conecta aunque
  Thunderbird esté arrancando.

---

## 9. Decisiones de configuración que evitan fallos posteriores

| Ajuste | Valor | Razón |
|---|---|---|
| `transport` | `stdio` + `mcp-bridge.cjs` | puerto/token dinámicos; cero secretos en la config |
| `startupTimeoutMs` | `30000` | Thunderbird frío + buzones IMAP grandes tardan en exponer el servidor |
| `toolCallTimeoutMs` | `120000` | `getMessage`, `searchAttachments` y `refreshFolder` pueden superar los 60 s |
| `failOnStartupError` | `true` | fallo visible en vez de herramientas que siempre fallan |
| `cwd` | directorio del upstream | el puente resuelve rutas relativas de adjuntos respecto a su cwd |

Nota sobre DeepSeek Harness: el cliente MCP **sanea el entorno** del proceso hijo
(`/KEY|PASSWORD|SECRET|TOKEN/i` y `DSH_*` se eliminan). No dependas de variables como
`GITHUB_TOKEN`; para credenciales usa plantillas `${credential:REF}`.

---

## 10. Límites de esta investigación

- **No quedó explicado al 100 %** por qué, tras habilitar el sideload, el servidor no arrancó en los
  dos o tres arranques siguientes y sí después de forzar el reescaneo. Se documenta el
  comportamiento observado y el instalador mitiga la incertidumbre verificando el resultado.
- Probado en **una** versión de Thunderbird (161.0, Windows 11) y **un** perfil. Las referencias de
  código son de esa build (`omni.ja`).
- Las rutas de línea citadas corresponden a Thunderbird 161.0 y pueden cambiar entre versiones; los
  nombres de archivo y de funciones son estables.
- No se probaron calendarios ni libretas de direcciones (solo correo, cuentas y carpetas).

---

## 11. Cómo reproducir el diagnóstico

`tools/diagnostico-tb/` contiene el complemento de diagnóstico usado en esta sesión, reducido y
limpio: al arrancar escribe `%TEMP%\tb-mcp-diag.json` con

- `extensions.experiments.*` efectivos,
- estado real del complemento en el gestor (`AddonManager`, no `extensions.json`),
- existencia de `resource://thunderbird-mcp/` y resultado de importar `httpd.sys.mjs`,
- últimos mensajes de `nsIConsoleAPIStorage`.

Instalación (sideload + habilitar, igual que el complemento real):

```powershell
# 1) empaquetar
Compress-Archive tools/diagnostico-tb/* $env:TEMP\tb-diag.zip -Force
# 2) con Thunderbird cerrado, copiar el .xpi al perfil y habilitarlo
#    (o reutilizar scripts/install-extension.ps1 como referencia del paso de extensions.json)
```

Con el JSON en la mano, la pregunta se reduce a tres líneas: ¿está `extensions.experiments`
en orden?, ¿existe `resource://thunderbird-mcp/`?, ¿qué dijo la consola en el arranque?

---

## 12. Referencias verificadas (Thunderbird 161.0, `omni.ja`)

| Archivo | Qué contiene |
|---|---|
| `modules/addons/AddonSettings.sys.mjs` | `EXPERIMENTS_ENABLED` (pref vs constante), `SCOPES_SIDELOAD` |
| `modules/Extension.sys.mjs` | `getIsPrivileged`, `canUseAPIExperiment`, parseo de `experiment_apis`, `computeModuleInit` |
| `modules/ExtensionCommon.sys.mjs` | `loadModule`/`asyncLoadModule` (subscript, no ESM), `_createExtGlobal` (globales inyectados), `_checkGetAPI` |
| `modules/ExtensionUtilities.sys.mjs` | supresión de Experiment APIs, prefs `allowed`/`suppressed` |
| `modules/addons/XPIProvider.sys.mjs` | `isPrivileged`, escaneo de scopes, sideload |
| `defaults/pref/all-thunderbird.js` | valores por defecto de `extensions.experiments.*` |
| `modules/AppConstants.sys.mjs` | `MOZ_REQUIRE_SIGNING`, canal, versión de la build |

Cómo inspeccionarlo en cualquier máquina:

```powershell
Add-Type -AssemblyName System.IO.Compression.FileSystem
$zip = [System.IO.Compression.ZipFile]::OpenRead("C:\Program Files\Mozilla Thunderbird\omni.ja")
$e = $zip.Entries | Where-Object { $_.FullName -eq "modules/addons/AddonSettings.sys.mjs" }
(New-Object System.IO.StreamReader($e.Open())).ReadToEnd()
$zip.Dispose()
```
