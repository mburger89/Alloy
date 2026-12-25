import Foundation

/// The program the idle bench runs on the server (`python3 -` over ssh, the script on stdin). It starts the alloy-host given as its
/// first argument on a temp home, plays one session against it (handshake, hello, attach, watch, the login-shell PATH, 30 listings
/// and kind checks, 30 reads; no `watch.stop`), disconnects, waits for the daemon to go idle, then prints one JSON line per run:
/// the `smaps_rollup` text and the thread count at the start of the idle window, and the `stat` text at its start and its end.
/// The session ends with `watch.stop`; the window starts once the daemon has been down to two threads for 3 s.
/// It deletes its temp directories and kills only the daemon it started. Needs python3 on the server (every supported distribution has it).
public enum HostIdleDriver {
    public static let script = #"""
import glob, json, os, shutil, socket, struct, subprocess, sys, tempfile, time

binary, runs, window = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])

class Client:
    def __init__(self, path):
        self.sock = socket.socket(socket.AF_UNIX); self.sock.settimeout(30); self.sock.connect(path)
        self.reader = self.sock.makefile("rb")
        hello = {"protocolMajor": 1, "appVersion": "idle-bench", "role": "client",
                 "window": {"control": 1 << 24, "blob": 1 << 24, "other": 1 << 20}}
        self.sock.sendall(json.dumps(hello).encode() + b"\n")
        self.reader.readline(); self.ident = 0; self.pending = b""
    def call(self, method, params):
        self.ident += 1
        body = json.dumps({"jsonrpc": "2.0", "id": self.ident, "method": method, "params": params}).encode()
        body = b"Content-Length: %d\r\n\r\n" % len(body) + body
        self.sock.sendall(struct.pack(">IBI", 1, 0, len(body)) + body)
        while True:
            channel, kind, length = struct.unpack(">IBI", self.reader.read(9)); data = self.reader.read(length)
            if channel == 1 and kind == 0:
                self.pending += data
                while b"\r\n\r\n" in self.pending:
                    head, rest = self.pending.split(b"\r\n\r\n", 1); size = int(head.split(b":")[1])
                    if len(rest) < size: break
                    message, self.pending = json.loads(rest[:size]), rest[size:]
                    if message.get("id") == self.ident and "method" not in message:
                        if "error" in message: raise RuntimeError(method + ": " + json.dumps(message["error"]))
                        return message.get("result")

def read(path):
    with open(path) as f: return f.read()

def one_run():
    home = tempfile.mkdtemp(prefix="alloy-idle-bench-"); tree = tempfile.mkdtemp(prefix="alloy-idle-tree-")
    for i in range(200):
        with open("%s/f%d.txt" % (tree, i), "w") as f: f.write("hello\n" * 200)
    daemon = subprocess.Popen([binary, "daemon"], env=dict(os.environ, ALLOY_HOST_HOME=home, ALLOY_HOST_LAUNCHD="0"),
                              stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
    try:
        sockets = []
        for _ in range(100):
            sockets = [p for p in glob.glob(home + "/**", recursive=True) if os.path.exists(p) and (os.stat(p).st_mode >> 12) == 12]
            if sockets: break
            time.sleep(0.1)
        client = Client(sockets[0])
        client.call("host.hello", {"clientID": "6F9619FF-8B86-D011-B42D-00C04FC964FF", "clientName": "idle-bench"})
        client.call("project.attach", {"root": tree, "takeOver": True})
        watch = client.call("watch.start", {"root": tree})
        client.call("proc.loginPATH", {})
        for _ in range(30):
            client.call("fs.list", {"path": tree}); client.call("fs.kind", {"path": tree})
        for i in range(30): client.call("fs.read", {"path": "%s/f%d.txt" % (tree, i)})
        client.call("watch.stop", {"watchID": watch["watchID"]})   # a clean detach: an unstopped watch lives on for 60 s (its reconnect grace)
        client.sock.shutdown(socket.SHUT_RDWR); client.sock.close()
        # The daemon notices the disconnect and enters its idle state; the kernel retires the worker threads the session spawned
        # (within about 20 s). The window starts once the daemon has been down to its two threads for 3 s running.
        calm = 0
        for _ in range(90):
            time.sleep(1)
            calm = calm + 1 if len(os.listdir("/proc/%d/task" % daemon.pid)) <= 2 else 0
            if calm >= 3: break
        os.sync()                           # a binary copied just now would otherwise show as dirty page cache
        rollup = read("/proc/%d/smaps_rollup" % daemon.pid); stat0 = read("/proc/%d/stat" % daemon.pid)
        threads = len(os.listdir("/proc/%d/task" % daemon.pid))
        time.sleep(window)
        stat1 = read("/proc/%d/stat" % daemon.pid)
        print(json.dumps({"rollup": rollup, "stat0": stat0, "stat1": stat1, "threads": threads}), flush=True)
    finally:
        daemon.kill(); daemon.wait(); shutil.rmtree(home, ignore_errors=True); shutil.rmtree(tree, ignore_errors=True)

for _ in range(runs): one_run()
"""#
}
