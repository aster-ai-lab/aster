"""Test-only wire transcoding for Kimi-backed provider contract checks.

These adapters translate the text and function subset exercised by the
synthetic tasks. They never select an answer, execute a tool or hold an
upstream credential. Transport latency is not a comparative metric here.
"""
import json
from kimi import MODEL
from live_cli import require


def encoded(obj):
    return json.dumps(obj, ensure_ascii=False, separators=(",", ":"))


def string(value):
    if isinstance(value, str):
        return value
    require(isinstance(value, list) and all(p["type"] in ("input_text", "output_text", "text") for p in value),
            "non_text_content")
    return "".join(part["text"] for part in value)


def call(messages, key, name, args):
    if messages[-1]["role"] != "assistant":
        messages.append(dict(role="assistant", content=None))
    require(bool(key and name) and isinstance(args, dict), "invalid_function_call")
    item = dict(type="function", id=key, function=dict(name=name, arguments=encoded(args)))
    messages[-1].setdefault("tool_calls", []).append(item)


def tool(tools, name, description, params):
    require(isinstance(params, dict) and bool(name), "bad_schema")
    tools.append(dict(type="function", function=dict(name=name, description=description, parameters=params)))


def to_chat(protocol, body):
    """Validate the native grammar before projecting to chat-completions."""
    messages, tools = [], []
    if protocol == "gemini":
        options = body["generationConfig"]
        require(options["candidateCount"] == 1 and options["maxOutputTokens"] > 0 and "model" not in body,
                "invalid_generation_config")
        messages.append(dict(role="system", content="".join(p["text"] for p in body["systemInstruction"]["parts"])))
        for turn in body["contents"]:
            role = {"model": "assistant", "user": "user"}[turn["role"]]
            for part in turn["parts"]:
                if "functionCall" in part and role == "assistant":
                    f = part["functionCall"]
                    call(messages, f["id"], f["name"], f["args"])
                elif "functionResponse" in part and role == "user":
                    f = part["functionResponse"]
                    result = f["response"]
                    require(set(result) in ({"output"}, {"error"}), "invalid_result")
                    messages.append(dict(role="tool", tool_call_id=f["id"], content=next(iter(result.values()))))
                elif "text" in part:
                    messages.append(dict(role=role, content=part["text"]))
                else:
                    raise ValueError("unexpected_gemini_part")
        for declarations in body.get("tools", []):
            for f in declarations["functionDeclarations"]:
                tool(tools, f["name"], f.get("description", ""), f["parametersJsonSchema"])
    elif protocol == "anthropic":
        messages.append(dict(role="system", content=string(body["system"])))
        for turn in body["messages"]:
            role = turn["role"]
            items = turn["content"]
            if isinstance(items, str):
                items = [dict(type="text", text=items)]
            for item in items:
                if item["type"] == "tool_use" and role == "assistant":
                    call(messages, item["id"], item["name"], item["input"])
                elif item["type"] == "tool_result" and role == "user":
                    messages.append(dict(role="tool", tool_call_id=item["tool_use_id"], content=string(item["content"])))
                elif item["type"] == "text":
                    messages.append(dict(role=role, content=item["text"]))
                else:
                    raise ValueError("unexpected_anthropic_part")
        for f in body.get("tools", []):
            tool(tools, f["name"], f.get("description", ""), f["input_schema"])
    elif protocol == "openai-responses":
        require(body["store"] is False and isinstance(body["input"], list), "wrong_responses_body")
        messages.append(dict(role="system", content=body["instructions"]))
        for item in body["input"]:
            kind = item.get("type", "message")
            if kind == "function_call":
                call(messages, item["call_id"], item["name"], json.loads(item["arguments"]))
            elif kind == "function_call_output":
                messages.append(dict(role="tool", tool_call_id=item["call_id"], content=string(item["output"])))
            elif kind == "message":
                messages.append(dict(role=item["role"], content=string(item["content"])))
            else:
                raise ValueError("unexpected_responses_part")
        for f in body.get("tools", []):
            require(f["type"] == "function", "unexpected_tool")
            tool(tools, f["name"], f.get("description", ""), f["parameters"])
    else:
        raise ValueError("wrong_protocol")
    if protocol != "gemini":
        require(body["model"] == MODEL and body["stream"] is True, "wrong_model_or_encoding")
    outstanding = set()
    for m in messages:
        if m["role"] == "tool":
            require(m["tool_call_id"] in outstanding, "orphan_tool_result")
            outstanding.remove(m["tool_call_id"])
        else:
            require(not outstanding, "missing_tool_result")
            for c in m.get("tool_calls", []):
                require(c["id"] not in outstanding, "duplicate_call")
                outstanding.add(c["id"])
    require(not outstanding and any(m["role"] == "user" for m in messages), "incomplete_turn")
    result = dict(model=MODEL, stream=True, stream_options=dict(include_usage=True), messages=messages)
    if tools:
        result["tools"] = tools
    return result


def aggregate(raw):
    """Reassemble only actual model frames. Never infer usage from byte sizes."""
    text, calls, usage, finish = [], {}, None, None
    done = identified = False
    for line in raw.splitlines():
        if not line.startswith(b"data:"):
            continue
        require(not done, "data_after_end")
        payload = line[5:].strip()
        if payload == b"[DONE]":
            done = True
            continue
        frame = json.loads(payload)
        require(frame.get("model", MODEL) == MODEL and not frame.get("error"), "changed_upstream_model")
        identified |= frame.get("model") == MODEL
        if frame.get("usage"):
            usage = frame["usage"]
        for choice in frame.get("choices", []):
            require(choice["index"] == 0 and finish is None, "unexpected_choice")
            delta = choice.get("delta") or {}
            if delta.get("content"):
                text.append(delta["content"])
            for c in delta.get("tool_calls") or []:
                index = c["index"]
                require(type(index) is int and 0 <= index < 64 and c.get("type", "function") == "function",
                        "invalid_function_index")
                slot = calls.setdefault(index, dict(id="", name="", arguments=""))
                slot["id"] += c.get("id") or ""
                for key in ("name", "arguments"):
                    slot[key] += (c.get("function") or {}).get(key) or ""
            if choice.get("finish_reason"):
                finish = choice["finish_reason"]
    require(done and identified and usage and finish in ("tool_calls", "stop") and (text or calls) and
            (finish != "tool_calls" or calls) and
            sorted(calls) == list(range(len(calls))), "incomplete_upstream")
    incoming, outgoing = usage["prompt_tokens"], usage["completion_tokens"]
    cached = cache_read(usage)
    require(all(type(n) is int and n >= 0 for n in (incoming, outgoing))
            and ((cached is None and "total_tokens" in usage) or type(cached) is int and 0 <= cached <= incoming)
            and usage.get("total_tokens", incoming + outgoing) == incoming + outgoing, "invalid_usage")
    items = [calls[i] for i in range(len(calls))]
    require(len({c["id"] for c in items}) == len(items), "duplicate_call")
    for c in items:
        require(c["id"] and c["name"] and isinstance(json.loads(c["arguments"]), dict), "invalid_arguments")
    return text, items, usage


def cache_read(usage):
    details = usage.get("prompt_tokens_details") or {}
    return details.get("cached_tokens", usage.get("cached_tokens", usage.get("prompt_cache_hit_tokens")))


def native_events(protocol, text, calls, usage):
    incoming, outgoing = usage["prompt_tokens"], usage["completion_tokens"]
    cached = cache_read(usage)
    if protocol == "gemini":
        for value in text:
            yield dict(candidates=[dict(index=0, content=dict(role="model", parts=[dict(text=value)]))])
        for c in calls:
            fn = dict(id=c["id"], name=c["name"], args=json.loads(c["arguments"]))
            yield dict(candidates=[dict(index=0, content=dict(role="model", parts=[dict(functionCall=fn)]))])
        counts = dict(promptTokenCount=incoming, candidatesTokenCount=outgoing, totalTokenCount=incoming+outgoing)
        if cached is not None:
            counts["cachedContentTokenCount"] = cached
        yield dict(candidates=[dict(index=0, finishReason="STOP")], usageMetadata=counts)
    elif protocol == "anthropic":
        counts = dict(input_tokens=incoming, output_tokens=0)
        if cached is not None:
            counts.update(input_tokens=incoming-cached, cache_read_input_tokens=cached)
        yield dict(type="message_start", message=dict(id="msg_fixture", type="message", role="assistant",
                   model=MODEL, content=[], stop_reason=None, stop_sequence=None,
                   usage=counts))
        if text:
            yield dict(type="content_block_start", index=0, content_block=dict(type="text", text=""))
            for value in text:
                yield dict(type="content_block_delta", index=0, delta=dict(type="text_delta", text=value))
            yield dict(type="content_block_stop", index=0)
        for index, c in enumerate(calls, int(bool(text))):
            yield dict(type="content_block_start", index=index, content_block=dict(
                type="tool_use", id=c["id"], name=c["name"], input={}))
            yield dict(type="content_block_delta", index=index, delta=dict(
                type="input_json_delta", partial_json=c["arguments"]))
            yield dict(type="content_block_stop", index=index)
        yield dict(type="message_delta", delta=dict(stop_reason="tool_use" if calls else "end_turn", stop_sequence=None),
                   usage=dict(output_tokens=outgoing))
        yield dict(type="message_stop")
    elif protocol == "openai-responses":
        output = []
        for value in text:
            yield dict(type="response.output_text.delta", item_id="msg_1", output_index=0, content_index=0, delta=value)
        if text:
            output.append(dict(type="message", id="msg_1", role="assistant", status="completed",
                               content=[dict(type="output_text", text="".join(text), annotations=[])]))
        for index, c in enumerate(calls, int(bool(text))):
            item = dict(type="function_call", id="fc_"+str(index), call_id=c["id"], name=c["name"], arguments="")
            yield dict(type="response.output_item.added", output_index=index, item=item.copy())
            yield dict(type="response.function_call_arguments.delta", output_index=index, item_id=item["id"],
                       delta=c["arguments"])
            item["arguments"] = c["arguments"]
            yield dict(type="response.output_item.done", output_index=index, item=item)
            output.append(item)
        counts = dict(input_tokens=incoming, output_tokens=outgoing, total_tokens=incoming+outgoing)
        if cached is not None:
            counts["input_tokens_details"] = dict(cached_tokens=cached)
        yield dict(type="response.completed", response=dict(id="resp_1", object="response", model=MODEL,
              status="completed", output=output, usage=counts))
    else:
        raise ValueError("wrong_protocol")


def transcode(protocol, raw):
    text, calls, usage = aggregate(raw)
    frames = []
    for event in native_events(protocol, text, calls, usage):
        name = ("event: " + event["type"] + "\n") if "type" in event else ""
        frames.append(name + "data: " + encoded(event) + "\n\n")
    return "".join(frames).encode(), len(calls)
