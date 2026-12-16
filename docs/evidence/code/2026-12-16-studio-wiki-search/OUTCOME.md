# Web search after an empty Studio wiki lookup

## Reproduction

Studio returns a JSON object from `search_wiki`. The standalone tool also
supports the plain strings `not-ready` and `no-match`. The original Core
classifier treated the JSON object below as a local answer and told the
caller that saved notes matched. It skipped the web search for that call.

```json
{"sessionId":"test","scope":"current","query":"example","phase":"not-ready","searched":0,"pending":0,"complete":false,"nextCursor":null,"hits":[]}
```

The CLI and Studio share the Core classifier. The regression tests cover a
pending index and a published index with zero hits, as well as a nonempty
result and a tool error. The tests use synthetic inputs.

## Observations from the original run

The sample comprised six document tasks, five translated GAIA paper
examples, and five DeepResearch Bench prompts. Studio 0.2.5 used Kimi
K3.1 Pro on macOS. All 16 sessions produced files with operator assistance.
Only the ten research and question-answering tasks used web search.

| Observation | Count | Scope |
| --- | ---: | --- |
| Empty local result reported as a match | 162 of 288 web search calls | All 10 tasks using search |
| Search result lists returned | 82 of 288 | Presence of results only |
| Explicit search errors | 44 of 288 | 43 empty result sets and one empty query |
| Web fetch errors | 133 of 422 fetches | 8 of 10 tasks using the web |
| Approved actions | 88 across 16 sessions | Includes scripted approvals and 55 shell calls |
| Cache creation errors in command logs | 6 sessions | 4 document and 2 research tasks |
| Research task duration | 14.6 to 34.0 minutes per task | Includes approval waits |

In seven sessions, 125 subsequent search calls repeated a previously
misclassified query and got past the local lookup. Those calls include
search errors. The count does not measure avoidable model calls.

The 162 misclassifications carried a success status. They are separate
from 199 explicit errors across 1,214 tool records, which include internal
lookups and planning. No queries, credentials, session identifiers or
user files from the run are included here.

## Local verification

Base commit `0ffc3a6f`, macOS arm64, Rust 1.97.1. The pinned Studio
submodule was initialized. Local Cargo checks used six build jobs,
incremental compilation off and debug information disabled for development
and test profiles.

Before the fix, `cargo test --locked -p aster-core --lib saved_notes`
passed three tests and failed the new empty-response regression.
An offline replay extracted the JSON prefix of each matching successful
`web_search` record and passed it to `local_first_outcome` with
`is_error = false`. The same 162 inputs yielded the following decisions.

| Decision | Base | With fix |
| --- | ---: | ---: |
| Return a local answer | 162 | 0 |
| Continue to web search | 0 | 162 |

The replay used local records. The checked-in regression tests reproduce
the decision using synthetic fixtures without a model or network access.

| Command | Result |
| --- | --- |
| `cargo fmt --all -- --check` | Passed |
| `python3 tests/workspace_dependencies.py` | 8 passed |
| `python3 tests/studio_checkout.py` | 1 passed |
| `cargo test --locked -p aster-core --lib tools::builtin::web_search::tests` | 52 passed, 1 failed, 4 ignored in parallel |
| Same test binary and filter with `--test-threads=1` | 53 passed, 4 ignored |
| Same binary with `--exact tools::builtin::web_search::tests::headless_engine_request_does_not_spawn_moli` | 1 passed |
| `cargo test --locked -p aster-core --features headless-search --lib tools::builtin::web_search::tests` | 61 passed, 4 ignored |

The parallel failure was in the macOS process inventory assertion.
It compares all descendants of the test binary while other tests run.
In three observed parallel reruns, each failure listed at least one PID
identified as `scutil` during the run. Both new tests passed in each post-fix suite run.
The process inventory assertion is unchanged.

## Explicitly not claimed

The replay tests the routing decision only. We did not rerun the full
Studio sample, measure end-to-end performance gains, grade the research
reports, or test other operating systems locally. The patch leaves provider
retries, action approvals, workspace permissions and cache configuration
unchanged.
