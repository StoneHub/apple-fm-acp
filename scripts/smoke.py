#!/usr/bin/env python3
"""Drive apple-fm-acp over stdio the way an ACP client does and print what comes back.

Usage: python3 -I scripts/smoke.py [--bin PATH] [--cwd DIR] [--cancel-after SECONDS] [--load] [PROMPT ...]

Each PROMPT is one turn in the same session. Exits non-zero if a turn fails or never finishes.
"""
import argparse
import json
import os
import subprocess
import sys
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
DEFAULT_BIN = os.path.join(HERE, "..", ".build", "release", "apple-fm-acp")
DEFAULT_CWD = "/Users/monroe/Developer/GitRepos/FM/swift"


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--bin", default=DEFAULT_BIN)
    parser.add_argument("--cwd", default=DEFAULT_CWD)
    parser.add_argument("--cancel-after", type=float, help="send session/cancel this many seconds into each prompt")
    parser.add_argument("--load", action="store_true", help="use session/load with a made-up id instead of session/new")
    parser.add_argument("--timeout", type=float, default=120)
    parser.add_argument("--quiet", action="store_true", help="print reply text only, not every message")
    parser.add_argument("prompts", nargs="*", default=["Which file defines AppleFMClient?"])
    args = parser.parse_args()

    proc = subprocess.Popen([os.path.abspath(args.bin)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            stderr=sys.stderr, text=True, bufsize=1)
    next_id = [0]

    def send(method, params, notify=False):
        message = {"jsonrpc": "2.0", "method": method, "params": params}
        if not notify:
            next_id[0] += 1
            message["id"] = next_id[0]
        proc.stdin.write(json.dumps(message) + "\n")
        proc.stdin.flush()
        return message.get("id")

    def wait(request_id, reply_text=None):
        """Read lines until the response to request_id; print session updates on the way."""
        deadline = time.time() + args.timeout
        while time.time() < deadline:
            line = proc.stdout.readline()
            if not line:
                sys.exit("agent closed stdout")
            message = json.loads(line)  # every stdout line must be JSON
            if message.get("method") == "session/update":
                update = message["params"]["update"]
                kind = update["sessionUpdate"]
                if kind == "agent_message_chunk":
                    if reply_text is not None:
                        reply_text.append(update["content"]["text"])
                    if not args.quiet:
                        print(f"  update agent_message_chunk {update['content']['text']!r}")
                elif kind == "tool_call":
                    print(f"  update tool_call {update['toolCallId']} [{update['kind']}] {update['title']!r} "
                          f"status={update['status']} rawInput={json.dumps(update.get('rawInput'))}")
                elif kind == "tool_call_update":
                    text = update["content"][0]["content"]["text"]
                    shown = text if len(text) <= 300 else text[:300] + f"... ({len(text)} chars)"
                    print(f"  update tool_call_update {update['toolCallId']} status={update['status']} "
                          f"locations={json.dumps(update.get('locations'))}\n    " + shown.replace("\n", "\n    "))
                else:
                    print(f"  update {json.dumps(update)}")
            elif message.get("id") == request_id:
                return message
            else:
                print(f"  unexpected {line.strip()}")
        sys.exit("timed out waiting for the agent")

    # T3 Code's initialize: ACP v2 fields plus the v1 ones, and no client file system or terminal.
    reply = wait(send("initialize", {
        "protocolVersion": 2,
        "info": {"name": "smoke", "version": "0"}, "capabilities": {},
        "clientInfo": {"name": "smoke", "version": "0"},
        "clientCapabilities": {"fs": {"readTextFile": False, "writeTextFile": False}, "terminal": False},
    }))
    print("initialize ->", json.dumps(reply["result"]))

    if args.load:
        session_id = "smoke-restored-session"
        reply = wait(send("session/load", {"sessionId": session_id, "cwd": args.cwd, "mcpServers": []}))
    else:
        reply = wait(send("session/new", {"cwd": args.cwd, "mcpServers": []}))
        session_id = reply.get("result", {}).get("sessionId")
    if "error" in reply:
        sys.exit(f"session setup failed: {json.dumps(reply['error'])}")
    print(f"session ({'load' if args.load else 'new'}) -> {json.dumps(reply['result'])} cwd={args.cwd}")

    failed = False
    for prompt in args.prompts:
        print(f"\nprompt: {prompt if len(prompt) <= 200 else prompt[:200] + '...'}")
        started = time.time()
        request_id = send("session/prompt", {"sessionId": session_id, "prompt": [{"type": "text", "text": prompt}]})
        timer = None
        if args.cancel_after is not None:
            timer = threading.Timer(args.cancel_after, lambda: send("session/cancel", {"sessionId": session_id}, notify=True))
            timer.start()
        text = []
        reply = wait(request_id, text)
        if timer is not None:
            timer.cancel()  # the turn may have ended before the cancel was due
        print("reply:", "".join(text).strip())
        if "error" in reply:
            failed = True
            print(f"error: {json.dumps(reply['error'])}")
        else:
            print(f"stopReason: {reply['result']['stopReason']}  ({time.time() - started:.1f}s)")

    proc.stdin.close()
    proc.wait(timeout=10)
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
