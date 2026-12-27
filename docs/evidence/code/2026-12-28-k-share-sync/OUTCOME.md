# Paused sharing on the offline K pair

On macOS arm64, the paired CLI and ACP built from `0a5118c0e` displayed
the completed reply before the loopback provider received the retention
request. The populated-session check observed three requests against a
baseline of two. Tracing the same synthetic turn also showed the follow-up
request arriving after the reply. The test now establishes the four-request
baseline within the original screen deadline before sending `/share`.
It checks the model request count again after exiting and still requires
zero account calls.

With `ASTER_K_PAIR` set to the verified pair's bin directory, run
`python3 -Bu -m unittest -v test_k_share test_k_share test_k_share`
with `PYTHONPATH=scripts/kact`. All six tests passed using Python 3.12.

## Explicitly not claimed

No change to sharing behavior, online service check, or qualification of
another build or operating system.
