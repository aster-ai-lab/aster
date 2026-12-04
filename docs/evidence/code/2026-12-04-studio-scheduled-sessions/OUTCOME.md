# Paused schedules and first opening of completed sessions

Studio `main` includes the verified signed commits `9981ff8e7` and `1fc22c7d3`. The parent pointer advances from `71957b021` to the Studio merge commit `5773e5ffb`. The existing clean Studio checkout passed `just studio-land-check` for that range. [Paused schedule PR](https://github.com/aster-ai-lab/studio/pull/15) · [Session reopening PR](https://github.com/aster-ai-lab/studio/pull/16)

The Apple-notarized 0.2.5 macOS ARM64 candidate executed an Asia/Tokyo cron and a 60-second interval. After pausing, detail, list and schedule MCP returned `null` for `nextRun`. Reopening the Automation detail still hid the old time. Each original due slot passed without another run, including 15 additional seconds of observation. After resuming, the views agreed on a later time and each schedule completed exactly one new run. [Issue #357](https://github.com/aster-ai-lab/aster/issues/357) · [Native pause and resume receipt](paused-schedules.json)

Opening the one-shot and reused interval sessions from Run History showed zero false recovery notices across 141 captured frames. The reused session preserved two scheduled replies and stored the new manual reply in the same session. The control with the provider disabled recorded the expected recovery notice in 61 captured frames and retained its original reply. [Issue #358](https://github.com/aster-ai-lab/aster/issues/358) · [First-opening receipt](scheduled-session-opening.json)

At the merged Studio pin, all 183 Studio contracts and 68 focused renderer tests passed with one existing skip. The staged gitlink also passed the repository guard.

```sh
just studio-land-check
just studio-contracts
```

## Explicitly not claimed

The reported window measurements come from the working-checkout 0.2.5 candidate, one Mac and a loopback model. The parent pin ships the source changes. Public release and acceptance of the updated desktop package remain pending.
