"""Harbor installed-agent adapter for Aster Code's `aster-acp --unattended` binary.

Harbor owns the task image, instruction delivery, time limits, artifacts, and
verifier. This adapter uploads the locally built Linux `aster-acp` binary, the
evaluation ACL, and the stdlib ACP stdio driver (`acp_tb_driver.py`), then drives
`aster-acp --unattended` against the graded workspace.
"""

from __future__ import annotations

import hashlib
import os
import shlex
from pathlib import Path
from typing import Any

from harbor.agents.installed.base import with_prompt_template
from harbor.environments.base import BaseEnvironment
from harbor.models.agent.context import AgentContext

from aster_agent import AsterCodeAgent, _REMOTE_CONFIG, _REMOTE_INSTRUCTION, _REMOTE_RESULT, _REMOTE_ROOT

_REMOTE_ACP_BIN = _REMOTE_ROOT / "aster-acp"
_REMOTE_DRIVER = _REMOTE_ROOT / "acp_tb_driver.py"
_REMOTE_HOME = _REMOTE_ROOT / "home"
_DRIVER_HOST_PATH = Path(__file__).with_name("acp_tb_driver.py")


def _sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


class AsterCodeAcpAgent(AsterCodeAgent):
    """Harbor adapter running locally compiled `aster-acp --unattended` over ACP stdio."""

    def __init__(self, *args: Any, **kwargs: Any) -> None:
        super().__init__(*args, **kwargs)
        self._acp_sha256: str | None = None
        self._acp_version: str | None = None

    @staticmethod
    def name() -> str:
        return "aster-acp"

    def version(self) -> str | None:
        return self._acp_version or os.environ.get("ASTER_ACP_VERSION")

    async def configure(self, environment: BaseEnvironment) -> None:
        acp_bin = self._require_host_file(
            "ASTER_ACP_BINARY",
            "path to the static Linux aster-acp binary",
        )
        config = self._require_host_file(
            "ASTER_CONFIG",
            "path to the evaluation ACL",
        )
        if not _DRIVER_HOST_PATH.is_file():
            raise FileNotFoundError(f"missing ACP driver script: {_DRIVER_HOST_PATH}")

        self._acp_sha256 = _sha256(acp_bin)

        await self.exec_as_root(
            environment,
            command=(
                f"mkdir -p {shlex.quote(str(_REMOTE_ROOT))} "
                f"{shlex.quote(str(_REMOTE_HOME))} /logs/agent && "
                "chmod 755 /logs 2>/dev/null || true"
            ),
        )
        await environment.upload_file(str(acp_bin), str(_REMOTE_ACP_BIN))
        await environment.upload_file(str(config), str(_REMOTE_CONFIG))
        await environment.upload_file(str(_DRIVER_HOST_PATH), str(_REMOTE_DRIVER))
        await self.exec_as_root(
            environment,
            command=(
                f"chmod 755 {shlex.quote(str(_REMOTE_ACP_BIN))} {shlex.quote(str(_REMOTE_DRIVER))} && "
                f"chmod 644 {shlex.quote(str(_REMOTE_CONFIG))} && "
                f"chmod 777 {shlex.quote(str(_REMOTE_HOME))}"
            ),
        )

        # Verify the uploaded static binary and stdlib driver runtime work inside the container.
        ver_res = await self.exec_as_root(
            environment,
            command=f"{shlex.quote(str(_REMOTE_ACP_BIN))} --version && python3 --version",
        )
        ver_lines = [line.strip() for line in (ver_res.stdout or "").splitlines() if line.strip()]
        self._acp_version = ver_lines[0] if ver_lines else None
        if not self._acp_version:
            arch_res = await self.exec_as_root(environment, command="uname -m")
            raise RuntimeError(
                f"uploaded aster-acp binary failed `--version` in container "
                f"(container arch={(arch_res.stdout or '').strip()!r}, stderr={(ver_res.stderr or '').strip()!r})"
            )

        skills = os.environ.get("ASTER_SKILLS_DIR")
        if skills:
            skills_path = Path(skills).expanduser()
            if not skills_path.is_dir():
                raise FileNotFoundError(f"ASTER_SKILLS_DIR not found: {skills_path}")
            await environment.upload_dir(str(skills_path), str(_REMOTE_ROOT / "skills"))

    @with_prompt_template
    async def run(
        self,
        instruction: str,
        environment: BaseEnvironment,
        context: AgentContext,
    ) -> None:
        del context
        workspace = await self._workspace(environment)

        instruction_host = self.logs_dir / "instruction.md"
        instruction_host.write_text(instruction, encoding="utf-8")
        await environment.upload_file(str(instruction_host), str(_REMOTE_INSTRUCTION))
        await self.exec_as_root(
            environment,
            command=f"chmod 644 {shlex.quote(str(_REMOTE_INSTRUCTION))}",
        )

        max_ms = os.environ.get("ASTER_TERMINAL_BENCH_MAX_EXECUTION_MS") or "28800000"
        driver_timeout = str(max(int(max_ms) // 1000 + 120, 300))

        cmd = [
            "python3",
            str(_REMOTE_DRIVER),
            "--binary",
            str(_REMOTE_ACP_BIN),
            "--config",
            str(_REMOTE_CONFIG),
            "--cwd",
            workspace,
            "--prompt-file",
            str(_REMOTE_INSTRUCTION),
            "--result-file",
            str(_REMOTE_RESULT),
            "--logs-dir",
            "/logs/agent",
            "--max-execution-ms",
            max_ms,
            "--timeout",
            driver_timeout,
        ]
        model = os.environ.get("ASTER_TB_DEFAULT_MODEL", "").strip()
        if model:
            cmd.extend(["--model", model])
        effort = os.environ.get("ASTER_ACP_REASONING_EFFORT", "").strip()
        if effort:
            cmd.extend(["--reasoning-effort", effort])
        eng_policy = os.environ.get("ASTER_ACP_ENGINEERING_POLICY", "").strip()
        if eng_policy:
            cmd.extend(["--engineering-policy", eng_policy])
        if os.environ.get("ASTER_ACP_GOAL_CONTINUATION", "").strip() == "0":
            cmd.append("--no-goal-continuation")

        env = {
            "HOME": str(_REMOTE_HOME),
            "GROK_HOME": str(_REMOTE_HOME / "grok"),
            "ASTER_CONFIG": str(_REMOTE_CONFIG),
            "ASTER_ALLOW_PROCESS_HOST_SANDBOX": "1",
            "ASTER_DISABLE_GROK_ACCOUNT": "1",
            "ASTER_DISABLE_CURSOR_ACCOUNT": "1",
            "ASTER_DISABLE_CODEX_ACCOUNT": "1",
            "ASTER_DISABLE_QUARK_ACCOUNT": "1",
            "ASTER_LLM_STREAM_IDLE_TIMEOUT_MS": os.environ.get(
                "ASTER_LLM_STREAM_IDLE_TIMEOUT_MS", "120000"
            ),
        }
        for key in (
            "ASTER_TB_DEFAULT_MODEL",
            "DEEPSEEK_API_KEY",
            "OPENAI_API_KEY",
            "ANTHROPIC_API_KEY",
            "HTTPS_PROXY",
            "HTTP_PROXY",
            "NO_PROXY",
            "ALL_PROXY",
        ):
            value = os.environ.get(key)
            if value:
                env[key] = value

        quoted = " ".join(shlex.quote(part) for part in cmd)
        await self.exec_as_agent(
            environment,
            command=(
                f"set -o pipefail; {quoted} 2>&1 | "
                "tee /logs/agent/aster.stdout.log; "
                "status=${PIPESTATUS[0]}; "
                "exit $status"
            ),
            env=env,
            cwd=workspace,
        )

    def populate_context_post_run(self, context: AgentContext) -> None:
        super().populate_context_post_run(context)
        metadata = dict(context.metadata or {})
        metadata["aster_acp_build"] = {
            "version": self._acp_version,
            "binary_sha256": self._acp_sha256,
        }
        context.metadata = metadata
