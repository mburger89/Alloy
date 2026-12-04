#!/usr/bin/env python3
"""A scripted Alloy plugin with no dependencies.

Alloy speaks Content-Length framed JSON-RPC 2.0 on stdin/stdout. stdout carries only frames; anything for the log
goes to stderr. Files, if any, go under the TMPDIR folder.
"""
import json
import sys

clicks = 0


def send(message):
    body = json.dumps({"jsonrpc": "2.0", **message}).encode()
    sys.stdout.buffer.write(b"Content-Length: %d\r\n\r\n" % len(body) + body)
    sys.stdout.buffer.flush()


def render_panel():
    send({"method": "panel/render", "params": {"panelId": "main", "tree": {
        "type": "vstack", "key": "root", "children": [
            {"type": "text", "key": "title", "text": f"Clicked {clicks} times"},
            {"type": "button", "key": "click", "title": "Click me"},
        ]}}})


def handle(message):
    global clicks
    method, ident, params = message.get("method"), message.get("id"), message.get("params") or {}
    if method == "initialize":
        send({"id": ident, "result": {"apiVersion": 1}})
    elif method == "commands/execute":
        send({"method": "window/showMessage", "params": {"type": "info", "message": "Hello from the plugin"}})
        send({"id": ident, "result": {}})
    elif method == "panel/opened":
        render_panel()
    elif method == "panel/event" and params.get("key") == "click":
        clicks += 1
        render_panel()
    elif ident is not None and method is not None:
        # Notifications (initialized, workspace/opened, ...) need no answer; unknown requests do.
        send({"id": ident, "error": {"code": -32601, "message": f"method not found: {method}"}})


def read_message():
    length = None
    while True:
        line = sys.stdin.buffer.readline()
        if not line:
            return None  # Alloy closed stdin: exit.
        line = line.strip()
        if not line:
            break
        name, _, value = line.partition(b":")
        if name.lower() == b"content-length":
            length = int(value)
    return json.loads(sys.stdin.buffer.read(length)) if length is not None else None


while (incoming := read_message()) is not None:
    handle(incoming)
