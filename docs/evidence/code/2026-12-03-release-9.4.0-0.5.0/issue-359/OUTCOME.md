# Issue #359 macOS CLI tag qualification

The final `aster-cli-v0.5.0` build and its ACP `9.4.0` companion passed both frozen fullscreen PTY cases on macOS arm64. A real Bash write completed before the child failed with a controlled HTTP 400 or was stopped from the Tasks pane. Each exit produced one complete `subagent.settled` for the exact file digest. In both cases the parent read that file in the same session, finished its follow-up and reported no `tool_effect_unresolved`. Both fixture processes exited 0. [Failure follow-up frame](pty-failed-followup.txt) · [Cancel control frame](pty-cancelled-task.txt) · [Cancellation follow-up frame](pty-cancelled-followup.txt)

The verified build wrapper contains only `aster` and `aster-acp`. Its GitHub Actions size and SHA-256 matched the downloaded ZIP. Both native executables reported the same BUILD_ID. The release commit, captured cases, executable SHA-256 digests and frozen script SHA-256 are retained in the [machine receipt](provenance-and-results.json).

Both executables in the canonical `aster-cli-v0.5.0-macos.tar.gz` are byte-identical to the tested wrapper executables. The two frozen PTY results apply to the binaries in that package. [Independent archive binding](canonical-byte-equality.json)

## Explicitly not claimed

These are disposable scenarios with one background child and one follow-up, run against the official tag-build wrapper whose executable bytes match the canonical macOS archive. The reporter's historical 0.4.4 session and any unresolved historical obligations were untouched. Complete evidence permitted these two child settlements. Unknown or incomplete effects still retain their obligations.
