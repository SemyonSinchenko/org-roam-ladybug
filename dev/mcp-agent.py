#!/usr/bin/env python3
"""Minimal MCP client + tool-calling loop, for testing the MCP server with an LLM.

    dev/mcp-agent.py --model deepseek-flash --task-file TASK.txt --log OUT.json -- \
        SERVER-COMMAND...

Talks to any OpenAI-compatible chat API (default: DeepSeek, key from
DEEPSEEK_API_KEY).  Standard library only.
"""
import argparse
import json
import os
import subprocess
import sys
import time
import urllib.request


class MCP:
    def __init__(self, cmd):
        self.p = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=sys.stderr, text=True, encoding="utf-8")
        self.next_id = 0

    def rpc(self, method, params=None):
        self.next_id += 1
        msg = {"jsonrpc": "2.0", "id": self.next_id, "method": method}
        if params is not None:
            msg["params"] = params
        self.p.stdin.write(json.dumps(msg, ensure_ascii=False) + "\n")
        self.p.stdin.flush()
        resp = json.loads(self.p.stdout.readline())
        if "error" in resp:
            raise RuntimeError(resp["error"])
        return resp["result"]

    def notify(self, method):
        self.p.stdin.write(json.dumps({"jsonrpc": "2.0", "method": method}) + "\n")
        self.p.stdin.flush()

    def close(self):
        self.p.stdin.close()
        self.p.wait(timeout=30)


def chat(base, key, model, messages, tools):
    body = json.dumps({"model": model, "messages": messages, "tools": tools}).encode()
    req = urllib.request.Request(base + "/chat/completions", data=body, headers={
        "Authorization": "Bearer " + key, "Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=600) as r:
        return json.load(r)["choices"][0]["message"]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", default="deepseek-flash")
    ap.add_argument("--base", default="https://api.deepseek.com/v1")
    ap.add_argument("--key-env", default="DEEPSEEK_API_KEY")
    ap.add_argument("--task-file", required=True)
    ap.add_argument("--log", required=True)
    ap.add_argument("--max-steps", type=int, default=40)
    ap.add_argument("server", nargs=argparse.REMAINDER)
    a = ap.parse_args()
    server = a.server[1:] if a.server and a.server[0] == "--" else a.server

    mcp = MCP(server)
    init = mcp.rpc("initialize", {"protocolVersion": "2025-06-18", "capabilities": {},
                                  "clientInfo": {"name": "mcp-agent", "version": "0"}})
    mcp.notify("notifications/initialized")
    tools = mcp.rpc("tools/list")["tools"]
    oa_tools = [{"type": "function", "function": {
        "name": t["name"], "description": t["description"], "parameters": t["inputSchema"]}}
        for t in tools]

    messages = [{"role": "system", "content": init.get("instructions", "")},
                {"role": "user", "content": open(a.task_file, encoding="utf-8").read()}]
    log = {"model": a.model, "tools": [t["name"] for t in tools], "steps": []}
    t0 = time.time()
    for _ in range(a.max_steps):
        msg = chat(a.base, os.environ[a.key_env], a.model, messages, oa_tools)
        messages.append({k: v for k, v in msg.items() if k in ("role", "content", "tool_calls", "reasoning_content")})
        calls = msg.get("tool_calls") or []
        if not calls:
            log["answer"] = msg.get("content")
            break
        for c in calls:
            args = json.loads(c["function"]["arguments"] or "{}")
            res = mcp.rpc("tools/call", {"name": c["function"]["name"], "arguments": args})
            text = res["content"][0]["text"]
            log["steps"].append({"tool": c["function"]["name"], "args": args,
                                 "error": res.get("isError", False), "result": text[:800]})
            print(f"[{c['function']['name']}] {json.dumps(args, ensure_ascii=False)[:200]}"
                  f"{'  -> ERROR ' + text[:150] if res.get('isError') else ''}", file=sys.stderr)
            messages.append({"role": "tool", "tool_call_id": c["id"], "content": text})
    log["seconds"] = round(time.time() - t0)
    mcp.close()
    with open(a.log, "w", encoding="utf-8") as f:
        json.dump(log, f, ensure_ascii=False, indent=1)
    print(log.get("answer", "(no final answer)"))


if __name__ == "__main__":
    main()
