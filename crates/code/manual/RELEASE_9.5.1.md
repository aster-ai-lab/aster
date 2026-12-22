# Aster Core and ACP 9.5.1 and Aster CLI 0.6.2

- Unattended ACP runs keep host state outside the graded workspace and
  away from temporary cleanup globs. Losing the durable fact store stops
  the run with a `fact_store_unavailable` terminal outcome, JSON-RPC
  error `-32042` and diagnostics in the requested result file (#404).
- Core returns recoverable, paired tool errors for empty, whitespace-only,
  oversized or control-containing tool names. The rejected calls do not
  execute. Durable tool facts retain strict validation (#405).
- Core handles signalled background tasks and scopes transient artifacts
  to their owning run (#402, #403). The terminal client also includes
  updates to form handling, streaming and retrieval.
- The Aster CLI 0.6.2 distribution pairs the `aster` TUI with
  `aster-acp` 9.5.1 and the offline embedding assets from this release.
