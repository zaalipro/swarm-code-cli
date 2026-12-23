"""A loopback OpenAI-compatible model that plays a whole session (stdlib only).

    python3 -I scripts/dev/fake_swarm_model.py PORT_FILE [SLOW_SECONDS [PORT]]

For looking at the TUI with several live runs and no real provider. The port
is written to PORT_FILE; give PORT to start again on the port that ncode saved
with its provider. It never connects anywhere. What it answers depends on who
asks (the system prompt) and on words in the task:

    assistant   plain text; "slow": text for SLOW_SECONDS (default 40);
                "plan": a plan, a file read and slow text;
                "check": a command that needs an approval in auto mode;
                "ask": two questions with options (`ask_user`);
                /create-workflow: runs a small three-phase workflow
    lead        starts three sub-agents, then reports; with "check" one of
                them asks for an approval, with "fail" all three fail
    sub-agent   "[read]", "[write]", "[check]", "[slow]" in its task
    worker      "[read]", "[slow]", or "[fail]": a refused request
"""
import json
import re
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT_FILE = sys.argv[1]
SLOW_SECONDS = float(sys.argv[2]) if len(sys.argv) > 2 else 40.0
PORT = int(sys.argv[3]) if len(sys.argv) > 3 else 0

WORKFLOW = '''meta = %{
  name: "outdated-packages",
  description: "List the packages that are behind",
  phases: ["Baseline", "Hunt", "Report"],
  budget: 8,
  args: %{}
}

phase("Baseline")
agent("[read] Read the readme.", capability: :read_only, name: "baseline")

phase("Hunt")
panel(["runtime", "development"], fn group ->
  agent("[slow] List the #{group} packages that are behind.", capability: :read_only, name: group)
end)

phase("Report")
report = agent("[read] Write the report.", capability: :read_only, name: "report")
complete(%{summary: to_string(report)})
'''

QUESTIONS = [
    {"question": "Where should the queue keep its jobs?", "header": "Storage",
     "options": [{"label": "In the database", "description": "No server of its own"},
                 {"label": "In a file", "description": "Fast, one reader"},
                 {"label": "In a queue server", "description": "One more thing to run"}]},
    {"question": "Which checks should run?", "header": "Checks", "multi_select": True,
     "options": [{"label": "Tests", "description": "All of them"},
                 {"label": "Links", "description": "In the docs"}]},
]

SLOW_TEXT = (
    "I compare the notes one by one. The first library keeps its jobs in the "
    "database, the second one streams them, and the third one needs a server "
    "of its own. I read the guides again before I decide. "
)


def text_of(message):
    content = message.get("content") or ""
    if isinstance(content, list):
        return " ".join(part.get("text", "") for part in content if isinstance(part, dict))
    return content


def call(name, args):
    return {"name": name, "arguments": json.dumps(args)}


def script(request):
    """{text, calls, slow, refuse} for one request."""
    messages = request.get("messages", [])
    system = " ".join(text_of(m) for m in messages if m.get("role") == "system")
    users = [text_of(m) for m in messages if m.get("role") == "user"]
    last = users[-1] if users else ""
    words = set(re.findall(r"\w+", last))
    after = []
    for message in messages:
        if message.get("role") == "user":
            after = []
        elif message.get("role") == "tool":
            after.append(message)
    tools = {t.get("function", {}).get("name") for t in request.get("tools") or []}

    if not tools:
        return {"text": "comparing the notes"}
    if "You are the Lead of" in system:
        return lead(messages)
    if "You are sub-agent" in system or "You are a worker agent" in system:
        return worker(" ".join(users), after)
    if "invoked /create-workflow" in system and "workflow_run" in tools:
        if after:
            return {"text": "The workflow is running. I say more when it is done."}
        return {"text": "I write a workflow with three phases.",
                "calls": [call("workflow_run", {"source": WORKFLOW, "args": {}})]}
    if "plan" in words and not after:
        steps = ["Read the code", "Run the tests", "Write the fix"]
        items = [{"text": s, "status": "in_progress" if i == 0 else "pending"}
                 for i, s in enumerate(steps)]
        return {"text": "I start with the code.",
                "calls": [call("update_plan", {"items": items}),
                          call("read_file", {"path": "README.md"}),
                          call("list_dir", {"path": "."})]}
    if "check" in words and not after:
        return {"text": "I run the checks.", "calls": [call("run_command", {"command": "make check"})]}
    if "ask" in words and not after:
        return {"text": "Two things first.", "calls": [call("ask_user", {"questions": QUESTIONS})]}
    if "slow" in words or "plan" in words:
        return {"text": SLOW_TEXT, "slow": True}
    return {"text": "The checkout code is fine. One total is rounded twice; I would round it once at the end."}


def lead(messages):
    if any(m.get("role") == "tool" for m in messages):
        return {"text": "## Result\n\nUse the first library: it needs no server of its own."}
    words = set(re.findall(r"\w+", " ".join(text_of(m) for m in messages if m.get("role") == "user")))
    agents = [("notes-one", "First notes", "[read] Read the first notes."),
              ("notes-two", "Second notes", "[write] Write notes/two.md."),
              ("notes-three", "Third notes", "[slow] Compare the third notes.")]
    if "check" in words:
        agents[1] = ("notes-check", "Check the notes", "[check] [slow] Check the notes.")
    if "fail" in words:
        agents = [(n, t, "[fail] " + task) for n, t, task in agents]
    return {"text": "I split this in three: one agent for each library.",
            "calls": [call("spawn_agent", {"name": n, "title": t, "task": task})
                      for n, t, task in agents]}


def worker(task, after):
    if "[fail]" in task:
        return {"refuse": "credits exhausted"}
    if "[check]" in task and not after:
        return {"text": "I run the checks.", "calls": [call("run_command", {"command": "make check"})]}
    if "[write]" in task and not after:
        return {"text": "I write the notes down.",
                "calls": [call("write_file", {"path": "notes/two.md", "content": "# Two\n\nIt streams.\n"})]}
    if "[read]" in task and not after:
        return {"text": "I read first.", "calls": [call("read_file", {"path": "README.md"}),
                                                  call("grep", {"pattern": "queue", "path": "."})]}
    if "[slow]" in task:
        return {"text": SLOW_TEXT, "slow": True}
    return {"text": "It keeps its jobs in the database and needs no server of its own."}


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def _json(self, status, value):
        body = json.dumps(value).encode()
        self.send_response(status)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(body)))
        self.send_header("connection", "close")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        self._json(200, {"object": "list", "data": [{"id": "fake-swarm", "object": "model"}]})

    def _event(self, delta, finish=None, usage=None):
        value = {"choices": [{"index": 0, "delta": delta, "finish_reason": finish}]}
        if usage:
            value["usage"] = usage
        self.wfile.write(b"data: " + json.dumps(value).encode() + b"\n\n")
        self.wfile.flush()

    def do_POST(self):
        length = int(self.headers.get("content-length", "0"))
        answer = script(json.loads(self.rfile.read(length)))
        if "refuse" in answer:
            self._json(400, {"error": {"message": answer["refuse"], "type": "invalid_request_error"}})
            return
        self.send_response(200)
        self.send_header("content-type", "text/event-stream")
        self.send_header("connection", "close")
        self.end_headers()
        try:
            self._stream(answer)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def _stream(self, answer):
        words = answer["text"].split(" ")
        if answer.get("slow"):
            deadline = time.monotonic() + SLOW_SECONDS
            index = 0
            while time.monotonic() < deadline:
                self._event({"content": words[index % len(words)] + " "})
                index += 1
                time.sleep(0.15)
        else:
            for word in words:
                self._event({"content": word + " "})
                time.sleep(0.02)
        calls = answer.get("calls") or []
        for index, function in enumerate(calls):
            self._event({"tool_calls": [{"index": index, "id": f"call_{time.time_ns()}_{index}",
                                         "type": "function", "function": function}]})
        usage = {"prompt_tokens": 1200, "completion_tokens": 60, "total_tokens": 1260}
        self._event({}, "tool_calls" if calls else "stop", usage)
        self.wfile.write(b"data: [DONE]\n\n")
        self.wfile.flush()
        self.close_connection = True


def main():
    server = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    server.daemon_threads = True
    with open(PORT_FILE, "w") as port_file:
        port_file.write(str(server.server_address[1]))
    server.serve_forever()


if __name__ == "__main__":
    main()
