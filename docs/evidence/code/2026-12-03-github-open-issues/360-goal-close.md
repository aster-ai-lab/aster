# Goal close refusal in a native terminal

The local `de402d9e518b` pair was built for macOS ARM64 and reported CLI 0.5.0, ACP 9.4.0 and shared build ID `aster-cli-pair-v1:e8214a78333d61c7c0f44b1fb9f3eb60558f5007:aarch64-apple-darwin`. The fixture used a loopback provider, a disposable workspace and one bounded background process.

One background process ended without a known exit code. The supervisor named the task, its `background-process-settlement` effect, and the missing exit code. The workspace observation was complete and the process result stayed unknown. `/goal resume` returned in 0.562 seconds with one failed child scope. The Goal stayed in reconciliation. A second prompt returned `already has an active operation`, giving a negative control for a falsely released Core permit.

The real 124×37 fullscreen PTY showed `Turn failed in 1.2s`, one failed subagent and the idle follow-up composer. It rendered the retained-operation error after a deliberate second prompt. A separate ACP control left a bounded background process running until Run closure; cancellation settled its process result and both prompts returned `end_turn`.

## Explicitly not claimed

The source report's HTTP task had already settled as cancelled. The fixture reproduced the outer close refusal with a different inner cause. The initial terminal error still shows aggregate counts and a retry suggestion. The original inner resource and the exact published archive remain outside this replay.
