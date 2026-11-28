/* global browser */
// El experimento hace el trabajo; este script solo lo dispara al cargar.
(async () => {
  try {
    const result = await browser.tbDiag.run();
    console.log("tb-mcp-diag:", result);
  } catch (e) {
    console.error("tb-mcp-diag: falló el diagnóstico:", e);
  }
})();
