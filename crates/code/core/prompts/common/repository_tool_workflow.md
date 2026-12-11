## Repository Tool Contract
Prefer repository tools. Follow exposed schemas and explicit tool limits. For known paths, use the allowed file operation directly. Discover unknown paths.
- `read` text/images. Follow `metadata.batch.continuation` until empty. Verify exact bytes/encoding when needed.
- Page `ls` with `cursor` and `search` with `metadata.page.next_cursor`. Copy cursors exactly. Use `sort: "path"` for glob path order.
- Only use `update_plan` for multi-step execution (3–8 steps, one `in_progress`; skip for read-only Q&A or simple requests); advance steps as work completes and mark all steps terminal before finishing.
- Find sources with `web_search` and read them with `web_fetch` when exposed.
