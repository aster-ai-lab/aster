# Aster K on Kylin V10 SP1 2503

On 2026-12-27, kact 0.7.2 started the x86_64 live guest from an empty
VM directory, compiled both K programs, installed the candidate on its
writable build disk and ran the installed binaries. The guest shut down
and the host exported and checked the package. All three steps in the
[workflow](../../../../.kact/kylin-k.yml) passed. For repeat runs, see the
[build and installation guide](../../../../scripts/kact/kylin/README.md).

The checkout included local K CLI sources on top of
`7967a12b2d8604e6d40b0c3d1c69a01942f12478`. The candidate uses K 0.9.3,
KTUI 1.0.0, Aster 0.6.3 and ACP 9.5.1. Compilation used guest GCC 9.3
with a final `-O0` flag. The private loader was used only to run the
compiler. Both installed ELF files require at most glibc 2.29 on the guest
with glibc 2.31. The build has no release designation.

The final archive is `aster-k-kylin-2503-x86_64.tar.gz`, 36,456,577 bytes.
Its SHA-256 is `f6c384c8204dd49245cdf0a18515e1aae14b4edd4a19e547db83dc5b8759366e`.
The host matched all 336 source and configuration inputs and the Linux K
compiler against the offline kit. It rejected both a wrong binary digest
and an incorrect pair identifier. The separate first run passed the same
runtime checks. Both runs have identical input manifests, lock files and
pair identifiers. Their executables contain different temporary source
paths, and the archives differ at the byte level.

| Evidence | Verified behavior |
| --- | --- |
| [kact](kact.log) and [guest](guest.log) | Boot, build, installation, tests, disk check and export. The importer's generic Linux label is superseded by the [guest release record](system.txt). |
| [Compiler](compile.log) and [inputs](inputs.sha256) | Both K main files built inside the VM with offline dependency locks. |
| [Pair](pair.json) and [installation](checks.json) | Both help commands, versions, matching identities, seven files, ACP replay, ordinary and streaming Unicode responses. Unsupported YAML exits 2 without a model call. |
| [Terminal](pty.json) | A real sibling ACP process, two Chinese prompts, retained context, clean exit and restored terminal mode. |
| [Host](host-check.log) and [tests](unit.log) | Package contents, ELF dependencies, negative integrity tests and seven VM checks. |

The initial build tests used isolated profiles and a loopback model.
The candidate was installed in a user directory and remains unpublished.

## Live Kimi follow-up on 2026-12-27

After the offline build, kact restarted the same Kylin guest. Both installed
executable hashes and the build ID matched the final archive. The live run
used the `kimi-03/k3.2-flash` entry in `~/.aster/config.acl`. A host-side
meter sent the original JSON bodies to the configured HTTPS endpoint with
certificate verification. The provider credential stayed on the host.

The [live receipts](live-kimi.json) show four correct answers. The CLI
read a randomly generated project code with the read tool. After the
test deleted the file, the CLI resumed the same session and returned the
same code. Two Chinese prompts in the full-screen terminal tested context
and reordering. The guest verified the sibling ACP process and terminal
restoration. All five streaming calls returned HTTP 200 and reported
`k3.2-flash`. One stream requested the tool and four supplied answers.

Of ten upstream requests, eight returned HTTP 200 and two returned 400.
A separate offline reproduction matched the exact request body digests
for the forced session-title tool calls (1 and 6) and the successful
no-tool retries (3 and 8). The guest-side relay also printed a local
connection exception during terminal teardown. The meter recorded all
five stream finishes and usage trailers, both terminal answers matched,
and the client exited with status zero. The guest was powered off and the
temporary relay stopped after the tests.
