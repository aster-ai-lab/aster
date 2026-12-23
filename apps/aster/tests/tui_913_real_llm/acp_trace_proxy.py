#!/usr/bin/python3
"""Test-only, byte-preserving ACP relay; retain prompt identities, never content."""

import hashlib
import json
import os
import re
import selectors
import signal
import subprocess
import sys
import time


def prompt_digest(prompt):
    if not isinstance(prompt, list) or not all(
        isinstance(block, dict) and block.get("type") == "text"
        and isinstance(block.get("text"), str) for block in prompt
    ):
        return None
    text = "\n".join(block["text"] for block in prompt)
    material = b"aster.test.tui-prompt.v1\0" + text.encode("utf-8")
    return "sha256:" + hashlib.sha256(material).hexdigest()


def structured_mutation_gate(packet):
    """v9.5.1 ACP classification kept separate from the legacy string oracle."""
    error = packet.get("error")
    if "result" in packet or not isinstance(error, dict) or error.get("code") != -32603:
        return False
    data = error.get("data")
    if not isinstance(data, dict) or set(data) != {"code", "kind", "error_kind", "retryable", "message"}:
        return False
    if data["retryable"] is not False or not all(
        data[key] == "completion_gate" for key in ("code", "kind", "error_kind")
    ):
        return False
    message = data["message"]
    return isinstance(message, str) and re.match(
        r"completion gate: workspace mutation [0-9a-f]{64}(?: [^\r\n]+)?"
        r" has no bound Passed verification and no host waiver\. Assistant text does not count\.",
        message,
    ) is not None


def main():
    binary = os.environ["ASTER_TUI_TEST_ACP_REAL"]
    path = os.environ["ASTER_TUI_TEST_ACP_TRACE"]
    fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
    trace = os.fdopen(fd, "w", buffering=1)
    sequence = 0
    origin_ns = time.monotonic_ns()
    unix_origin_us = time.time_ns() // 1000
    pending = {}
    model_requests = {}
    permission_requests = {}

    def retain(event):
        nonlocal sequence
        sequence += 1
        elapsed_us = (time.monotonic_ns() - origin_ns) // 1000
        trace.write(json.dumps({"seq": sequence, "pid": os.getpid(), "elapsed_us": elapsed_us,
                              "clock_origin_unix_us": unix_origin_us,
                              "unix_time_us": unix_origin_us + elapsed_us, **event}, separators=(",", ":")) + "\n")
        trace.flush()

    def observe(packet, source):
        key = json.dumps(packet.get("id"), sort_keys=True)
        method = packet.get("method")
        if source == "agent" and method == "session/update":
            params = packet["params"]
            retain({"kind": "session-update", "session_id": params.get("sessionId"),
                    "prompt_id": params.get("_meta", {}).get("promptId"),
                    "update": params.get("update", {}).get("sessionUpdate")})
        elif source == "agent" and method == "_aster/queue/changed":
            params = packet["params"]
            retain({"kind": "queue-changed", "session_id": params.get("sessionId"),
                    "running_prompt_id": params.get("runningPromptId")})
        elif source == "client" and method == "session/cancel":
            params = packet["params"]
            retain({"kind": "cancel-request", "session_id": params.get("sessionId"),
                    "prompt_id": params.get("_meta", {}).get("promptId")})
        if source == "client" and (
            method in ("session/new", "session/load", "session/set_model")
            or (method == "session/set_config_option" and packet["params"].get("configId") == "model")
        ):
            if key in model_requests:
                raise ValueError("duplicate in-flight model RPC id")
            params = packet["params"]
            model_requests[key] = (method, params.get("sessionId"), params.get("modelId"))
        elif source == "agent" and "method" not in packet and key in model_requests:
            method, session, model = model_requests.pop(key)
            if "error" not in packet:
                result = packet["result"]
                assert isinstance(result, dict), "invalid model response"
                if method == "session/new":
                    session = result["sessionId"]
                if method != "session/set_model":
                    models = result.get("models")
                    if models is not None:
                        assert isinstance(models, dict), "invalid model state"
                        model = models.get("currentModelId")
                    options = result.get("configOptions")
                    if options is not None:
                        assert isinstance(options, list), "invalid config options"
                        for option in options:
                            assert isinstance(option, dict), "invalid config option"
                            if option.get("id") == "model":
                                model = option.get("currentValue")
                if model is not None:
                    assert isinstance(model, str) and model, "invalid selected model identity"
                    assert isinstance(session, str) and session, "invalid model session identity"
                    retain({"kind": "model-selected", "model_id": model,
                            "session_id": session, "rpc_id": packet["id"]})
        if source == "agent" and packet.get("method") == "session/request_permission":
            if key in permission_requests:
                raise ValueError("duplicate permission RPC id")
            meta = packet["params"].get("_meta") or {}
            retain({"kind": "permission-request", "rpc_id": packet["id"],
                    "question": isinstance(meta.get("question"), dict)})
            permission_requests[key] = sequence
        elif source == "client" and "method" not in packet and key in permission_requests:
            retain({"kind": "permission-response", "rpc_id": packet["id"],
                    "request_seq": permission_requests.pop(key)})
        elif source == "client" and packet.get("method") == "session/prompt":
            params = packet["params"]
            binding = {
                "rpc_id": packet["id"],
                "session_id": params.get("sessionId"),
                "prompt_id": params.get("_meta", {}).get("promptId"),
                "prompt_digest": prompt_digest(params.get("prompt")),
            }
            if key in pending:
                raise ValueError("duplicate in-flight prompt RPC id")
            retain({"kind": "prompt-request", "in_flight_before": len(pending), **binding})
            pending[key] = binding
        elif source == "agent" and "method" not in packet and key in pending:
            binding = pending.pop(key)
            error = packet.get("error")
            data = error.get("data") if isinstance(error, dict) else None
            retain({
                "kind": "prompt-response", **binding,
                "stop_reason": packet.get("result", {}).get("stopReason"),
                "error_code": error.get("code") if isinstance(error, dict) else None,
                "structured_mutation_gate": structured_mutation_gate(packet),
                # Narrow a known machine-produced error; never infer intent or
                # discharge effect obligations from the message text.
                "completion_gate": isinstance(data, str) and data.startswith(
                    "completion gate: workspace mutation "
                ),
            })

    child = subprocess.Popen(
        [binary, *sys.argv[1:]], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
        start_new_session=True,
    )
    selector = selectors.DefaultSelector()
    selector.register(sys.stdin.buffer, selectors.EVENT_READ, "client")
    selector.register(child.stdout, selectors.EVENT_READ, "agent")
    buffers = {"client": b"", "agent": b""}
    try:
        while True:
            for key, _ in selector.select():
                source = key.data
                chunk = os.read(key.fd, 65536)
                if not chunk:
                    if buffers[source]:
                        raise ValueError("ACP stream ended inside a packet")
                    return 0
                buffers[source] += chunk
                if len(buffers[source]) > 32 * 1024 * 1024:
                    raise ValueError("test relay ACP packet exceeds 32 MiB")
                while b"\n" in buffers[source]:
                    line, buffers[source] = buffers[source].split(b"\n", 1)
                    packet = json.loads(line)
                    observe(packet, source)
                    destination = child.stdin if source == "client" else sys.stdout.buffer
                    destination.write(line + b"\n")
                    destination.flush()
    finally:
        selector.close()
        child.stdin.close()
        # The session leader is our unreaped child. Never target a reused PID
        # or any process selected by name. This fixture relay is not native
        # descendant-lifetime qualification.
        if child.poll() is None:
            os.killpg(child.pid, signal.SIGTERM)
            try:
                child.wait(timeout=2)
            except subprocess.TimeoutExpired:
                os.killpg(child.pid, signal.SIGKILL)
                child.wait(timeout=2)
        retain({"kind": "proxy-closed", "pending_prompts": len(pending)})
        trace.close()


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception as error:
        # Do not print packets, environment values or arbitrary child errors.
        print("ACP test relay failed: " + type(error).__name__, file=sys.stderr)
        raise SystemExit(1)
