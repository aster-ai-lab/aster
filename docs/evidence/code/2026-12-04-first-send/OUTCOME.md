# First-send loading in Studio

The first workbench submission now adopts the session directly and displays the loading skeleton without the normal delay. Routing for that pending submission skips the view snapshot, and model prewarm keeps the composer in its loading state. Submitting clears the home draft as the session is adopted. [Studio PR 20](https://github.com/aster-ai-lab/studio/pull/20) · [Issue #338](https://github.com/aster-ai-lab/aster/issues/338)

In the retained package comparison, a 360 ms history delay produced five empty chat samples in the old archive, four in an intermediate archive and zero in the live-route archive. The intermediate archive called the view-transition API once. The live-route archive made no calls to it. A broader, locally notarized 0.2.5 build also recorded zero blank conversation samples in 34 frames before the first user-message snapshot. [Packaged rendering comparison](packaged-rendering-comparison.json) · [Notarized first-send receipt](notarized-first-send.json)

The focused project-handoff regression passed with the unfinished view-transition fixture. Twenty-five adjacent loading and runtime cases passed. Eight adjacent `AgentChatLocate` cases could not obtain `useDefaultModel` from their existing fixture in either the baseline or the changed tree. With a diagnostic mock, seven passed in both trees and the same persistent pane DOM identity assertion failed. The diagnostic mock was removed. All 183 Studio contracts passed.

```sh
(cd apps/studio && ./node_modules/.bin/vitest run --project renderer \
  src/renderer/pages/agents/__tests__/AgentPage.test.tsx -t 'retains the selected project')
(cd apps/studio && ./node_modules/.bin/vitest run --project renderer \
  src/renderer/components/chat/shell/__tests__/ConversationCenterState.test.tsx \
  src/renderer/pages/agents/__tests__/useAgentChatRuntimeState.test.tsx)
just studio-contracts
```

## Explicitly not claimed

The image counts describe the samples in a synthetic interaction with a loopback model. Actual public-release first-send behavior and frames between observed samples remain unverified.
