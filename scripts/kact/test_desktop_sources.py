"""Synthetic native histories for the Desktop access tests."""
import json
from pathlib import Path


CLAUDE_ID = "11111111-1111-4111-8111-111111111111"
CODEX_ID = "22222222-2222-4222-8222-222222222222"


def write_external_history(home: Path, workspace: Path) -> None:
    claude_dir = home / ".claude" / "projects" / "demo project"
    claude_dir.mkdir(parents=True)
    (claude_dir / f"{CLAUDE_ID}.jsonl").write_text(
        json.dumps({
            "type": "user",
            "cwd": str(workspace),
            "message": {"content": [{"type": "text", "text": "external claude note"}]},
        }) + "\n",
        encoding="utf-8",
    )
    codex_dir = home / "codex-home" / "sessions" / "2026" / "12" / "30"
    codex_dir.mkdir(parents=True)
    (codex_dir / f"rollout-2026-12-30T00-00-00-{CODEX_ID}.jsonl").write_text(
        json.dumps({
            "type": "event_msg",
            "payload": {"type": "user_message", "message": "external codex note", "cwd": str(workspace)},
        }) + "\n",
        encoding="utf-8",
    )
