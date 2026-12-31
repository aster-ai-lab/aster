# Windows drive-letter case and separator normalization for workspace & directory grants (#418)

macOS arm64, K 0.9.3 offline, Python 3.13.
The isolated source export (`target/issue-winpath-418`) excludes pending changes in the development checkout.

## Reproduction and results

- Added `tools::same_prefix` in `k/packages/aster_core/workspace.k` and used it in `tools::inside` and `tools::resolve` so Windows drive letters compare case-insensitively (`D:\` vs `d:\`) and `/` vs `\` separators are treated equivalently when matching workspace and granted directory prefixes, while keeping POSIX path matching strictly case-sensitive.
- Prevented double separator insertion in `tools::resolve` when the root already ends in `\`.
- Isolated K build (`target/issue-winpath-418`):
  - `k test tests/permissions_test.k --offline --build --timeout 180 --json`: 13/13 passed, including `test_inside_matches_windows_drive_case_and_separators` (verifying `D:\Projects\Data` vs `d:\Projects\Data\file.txt`, `D:/Projects/Data/sub/file.txt`, `d:/Projects/Data`, cross-drive rejection `C:\Users\dev\ws` vs `D:\Projects\Data\file.txt`, sibling prefix rejection `D:\Projects\Data2`, and POSIX case sensitivity `/Users/dev/ws` vs `/users/dev/ws/file.txt`).
  - Formal verification (`python3 scripts/kact/formal.py --output target/issue-winpath-418/formal-out-2`): passed — 306 SMT obligations verified and replayed, 257336 TLA+ states in 14 bounded models, `cert_verified: true`.

## Explicitly not claimed

Native Windows runtime execution on Windows 11 with real `C:\` / `D:\` drives was not executed on this macOS arm64 host.
