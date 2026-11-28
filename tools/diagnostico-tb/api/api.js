"use strict";

/**
 * Complemento de diagnóstico para Thunderbird MCP.
 *
 * Por qué existe: cuando el complemento real falla, el único síntoma suele ser
 * "no hay connection.json". Este experimento (con privilegios de chrome) lee el
 * estado real del sistema de extensiones y lo escribe en un archivo, sin abrir
 * la consola de desarrollador.
 *
 * IMPORTANTE (ver docs/INVESTIGACION.md, hallazgo 3): dentro del sandbox
 * `addon_parent` NO uses `const { X } = ChromeUtils.importESModule(...)` para
 * nombres que ya están inyectados como globales (ExtensionCommon, Services,
 * IOUtils, Cc, Ci, Cu…). Rompe la carga del módulo con un error genérico.
 * Usa los globales directamente.
 */

const TARGET_ID = "thunderbird-mcp@tkasperczyk.dev";
const OUT_NAME = "tb-mcp-diag.json";

function errText(e) {
  if (!e) return String(e);
  try {
    return `${e.name || "Error"}: ${e.message || e}`;
  } catch {
    return String(e);
  }
}

async function collect() {
  const checks = {};

  // 1) Preferencias que gobiernan las Experiment APIs.
  const prefNames = [
    "extensions.experiments.enabled",
    "extensions.experiments.suppressed",
    "extensions.experiments.allowed",
    "xpinstall.signatures.required",
  ];
  checks.prefs = {};
  for (const name of prefNames) {
    try {
      checks.prefs[name] = Services.prefs.getStringPref(name, "<no definida>");
      if (Services.prefs.getPrefType(name) === Ci.nsIPrefBranch.PREF_BOOL) {
        checks.prefs[name] = Services.prefs.getBoolPref(name);
      }
    } catch (e) {
      checks.prefs[name] = errText(e);
    }
  }

  // 2) Estado real del complemento según el gestor, no según extensions.json.
  try {
    const { AddonManager } = ChromeUtils.importESModule(
      "resource://gre/modules/AddonManager.sys.mjs"
    );
    const found = await AddonManager.getAddonsByIDs([TARGET_ID]);
    const addon = found && found[0];
    checks.addon = addon
      ? {
          id: addon.id,
          version: addon.version,
          isActive: addon.isActive,
          userDisabled: addon.userDisabled,
          appDisabled: addon.appDisabled,
          signedState: addon.signedState,
          temporarilyInstalled: addon.temporarilyInstalled,
        }
      : { error: "el complemento no está instalado en este perfil" };
  } catch (e) {
    checks.addon = errText(e);
  }

  // 3) La sustitución resource:// la registra el propio complemento al cargar su api.js.
  //    Si no existe, su módulo nunca se evaluó y el fallo está antes del servidor.
  try {
    const resourceProtocol = Cc[
      "@mozilla.org/network/protocol;1?name=resource"
    ].getService(Ci.nsISubstitutingProtocolHandler);
    checks.resourceSubstitution =
      resourceProtocol.hasSubstitution("thunderbird-mcp");
    if (checks.resourceSubstitution) {
      try {
        const mod = ChromeUtils.importESModule(
          "resource://thunderbird-mcp/httpd.sys.mjs"
        );
        checks.httpdImport = "ok: " + Object.keys(mod).join(", ");
      } catch (e) {
        checks.httpdImport = errText(e);
      }
    }
  } catch (e) {
    checks.resourceSubstitution = errText(e);
  }

  // 4) Mensajes de las páginas de extensión: viven en nsIConsoleAPIStorage,
  //    NO en Services.console (esa es otra cola).
  try {
    const storage = Cc[
      "@mozilla.org/consoleAPI-storage;1"
    ].getService(Ci.nsIConsoleAPIStorage);
    const events = storage.getEvents();
    checks.consoleEventCount = events.length;
    checks.consoleEvents = events.slice(-60).map(event => {
      let args = "";
      try {
        args = (event.arguments || [])
          .map(value => {
            if (typeof value === "string") return value;
            try {
              return JSON.stringify(value);
            } catch (jsonError) {
              return String(value);
            }
          })
          .join(" ");
      } catch (e) {
        args = "?";
      }
      return `${event.level || ""} ${event.filename || ""}:${
        event.lineNumber || 0
      } => ${args}`;
    });
  } catch (e) {
    checks.consoleEvents = errText(e);
  }

  // 5) Archivo de conexión del servidor MCP, si ya existe.
  try {
    const connectionPath = PathUtils.join(PathUtils.tempDir, "thunderbird-mcp", "connection.json");
    if (await IOUtils.exists(connectionPath)) {
      const raw = await IOUtils.readUTF8(connectionPath);
      const parsed = JSON.parse(raw);
      checks.connection = {
        path: connectionPath,
        port: parsed.port,
        pid: parsed.pid,
        tokenLength: typeof parsed.token === "string" ? parsed.token.length : 0,
      };
    } else {
      checks.connection = { path: connectionPath, error: "no existe" };
    }
  } catch (e) {
    checks.connection = errText(e);
  }

  return checks;
}

var tbDiag = class {
  constructor(extension) {
    this.extension = extension;
  }

  getAPI(context) {
    return {
      tbDiag: {
        run: async () => {
          const report = { generatedAt: new Date().toISOString(), host: "Thunderbird" };
          try {
            report.checks = await collect();
          } catch (e) {
            report.error = errText(e);
          }

          const outputPath = PathUtils.join(PathUtils.tempDir, OUT_NAME);
          try {
            // IOUtils.writeUTF8 es ASÍNCRONA; writeUTF8Sync no existe.
            await IOUtils.writeUTF8(outputPath, JSON.stringify(report, null, 2));
            report.writtenTo = outputPath;
          } catch (e) {
            report.writeError = errText(e);
          }
          return JSON.stringify(report);
        },
      },
    };
  }
};
