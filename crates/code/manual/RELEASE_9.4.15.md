# Core and ACP 9.4.15 and Aster CLI 0.5.17

- Read and search now report malformed tool output references before checking
  session retention. The error gives the expected and actual digest lengths
  and asks for the complete path from the previous tool result (#388).
- JavaScript program preflight now distinguishes global fetch calls from
  strings, comments and tool methods. `ctx.tools.web_fetch` goes through
  the normal permission check. Calling `ctx.web_fetch` displays the
  supported method name (#389).

CLI 0.5.17 includes the matching ACP 9.4.15 companion.
