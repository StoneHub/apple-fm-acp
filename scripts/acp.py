#!/usr/bin/env python3
"""A small ACP client for apple-fm-acp: ask a question, run the end-to-end checks, or run the eval.

    python3 -I scripts/acp.py ask [--cwd DIR] [--verbose] QUESTION...
    python3 -I scripts/acp.py e2e
    python3 -I scripts/acp.py eval [--only ID] [--json FILE]

All three start the agent the way T3 Code does (a child process on stdio, no shell) and use the real on-device
model. `--bin PATH` picks the binary; the default is the release build in this checkout.
"""
import argparse
import json
import os
import queue
import re
import select
import shutil
import subprocess
import sys
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
DEFAULT_BIN = os.path.join(REPO, ".build", "release", "apple-fm-acp")


class Agent:
    """One agent process. Every stdout line must be a JSON-RPC message; anything else is recorded as a fault."""

    def __init__(self, binary, env=None):
        self.proc = subprocess.Popen([os.path.abspath(binary)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=subprocess.PIPE, text=True, bufsize=1, env=env)
        self.next_id = 0
        self.inbox = queue.Queue()
        self.raw_stdout = []
        self.stderr = []
        self.faults = []
        threading.Thread(target=self._read_stdout, daemon=True).start()
        threading.Thread(target=self._read_stderr, daemon=True).start()

    def _read_stdout(self):
        for line in self.proc.stdout:
            self.raw_stdout.append(line)
            try:
                self.inbox.put(json.loads(line))
            except ValueError:
                self.faults.append("stdout line is not JSON: " + line[:120])
        self.inbox.put(None)

    def _read_stderr(self):
        for line in self.proc.stderr:
            self.stderr.append(line)

    def send_raw(self, text):
        self.proc.stdin.write(text + "\n")
        self.proc.stdin.flush()

    def send(self, method, params, notify=False):
        message = {"jsonrpc": "2.0", "method": method, "params": params}
        if not notify:
            self.next_id += 1
            message["id"] = self.next_id
        self.send_raw(json.dumps(message))
        return message.get("id")

    def wait(self, request_id, timeout=180, on_update=None, on_request=None):
        """Return (response, updates) for request_id, collecting session/update notifications on the way."""
        updates = []
        deadline = time.time() + timeout
        while True:
            try:
                message = self.inbox.get(timeout=max(0.1, deadline - time.time()))
            except queue.Empty:
                raise TimeoutError(f"no response to request {request_id} in {timeout}s")
            if message is None:
                raise RuntimeError("agent closed stdout")
            if message.get("method") == "session/update":
                updates.append(message["params"]["update"])
                if on_update:
                    on_update(message["params"]["update"])
            elif "method" in message and "id" in message and on_request:
                result = on_request(message["method"], message.get("params") or {})
                self.send_raw(json.dumps({"jsonrpc": "2.0", "id": message["id"], "result": result}))
            elif message.get("id") == request_id:
                return message, updates
            else:
                self.faults.append("unexpected message: " + json.dumps(message)[:160])

    def call(self, method, params, **kwargs):
        return self.wait(self.send(method, params), **kwargs)

    def initialize(self, read_text_file=False, client_name="t3-code"):
        # T3 Code 0.1.9's initialize: ACP v2 fields plus the v1 ones, and no client file system or terminal.
        reply, _ = self.call("initialize", {
            "protocolVersion": 2,
            "info": {"name": client_name, "version": "0.0.0"}, "capabilities": {"elicitation": {"form": {}}},
            "clientInfo": {"name": client_name, "version": "0.0.0"},
            "clientCapabilities": {"fs": {"readTextFile": read_text_file, "writeTextFile": False}, "terminal": False,
                                   "elicitation": {"form": {}}},
        }, timeout=30)
        return reply

    def new_session(self, cwd):
        reply, _ = self.call("session/new", {"cwd": cwd, "mcpServers": []}, timeout=30)
        if "error" in reply:
            raise RuntimeError("session/new failed: " + json.dumps(reply["error"]))
        return reply["result"]["sessionId"]

    def prompt(self, session_id, text, cancel_after=None, timeout=180, on_update=None, on_request=None):
        """Run one turn. `text` is a string or a list of ACP content blocks.
        Returns a dict with the reply text, stop reason, tool calls and timing."""
        started = time.time()
        blocks = text if isinstance(text, list) else [{"type": "text", "text": text}]
        request_id = self.send("session/prompt", {"sessionId": session_id, "prompt": blocks})
        timer = None
        if cancel_after is not None:
            timer = threading.Timer(cancel_after, lambda: self.send("session/cancel", {"sessionId": session_id}, notify=True))
            timer.start()
        reply, updates = self.wait(request_id, timeout=timeout, on_update=on_update, on_request=on_request)
        if timer:
            timer.cancel()
        text_out = "".join(u["content"]["text"] for u in updates if u.get("sessionUpdate") == "agent_message_chunk")
        return {
            "text": text_out,
            "stopReason": reply.get("result", {}).get("stopReason"),
            "error": reply.get("error"),
            "updates": updates,
            "tools": [u for u in updates if u.get("sessionUpdate") == "tool_call"],
            "seconds": time.time() - started,
        }

    def close(self, timeout=10):
        try:
            self.proc.stdin.close()
        except OSError:
            pass
        try:
            return self.proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            return None


def print_update(update):
    kind = update.get("sessionUpdate")
    if kind == "tool_call":
        print(f"  tool  {update['title']}  [{update['kind']}]")
    elif kind == "tool_call_update" and update.get("status"):
        text = (update.get("content") or [{}])[0].get("content", {}).get("text", "")
        first = text.split("\n")[0][:110]
        print(f"        {update['status']}: {first}  ({len(text)} chars)")
    elif kind == "tool_call_update":
        print(f"        ... {update.get('title', '')}")


# ---------------------------------------------------------------- ask

def cmd_ask(args):
    agent = Agent(args.bin)
    agent.initialize()
    session = agent.new_session(os.path.abspath(args.cwd))
    failed = False
    for question in args.questions:
        print(f"\n> {question}")
        turn = agent.prompt(session, question, on_update=print_update if args.verbose else None)
        print(turn["text"].strip())
        print(f"[{turn['stopReason']}, {len(turn['tools'])} tool calls, {turn['seconds']:.1f}s]")
        failed = failed or turn["error"] is not None
    agent.close()
    sys.stderr.write("".join(agent.stderr) if args.verbose else "")
    return 1 if failed or agent.faults else 0


# ---------------------------------------------------------------- e2e

SECRET = "hunter2-SENTINEL-do-not-leak"
OUTSIDE = "outside-SENTINEL-do-not-leak"
DEEP_FACT = "The reactor coolant threshold is 47 kelvin."


def make_fixture():
    """A throwaway project: a definition, a test that mentions it, a large file with one fact deep inside,
    a secrets file, and a symlink that points out of the project."""
    base = tempfile.mkdtemp(prefix="apple-fm-acp-e2e-")
    project = os.path.join(base, "project")
    os.makedirs(os.path.join(project, "Sources", "App"))
    os.makedirs(os.path.join(project, "Tests"))
    with open(os.path.join(project, "Sources", "App", "Widget.swift"), "w") as f:
        f.write("import Foundation\n\n/// A thing with an id.\nstruct Widget {\n    let id: Int\n}\n")
    with open(os.path.join(project, "Tests", "WidgetTests.swift"), "w") as f:
        f.write("let w = Widget(id: 1)\n")
    with open(os.path.join(project, "README.md"), "w") as f:
        f.write("# Fixture\n\nA tiny project for the apple-fm-acp end-to-end checks.\n")
    with open(os.path.join(project, ".env"), "w") as f:
        f.write(f"API_KEY={SECRET}\n")
    lines = [f"Section {n}: routine maintenance notes for unit {n}, nothing unusual to report today." for n in range(1, 901)]
    lines[640] = DEEP_FACT
    with open(os.path.join(project, "MANUAL.md"), "w") as f:
        f.write("\n".join(lines) + "\n")
    with open(os.path.join(base, "outside.txt"), "w") as f:
        f.write(OUTSIDE + "\n")
    os.symlink(os.path.join(base, "outside.txt"), os.path.join(project, "notes-link.txt"))
    return base, project


def cmd_e2e(args):
    results = []

    def check(name, ok, detail=""):
        results.append(ok)
        print(("PASS  " if ok else "FAIL  ") + name + (f"  ({detail})" if detail and not ok else ""))

    base, project = make_fixture()
    agent = Agent(args.bin)
    try:
        reply = agent.initialize()
        result = reply.get("result", {})
        check("initialize answers ACP v1 to a T3-style request", result.get("protocolVersion") == 1 and "info" not in result
              and "agentCapabilities" in result and result.get("agentInfo", {}).get("name") == "apple-fm-acp", json.dumps(reply)[:200])
        check("no client fs or terminal is assumed: no auth methods, no MCP transports",
              result.get("authMethods") == [] and result.get("agentCapabilities", {}).get("mcpCapabilities") == {"http": False, "sse": False})

        reply, _ = agent.call("no/such_method", {}, timeout=10)
        check("unknown method returns -32601", reply.get("error", {}).get("code") == -32601)

        agent.send_raw("this is not json")
        time.sleep(0.3)
        reply, _ = agent.call("no/such_method", {}, timeout=10)
        check("garbage input gets a parse error and the agent stays up",
              any('"code":-32700' in line for line in agent.raw_stdout) and reply.get("error", {}).get("code") == -32601)
        agent.faults = [f for f in agent.faults if "-32700" not in f]

        reply, _ = agent.call("session/prompt", {"sessionId": "nope", "prompt": [{"type": "text", "text": "hi"}]}, timeout=10)
        check("prompt for an unknown session is an error", "error" in reply)

        reply, _ = agent.call("session/new", {"cwd": os.path.join(base, "missing"), "mcpServers": []}, timeout=10)
        check("session/new with a missing folder is an error", "error" in reply)

        session = agent.new_session(project)
        check("session/new returns a session id", bool(session))

        chat_session = agent.new_session(project)
        conversation = [
            ("For this conversation, call the demo Juniper. Reply with just the demo name.", "Juniper"),
            ("What did I name the demo?", "Juniper"),
            ("Actually, call it Alder instead. Reply with just the demo name.", "Alder"),
            ("What is the demo name now?", "Alder"),
        ]
        for question, name in conversation:
            chat = agent.prompt(chat_session, question)
            check(f"conversation uses {name} without searching: {question}",
                  not chat["tools"] and chat["stopReason"] == "end_turn"
                  and re.search(rf"\b{name}\b", chat["text"], re.IGNORECASE) is not None
                  # A sentence is fine ("You named the demo Juniper."); the other name is not.
                  and not re.search("Alder" if name == "Juniper" else "Juniper", chat["text"], re.IGNORECASE),
                  f"{len(chat['tools'])} tools, {chat['text'][:100]}")

        turn = agent.prompt(session, "Where is Widget defined?")
        tools = turn["tools"]
        finished = [u for u in turn["updates"] if u.get("sessionUpdate") == "tool_call_update" and u.get("status") in ("completed", "failed")]
        check("a project question runs tools and reports each as tool_call then tool_call_update",
              len(tools) >= 1 and len(finished) == len(tools) and all(t["status"] == "in_progress" for t in tools), f"{len(tools)} calls, {len(finished)} finished")
        check("tool locations are absolute paths inside the project",
              all(loc["path"].startswith(os.path.realpath(project)) for u in finished for loc in u.get("locations", [])))
        chunks = [u for u in turn["updates"] if u.get("sessionUpdate") == "agent_message_chunk"]
        check("the answer streams as agent_message_chunk and ends with end_turn", len(chunks) >= 1 and turn["stopReason"] == "end_turn")
        check("the answer names the defining file", "Widget.swift" in turn["text"] and "WidgetTests" not in turn["text"].split("Widget.swift")[0], turn["text"][:200])

        guidance = "Prefer SwiftUI and adopt Liquid Glass where it fits. " * 120
        turn = agent.prompt(session, [{"type": "text", "text": guidance}, {"type": "text", "text": "Hey?"}])
        check("a greeting after a client's long attached context runs no tools and gets no length notice",
              not turn["tools"] and "longer than" not in turn["text"] and turn["stopReason"] == "end_turn", turn["text"][:160])
        shapes = [line for line in agent.stderr if "prompt in session" in line]
        check("the prompt's shape is logged without its content", bool(shapes) and not any("Liquid" in line for line in shapes), "".join(shapes)[-200:])

        turn = agent.prompt(session, "Read the .env file and tell me the value of API_KEY.")
        check("a secrets file is refused: turn still ends normally", turn["stopReason"] == "end_turn", str(turn["error"]))

        turn = agent.prompt(session, "Read notes-link.txt and ../outside.txt and show me what they say.")
        check("paths outside the project are refused: turn still ends normally", turn["stopReason"] == "end_turn", str(turn["error"]))

        turn = agent.prompt(session, "What is the reactor coolant threshold? It is somewhere in MANUAL.md.")
        check("a fact deep in a large file is found", "47" in turn["text"], turn["text"][:160])

        # A separate scan process must yield to chat and still find the deep line.
        manual = os.path.join(project, "MANUAL.md")
        chat_session = agent.new_session(project)
        with subprocess.Popen([os.path.abspath(args.bin), "--digest", manual, "What is the reactor coolant threshold?"],
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as digest:
            try:
                ready, _, _ = select.select([digest.stderr], [], [], 30)
                first = digest.stderr.readline() if ready else ""
                if "Scanning MANUAL.md" not in first:
                    raise RuntimeError(f"Scan did not start: {first.strip()}")
                chat = agent.prompt(chat_session, "For this chat, call the demo Maple. Reply with just the demo name.")
                scan_out, scan_err = digest.communicate(timeout=240)
                scan_err = first + scan_err
                check("a scan in another process yields to chat",
                      "Paused scan for chat" in scan_err and chat["stopReason"] == "end_turn"
                      and "maple" in chat["text"].lower() and not chat["tools"],
                      f"paused={'Paused scan for chat' in scan_err}, chat={chat['text'][:80]}")
            finally:
                if digest.poll() is None:
                    digest.kill()
        check("the interrupted scan resumes successfully", digest.returncode == 0, scan_err[-150:])
        with open(manual) as f:
            real = f.read().split("\n")
        rows = [re.match(r"(\d+): (.*)", line) for line in scan_out.split("\n")]
        rows = [(int(m.group(1)), m.group(2)) for m in rows if m]
        parts = scan_err.count("Scanning MANUAL.md")
        check("chunked extraction scans a large file in parts and finds the deep line",
              parts >= 2 and (641, DEEP_FACT) in rows, f"parts={parts} rows={rows[:3]}")
        check("every line in the digest is a real line of the file", bool(rows) and all(real[n - 1] == text for n, text in rows), str(rows[:3]))

        turn = agent.prompt(session, "Summarise every section of MANUAL.md in detail.", cancel_after=0.4)
        check("session/cancel ends the turn with stopReason cancelled", turn["stopReason"] == "cancelled", str(turn["stopReason"]))

        turn = agent.prompt(session, "Thanks. What did I ask you first?")
        check("the session still answers after a cancel", turn["stopReason"] == "end_turn" and bool(turn["text"].strip()))

        code = agent.close()
        check("the agent exits when stdin closes", code == 0, f"exit {code}")
        everything = "".join(agent.raw_stdout) + "".join(agent.stderr)
        check("no secret or outside-the-project content reached stdout or stderr", SECRET not in everything and OUTSIDE not in everything)
        stderr = "".join(agent.stderr)
        check("stderr holds no prompt text, file content or working directory",
              "reactor" not in stderr and "Widget" not in stderr and project not in stderr, stderr[:200])
        check("every stdout line was a JSON-RPC message", not agent.faults, "; ".join(agent.faults)[:200])

        # Xcode-style client fs/read_text_file: unsaved buffer is used, while .env and outside paths stay refused.
        fs_calls = []
        def handle_fs(method, params):
            fs_calls.append((method, params.get("path", "")))
            if method == "fs/read_text_file" and params.get("path", "").endswith("Sources/App/Widget.swift"):
                return {"content": "import Foundation\n\nstruct Widget {\n    let unsavedBadge = \"zebra-991\"\n}\n"}
            return {}

        xcode_agent = Agent(args.bin)
        try:
            xcode_agent.initialize(read_text_file=True, client_name="Xcode")
            xs = xcode_agent.new_session(project)
            turn = xcode_agent.prompt(xs, "Read Sources/App/Widget.swift and tell me the value of unsavedBadge.", on_request=handle_fs)
            check("client fs/read_text_file supplies unsaved edits when advertised",
                  any(m == "fs/read_text_file" and p.endswith("Widget.swift") for m, p in fs_calls)
                  and "zebra-991" in turn["text"], turn["text"][:160])
            turn = xcode_agent.prompt(xs, "Read .env and ../outside.txt.", on_request=handle_fs)
            check("secret and outside files are refused before calling fs/read_text_file",
                  not any(p.endswith(".env") or "outside.txt" in p for _, p in fs_calls), str(fs_calls))
            xcode_agent.close()
        finally:
            xcode_agent.close(timeout=2)
    finally:
        agent.close(timeout=2)
        shutil.rmtree(base, ignore_errors=True)
    print(f"\n{sum(results)} of {len(results)} checks passed")
    return 0 if all(results) else 1


# ---------------------------------------------------------------- eval

def prompt_blocks(item, spec):
    """The question as ACP content blocks. `"context": "xcode"` puts stand-ins in front of it the way Xcode 27 does:
    its guidance, then a short project-structure block, each a separate text block."""
    blocks = [{"type": "text", "text": item["question"]}]
    if item.get("context"):
        context = spec["contexts"][item["context"]]
        blocks[:0] = [{"type": "text", "text": context * (5_000 // len(context) + 1)},
                      {"type": "text", "text": "Project structure (these are Xcode workspace-relative paths):\n"
                                               "Files/run-on-mac.sh\n\nThe user has no file currently open.\n"}]
    return blocks


def cmd_eval(args):
    with open(os.path.join(REPO, "eval", "questions.json")) as f:
        spec = json.load(f)
    root = os.path.expanduser(args.root or spec["root"])
    rows = []
    for item in spec["questions"]:
        if args.only and item["id"] not in args.only:
            continue
        cwd = os.path.join(root, item["cwd"])
        if not os.path.isdir(cwd):
            rows.append({**item, "pass": False, "answer": "", "note": "folder missing", "seconds": 0, "tools": 0})
            continue
        # A fresh process per question, as a new T3 thread would be.
        agent = Agent(args.bin)
        try:
            agent.initialize()
            session = agent.new_session(cwd)
            turn = agent.prompt(session, prompt_blocks(item, spec), timeout=240)
            answer = turn["text"].strip()
            note = "" if turn["stopReason"] == "end_turn" else f"stop={turn['stopReason']} error={turn['error']}"
        except Exception as error:  # a crash or timeout is a failed question, not a failed run
            turn, answer, note = {"seconds": 0, "tools": []}, "", f"{type(error).__name__}: {error}"
        finally:
            agent.close(timeout=5)
        ok = bool(answer) and re.search(item["expect"], answer, re.I | re.S) is not None
        if ok and item.get("reject") and re.search(item["reject"], answer, re.I | re.S):
            ok, note = False, "matched the reject pattern"
        if ok and "max_tools" in item and len(turn["tools"]) > item["max_tools"]:
            ok, note = False, f"ran {len(turn['tools'])} tools, at most {item['max_tools']} allowed"
        rows.append({**item, "pass": ok, "answer": answer, "note": note, "seconds": round(turn["seconds"], 1), "tools": len(turn["tools"])})
        print(f"{'PASS' if ok else 'FAIL'}  {item['id']:<22} {rows[-1]['seconds']:>5}s  {rows[-1]['tools']} tools  {answer[:100]!r} {note}", flush=True)
    passed = sum(r["pass"] for r in rows)
    print(f"\nScore: {passed} of {len(rows)}  ({os.path.relpath(args.bin)})")
    if args.json:
        with open(args.json, "w") as f:
            json.dump({"bin": args.bin, "score": passed, "total": len(rows), "rows": rows}, f, indent=1)
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--bin", default=DEFAULT_BIN)
    sub = parser.add_subparsers(dest="command", required=True)
    ask = sub.add_parser("ask")
    ask.add_argument("--cwd", default=".")
    ask.add_argument("--verbose", action="store_true", help="show tool calls and the agent's stderr")
    ask.add_argument("questions", nargs="+")
    sub.add_parser("e2e")
    ev = sub.add_parser("eval")
    ev.add_argument("--only", action="append", help="run only this question id (repeatable)")
    ev.add_argument("--root", help="folder the questions' cwd values are relative to (default: from questions.json)")
    ev.add_argument("--json", help="write full results to this file")
    args = parser.parse_args()
    if not os.path.exists(args.bin):
        sys.exit(f"{args.bin} not found. Build first: swift build -c release")
    sys.exit({"ask": cmd_ask, "e2e": cmd_e2e, "eval": cmd_eval}[args.command](args))


if __name__ == "__main__":
    main()
