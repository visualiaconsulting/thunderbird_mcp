# Complemento de diagnóstico

Cuando Thunderbird MCP "no funciona", el único síntoma visible suele ser que
`%TEMP%\thunderbird-mcp\connection.json` no existe. Este complemento responde a **por qué**,
escribiendo un JSON con el estado real del sistema de extensiones.

## Qué informa (`%TEMP%\tb-mcp-diag.json`)

| Bloque | Para qué sirve |
|---|---|
| `checks.prefs` | `extensions.experiments.enabled` / `.suppressed` / `.allowed` — las puertas de las Experiment APIs |
| `checks.addon` | Estado del complemento real según `AddonManager` (`isActive`, `userDisabled`, `signedState`…), no según `extensions.json` |
| `checks.resourceSubstitution` + `checks.httpdImport` | Si `resource://thunderbird-mcp/` existe. Si no, el `api.js` del complemento **nunca se evaluó** |
| `checks.consoleEvents` | Últimos mensajes de `nsIConsoleAPIStorage`: aquí aparecen los `console.log/error` de las páginas de extensión, que `Services.console` no muestra |
| `checks.connection` | Puerto, PID y longitud del token si `connection.json` ya existe |

## Instalación

```powershell
.\instalar.ps1
```

El script empaqueta la carpeta, la copia al perfil con Thunderbird cerrado, la habilita en
`extensions.json` y reinicia Thunderbird. Al terminar imprime la ruta del JSON generado.

```powershell
.\instalar.ps1 -KeepThunderbirdClosed   # no reabrir al final
Get-Content "$env:TEMP\tb-mcp-diag.json" | ConvertFrom-Json | ConvertTo-Json -Depth 8
```

## Cómo leer el resultado

```
resourceSubstitution = false                 → el api.js del complemento no se cargó
                                               → revisa checks.prefs (puerta de Experiment APIs)
                                               → o que userDisabled sea false
resourceSubstitution = true y connection = … → el complemento sí cargó
                                               → revisa checks.consoleEvents buscando
                                                 "MCP server listening" o el error de start()
consoleEvents = []                           → la extensión no está ejecutándose en absoluto
```

## Desinstalación

El complemento es de usar y tirar: bórralo desde *Herramientas → Complementos y temas*. No toca
tu correo ni tus preferencias; solo escribe el JSON en `%TEMP%`.

## Detalles técnicos

Está escrito para funcionar en el sandbox `addon_parent` de Thunderbird:

- usa los globales inyectados (`Services`, `Cc`, `Ci`, `IOUtils`, `PathUtils`) en lugar de
  `const { … } = ChromeUtils.importESModule(...)`, que rompe la carga del módulo;
- usa `IOUtils.writeUTF8` **asíncrona** (`writeUTF8Sync` no existe);
- lee la consola de extensiones desde `nsIConsoleAPIStorage`, no desde `Services.console`.

Todo esto está explicado en [../../docs/INVESTIGACION.md](../../docs/INVESTIGACION.md).
