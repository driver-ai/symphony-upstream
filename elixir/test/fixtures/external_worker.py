"""Exercise the Symphony worker contract without a real harness."""

import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen


def event(name):
    print(json.dumps({"schema_version": 1, "event": name}), flush=True)


def tool_call():
    request = Request(
        os.environ["SYMPHONY_TOOL_BRIDGE_URL"],
        headers={"Authorization": "Bearer " + os.environ["SYMPHONY_TOOL_BRIDGE_TOKEN"]},
        data=json.dumps(
            {
                "jsonrpc": "2.0",
                "id": 1,
                "method": "tools/call",
                "params": {"name": "linear_read", "arguments": {"operation": "issue"}},
            }
        ).encode(),
    )
    with urlopen(request, timeout=2) as response:
        return json.load(response)


def cancel(_signal, _frame):
    try:
        tool_call()
    except (HTTPError, URLError):
        Path("revoked").touch()
    child.wait(timeout=2)
    Path("reaped").touch()
    sys.exit(0)


request = json.loads(sys.stdin.readline())
assert request["schema_version"] == 1
for key in ("invocation_id", "harness", "model", "mode"):
    assert (request[key] or "") == os.environ["SYMPHONY_" + key.upper()]
assert request["workspace"] == os.getcwd()
assert request["issue"]["id"] == os.environ["SYMPHONY_ISSUE_ID"]
assert request["issue"]["identifier"] == os.environ["SYMPHONY_ISSUE_IDENTIFIER"]
assert request["tool_bridge"] == {
    "url": os.environ["SYMPHONY_TOOL_BRIDGE_URL"],
    "token": os.environ["SYMPHONY_TOOL_BRIDGE_TOKEN"],
}

scenario = request["prompt"]
if scenario == "stop":
    child = subprocess.Popen(["sleep", "60"])
    signal.signal(signal.SIGTERM, cancel)

if scenario == "force":
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    child = subprocess.Popen(["sleep", "60"])
    Path("processes").write_text(f"{os.getpid()} {child.pid}")

event("started")

if scenario == "tool":
    event("activity")
    assert tool_call()["result"]["isError"] is False
elif scenario == "heartbeat":
    while True:
        event("heartbeat")
        print("raw output", flush=True)
        time.sleep(0.03)
elif scenario == "activity":
    for _ in range(12):
        event("activity")
        event("heartbeat")
        time.sleep(0.05)
elif scenario in ("stop", "silent", "force"):
    time.sleep(60)
elif scenario == "retry":
    event("error")
    sys.exit(75)
elif scenario == "fail":
    sys.exit(7)
elif scenario == "missing_finished":
    sys.exit(0)
elif scenario == "error":
    event("error")
    sys.exit(0)

event("finished")
