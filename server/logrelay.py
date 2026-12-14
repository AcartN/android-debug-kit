#!/usr/bin/env python3
"""Android debug kit server: receives the sessions sent by the client, and shows them.

POST|PUT /ingest  (public, Bearer token)  : streamed logcat body (chunked), stored and broadcast
PUT  /upload/<file> (public, Bearer token) : a finished file of the session (screen.mkv, screen.mp4, logcat-local.txt, logcat-before.txt, scrcpy.log)
  Both take an "X-Session" header (a-z, A-Z, 0-9, -) so that a session's files share one folder:
  <LOGRELAY_DIR>/<token name>/<session>/
GET  /download/app-<token>.apk (public) : an optional app (LOGRELAY_APK) for token holders, to pass to the
  client with -Apk when you have no other place to share it from
GET  /stream  (private)                : Server-Sent Events of the live lines
GET  /sessions.json (private)          : the sessions and their files
GET  /files/<name>/<session>/<file> (private) : a stored file (Range supported, for video seeking)
GET  /        (private)                : viewer page (live logs, sessions, videos)

Tokens: named, reusable until revoked, one line "<name> <token>" each in LOGRELAY_TOKENS_FILE.
  logrelay.py tokens add <name>      create a token and print it
  logrelay.py tokens list            list the names
  logrelay.py tokens link <name>     print the upload link and the command to give to the tester
  logrelay.py tokens revoke <name>   revoke a token

Environment:
  LOGRELAY_TOKENS_FILE file holding the tokens (default ./tokens)
  LOGRELAY_DIR         where sessions are stored (default ./sessions)
  LOGRELAY_APK         optional app served to token holders (default ./app.apk)
  LOGRELAY_PUBLIC_URL  public address of this server, required by "tokens link" (e.g. https://logs.example.com)
  LOGRELAY_BIND        host (default 127.0.0.1), LOGRELAY_PORT (default 8790)
  LOGRELAY_MAX_BYTES   max bytes of a live logcat (default 200 MB)
  LOGRELAY_MAX_UPLOAD  max bytes of an uploaded file (default 2 GB)
  LOGRELAY_QUOTA       max bytes of all sessions together (default 5 GB); beyond it, the oldest sessions are deleted
                       once a new file has been fully received
  LOGRELAY_RETENTION_DAYS  sessions untouched for longer are deleted, checked every hour (default 7)
  LOGRELAY_MAX_PARALLEL_UPLOADS  uploads received at the same time, all tokens together (default 3); one per token
"""
import shutil
import hmac
import json
import os
import re
import secrets
import sys
import queue
import threading
import time
from email.utils import formatdate
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

TOKENS_FILE = Path(os.environ.get("LOGRELAY_TOKENS_FILE", "tokens"))
DIR = Path(os.environ.get("LOGRELAY_DIR", "sessions"))
BIND = os.environ.get("LOGRELAY_BIND", "127.0.0.1")
PORT = int(os.environ.get("LOGRELAY_PORT", "8790"))
PUBLIC_URL = os.environ.get("LOGRELAY_PUBLIC_URL", "").rstrip("/")
INSTALL_URL = "https://github.com/AcartN/android-debug-kit/releases/latest/download/install.ps1"
DOWNLOAD_APK = re.compile(r"^/download/app-([A-Za-z0-9_-]{20,})\.apk$")
APK = Path(os.environ.get("LOGRELAY_APK", "app.apk"))
MAX_BYTES = int(os.environ.get("LOGRELAY_MAX_BYTES", str(200 * 1024 * 1024)))
MAX_UPLOAD = int(os.environ.get("LOGRELAY_MAX_UPLOAD", str(2 * 1024 * 1024 * 1024)))
QUOTA = int(os.environ.get("LOGRELAY_QUOTA", str(5 * 1024 * 1024 * 1024)))
RETENTION_DAYS = float(os.environ.get("LOGRELAY_RETENTION_DAYS", "7"))
MAX_PARALLEL_UPLOADS = int(os.environ.get("LOGRELAY_MAX_PARALLEL_UPLOADS", "3"))
MAX_CHUNK = 1024 * 1024
SESSION = re.compile(r"^[A-Za-z0-9][A-Za-z0-9-]{0,39}$")
UPLOAD = re.compile(r"^/upload/(screen\.mkv|screen\.mp4|logcat-local\.txt|logcat-before\.txt|scrcpy\.log)$")
FILE = re.compile(r"^/files/([a-z0-9][a-z0-9-]{0,39})/([A-Za-z0-9][A-Za-z0-9-]{0,39})/([A-Za-z0-9][A-Za-z0-9.-]{0,60})$")

listeners: set[queue.Queue] = set()
quota_lock = threading.Lock()
uploading: set[str] = set()
live_folders: set[Path] = set()


class BadBody(Exception):
    pass
lock = threading.Lock()
busy: set[str] = set()
NAME = re.compile(r"^[a-z0-9][a-z0-9-]{0,39}$")

PAGE = """<!doctype html><meta charset=utf-8><title>Android debug kit</title>
<style>body{margin:0;background:#111;color:#ddd;font:12px monospace;display:flex;height:100vh}
#side{width:340px;overflow:auto;border-right:1px solid #333;padding:8px;box-sizing:border-box}
#main{flex:1;display:flex;flex-direction:column;min-width:0}#f{flex:1;overflow:auto;padding:8px}
input{width:100%;box-sizing:border-box;padding:6px;background:#222;color:#fff;border:0}
video{width:100%;margin:6px 0}a{color:#8af}.E{color:#f66}.W{color:#fc6}h3{margin:6px 0}</style>
<div id=side><h3>Sessions</h3><div id=s></div></div>
<div id=main><input id=q placeholder="filter (regex), e.g. MyTag|libnfc"><div id=f></div></div><script>
const f=document.getElementById('f'),q=document.getElementById('q'),sd=document.getElementById('s');
const es=new EventSource('stream');es.onmessage=e=>{let r;try{r=new RegExp(q.value,'i')}catch{r=/.*/}
if(e.data.includes('=== file'))loadSessions();
if(q.value&&!r.test(e.data))return;const d=document.createElement('div');const m=e.data.match(/ ([EW]) /);
if(m)d.className=m[1];d.textContent=e.data;
const bottom=f.scrollTop+f.clientHeight>=f.scrollHeight-50;f.appendChild(d);if(bottom)f.scrollTop=f.scrollHeight};
async function loadSessions(){const list=await (await fetch('sessions.json')).json();sd.innerHTML='';
for(const x of list){const b=document.createElement('div');b.innerHTML='<h3>'+x.name+' / '+x.session+'</h3>';
for(const file of x.files){const u='files/'+x.name+'/'+x.session+'/'+file.file;
if(/\\.(mp4|mkv)$/.test(file.file)){const v=document.createElement('video');v.controls=true;v.src=u;b.appendChild(v)}
const a=document.createElement('a');a.href=u;a.textContent=file.file+' ('+(file.size/1048576).toFixed(1)+' MB)';
b.appendChild(a);b.appendChild(document.createElement('br'))}sd.appendChild(b)}}
loadSessions();
</script>""".encode()


def read_tokens() -> dict[str, str]:
    if not TOKENS_FILE.exists():
        return {}
    tokens = {}
    for line in TOKENS_FILE.read_text().splitlines():
        parts = line.split()
        if len(parts) == 2:
            tokens[parts[0]] = parts[1]
    return tokens


def write_tokens(tokens: dict[str, str]) -> None:
    tmp = TOKENS_FILE.with_suffix(".tmp")
    tmp.write_text("".join("%s %s\n" % item for item in tokens.items()))
    os.chmod(tmp, 0o600)
    tmp.replace(TOKENS_FILE)


def token_name(header: str | None) -> str | None:
    if not header or not header.startswith("Bearer "):
        return None
    return name_of(header[7:].strip())


def name_of(given: str) -> str | None:
    for name, token in read_tokens().items():
        if hmac.compare_digest(given, token):
            return name
    return None


def file_stats(session_dir: Path) -> list[os.stat_result]:
    """Stats of the files of a session; files renamed or deleted meanwhile are skipped."""
    stats = []
    try:
        for f in session_dir.rglob("*"):
            try:
                if f.is_file():
                    stats.append(f.stat())
            except FileNotFoundError:
                pass
    except FileNotFoundError:
        pass
    return stats


def session_size(session_dir: Path) -> int:
    return sum(stat.st_size for stat in file_stats(session_dir))


def session_age(session_dir: Path) -> float:
    times = [stat.st_mtime for stat in file_stats(session_dir)]
    if not times:
        try:
            times = [session_dir.stat().st_mtime]
        except FileNotFoundError:
            return 0
    return time.time() - max(times)


def safe_clean_up(keep: Path | None = None) -> None:
    try:
        clean_up(keep)
    except Exception as error:
        print("clean-up failed: %r" % error, flush=True)


def remove_if_empty(folder: Path) -> None:
    with quota_lock:
        try:
            folder.rmdir()
        except OSError:
            pass


def clean_up_every_hour() -> None:
    while True:
        time.sleep(3600)
        safe_clean_up()


def clean_up(keep: Path | None = None) -> None:
    """Deletes the sessions older than the retention, then the oldest ones (first in, first out) beyond the quota."""
    with quota_lock:
        sessions = []
        if DIR.is_dir():
            for token_dir in DIR.iterdir():
                if token_dir.is_dir():
                    sessions += [d for d in token_dir.iterdir() if d.is_dir()]
        kept = []
        for session_dir in sessions:
            if session_dir in live_folders:
                continue
            if session_dir != keep and session_age(session_dir) > RETENTION_DAYS * 86400:
                shutil.rmtree(session_dir, ignore_errors=True)
                broadcast("=== retention: session %s/%s deleted ===" % (session_dir.parent.name, session_dir.name))
            else:
                try:
                    kept.append((session_dir.stat().st_mtime, session_dir, session_size(session_dir)))
                except FileNotFoundError:
                    pass
        kept.sort()
        total = sum(size for _, _, size in kept)
        for _, session_dir, size in kept:
            if total <= QUOTA:
                break
            if session_dir == keep:
                continue
            shutil.rmtree(session_dir, ignore_errors=True)
            total -= size
            broadcast("=== quota: session %s/%s deleted ===" % (session_dir.parent.name, session_dir.name))


def broadcast(line: str) -> None:
    with lock:
        for q in list(listeners):
            try:
                q.put_nowait(line)
            except queue.Full:
                listeners.discard(q)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        message = re.sub(r"/download/app-[^/\s\"]+", "/download/app-<masked>", fmt % args)
        print("%s %s" % (self.address_string(), message), flush=True)

    def session_folder(self, name: str) -> Path | None:
        session = self.headers.get("X-Session") or time.strftime("%Y%m%d-%H%M%S")
        if not SESSION.match(session):
            return None
        return DIR / name / session

    def continue_if_expected(self):
        if self.headers.get("Expect", "").lower() == "100-continue":
            self.send_response_only(100)
            self.end_headers()

    def reply_ok(self):
        self.send_response(200)
        self.send_header("Content-Length", "3")
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(b"ok\n")

    def do_POST(self):
        if self.path != "/ingest":
            return self.send_error(404)
        name = token_name(self.headers.get("Authorization"))
        if name is None:
            return self.send_error(401)
        folder = self.session_folder(name)
        if folder is None:
            return self.send_error(400, "bad X-Session")
        with lock:
            if name in busy:
                return self.send_error(409, "a session is already running for this token")
            busy.add(name)
        try:
            self.ingest(name, folder)
        finally:
            with lock:
                busy.discard(name)

    def do_PUT(self):
        upload = UPLOAD.match(self.path)
        if not upload:
            return self.do_POST()
        name = token_name(self.headers.get("Authorization"))
        if name is None:
            return self.send_error(401)
        folder = self.session_folder(name)
        if folder is None:
            return self.send_error(400, "bad X-Session")
        chunked = self.headers.get("Transfer-Encoding", "").lower() == "chunked"
        try:
            declared = int(self.headers.get("Content-Length") or -1)
        except ValueError:
            return self.send_error(400, "bad Content-Length")
        if not chunked and declared < 0:
            return self.send_error(400, "Content-Length required")
        if declared > MAX_UPLOAD:
            return self.send_error(413)
        with lock:
            if name in uploading or len(uploading) >= MAX_PARALLEL_UPLOADS:
                return self.send_error(429, "too many uploads at the same time")
            uploading.add(name)
        try:
            self.receive_file(name, folder, upload.group(1))
        finally:
            with lock:
                uploading.discard(name)

    def receive_file(self, name: str, folder: Path, file_name: str):
        folder.mkdir(parents=True, exist_ok=True)
        self.continue_if_expected()
        target = folder / file_name
        partial = folder / (file_name + ".part")
        prefix = "[%s] " % name
        total = 0
        try:
            with partial.open("wb") as out:
                for chunk in self.body_chunks():
                    total += len(chunk)
                    if total > MAX_UPLOAD:
                        raise BadBody("too big")
                    out.write(chunk)
        except (BadBody, OSError) as error:
            partial.unlink(missing_ok=True)
            remove_if_empty(folder)
            broadcast(prefix + "=== file %s/%s refused: %s ===" % (folder.name, file_name, error))
            self.close_connection = True
            if isinstance(error, BadBody):
                try:
                    self.send_error(413 if str(error) == "too big" else 400, str(error))
                except OSError:
                    pass
            return
        partial.replace(target)
        broadcast(prefix + "=== file %s/%s received (%.1f MB) ===" % (folder.name, file_name, total / 1048576))
        safe_clean_up(keep=folder)
        self.reply_ok()

    def ingest(self, name: str, folder: Path):
        folder.mkdir(parents=True, exist_ok=True)
        with lock:
            live_folders.add(folder)
        try:
            self.receive_live(name, folder)
        finally:
            with lock:
                live_folders.discard(folder)

    def receive_live(self, name: str, folder: Path):
        safe_clean_up(keep=folder)
        self.continue_if_expected()
        path = folder / "logcat-direct.txt"
        n = 1
        while path.exists():
            n += 1
            path = folder / ("logcat-direct-%d.txt" % n)
        prefix = "[%s] " % name
        broadcast(prefix + "=== session %s/%s ===" % (folder.name, path.name))
        total = 0
        pending = b""
        checked = time.monotonic()
        with path.open("wb") as out:
            for chunk in self.body_chunks(tolerate_errors=True):
                if time.monotonic() - checked > 5:
                    checked = time.monotonic()
                    safe_clean_up(keep=folder)
                    if name not in read_tokens():
                        broadcast(prefix + "=== token revoked ===")
                        break
                total += len(chunk)
                if total > MAX_BYTES:
                    broadcast(prefix + "=== size limit reached ===")
                    break
                out.write(chunk)
                out.flush()
                pending += chunk
                *lines, pending = pending.split(b"\n")
                for line in lines:
                    broadcast(prefix + line.decode("utf-8", "replace").rstrip("\r"))
        broadcast(prefix + "=== session ended ===")
        try:
            self.reply_ok()
        except OSError:
            self.close_connection = True

    def body_chunks(self, tolerate_errors: bool = False):
        """Yields the request body. Raises BadBody if it is cut or malformed, unless tolerate_errors (live logs)."""
        try:
            if self.headers.get("Transfer-Encoding", "").lower() == "chunked":
                while True:
                    size_line = self.rfile.readline(1024)
                    if not size_line.endswith(b"\n"):
                        raise BadBody("body cut")
                    try:
                        size = int(size_line.split(b";")[0].strip(), 16)
                    except ValueError:
                        raise BadBody("bad chunk")
                    if size == 0:
                        self.rfile.readline(1024)
                        return
                    if size < 0:
                        raise BadBody("bad chunk")
                    while size > 0:
                        data = self.rfile.read(min(size, MAX_CHUNK))
                        if not data:
                            raise BadBody("body cut")
                        size -= len(data)
                        yield data
                    self.rfile.readline(1024)
            else:
                remaining = int(self.headers.get("Content-Length") or 0)
                while remaining > 0:
                    data = self.rfile.read1(min(65536, remaining))
                    if not data:
                        raise BadBody("body cut")
                    remaining -= len(data)
                    yield data
        except (BadBody, OSError):
            if not tolerate_errors:
                raise

    def send_apk(self, head: bool = False):
        if not APK.is_file():
            return self.send_error(404)
        stat = APK.stat()
        self.send_response(200)
        self.send_header("Content-Type", "application/vnd.android.package-archive")
        self.send_header("Content-Disposition", 'attachment; filename="app.apk"')
        self.send_header("Content-Length", str(stat.st_size))
        # Lets the client tell whether the app changed without downloading it again
        self.send_header("Last-Modified", formatdate(stat.st_mtime, usegmt=True))
        self.send_header("ETag", '"%x-%x"' % (stat.st_size, stat.st_mtime_ns))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        if head:
            return
        with APK.open("rb") as source:
            while chunk := source.read(1024 * 1024):
                self.wfile.write(chunk)

    def send_sessions(self):
        sessions = []
        if DIR.is_dir():
            for token_dir in sorted(DIR.iterdir()):
                if not token_dir.is_dir():
                    continue
                for session_dir in sorted(token_dir.iterdir(), reverse=True):
                    if session_dir.is_dir():
                        files = [
                            {"file": f.name, "size": f.stat().st_size}
                            for f in sorted(session_dir.iterdir())
                            if f.is_file() and not f.name.endswith(".part")
                        ]
                        sessions.append({"name": token_dir.name, "session": session_dir.name, "files": files})
        sessions.sort(key=lambda x: x["session"], reverse=True)
        data = json.dumps(sessions).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)

    def send_stored(self, path: Path):
        if not path.is_file() or path.name.endswith(".part"):
            return self.send_error(404)
        size = path.stat().st_size
        start, end = 0, size - 1
        ranged = re.match(r"^bytes=(\d*)-(\d*)$", self.headers.get("Range", ""))
        if ranged and (ranged.group(1) or ranged.group(2)):
            if ranged.group(1):
                start = int(ranged.group(1))
                end = int(ranged.group(2)) if ranged.group(2) else size - 1
            else:
                start = max(0, size - int(ranged.group(2)))
            end = min(end, size - 1)
            if start > end:
                return self.send_error(416)
            self.send_response(206)
            self.send_header("Content-Range", "bytes %d-%d/%d" % (start, end, size))
        else:
            self.send_response(200)
        types = {".mp4": "video/mp4", ".mkv": "video/x-matroska", ".txt": "text/plain; charset=utf-8", ".log": "text/plain; charset=utf-8"}
        self.send_header("Content-Type", types.get(path.suffix, "application/octet-stream"))
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Length", str(end - start + 1))
        self.end_headers()
        with path.open("rb") as source:
            source.seek(start)
            remaining = end - start + 1
            while remaining > 0:
                chunk = source.read(min(1024 * 1024, remaining))
                if not chunk:
                    break
                self.wfile.write(chunk)
                remaining -= len(chunk)

    def do_HEAD(self):
        download_apk = DOWNLOAD_APK.match(self.path)
        if download_apk and name_of(download_apk.group(1)) is not None:
            return self.send_apk(head=True)
        self.send_response(404)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def do_GET(self):
        download_apk = DOWNLOAD_APK.match(self.path)
        if download_apk:
            if name_of(download_apk.group(1)) is None:
                return self.send_error(404)
            return self.send_apk()
        if self.path == "/sessions.json":
            return self.send_sessions()
        stored = FILE.match(self.path)
        if stored:
            return self.send_stored(DIR / stored.group(1) / stored.group(2) / stored.group(3))
        if self.path == "/":
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(PAGE)))
            self.end_headers()
            self.wfile.write(PAGE)
            return
        if self.path != "/stream":
            return self.send_error(404)
        q: queue.Queue = queue.Queue(maxsize=10000)
        with lock:
            listeners.add(q)
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("X-Accel-Buffering", "no")
        self.end_headers()
        try:
            while True:
                try:
                    line = q.get(timeout=15)
                    self.wfile.write(b"data: " + line.encode() + b"\n\n")
                except queue.Empty:
                    self.wfile.write(b": ping\n\n")
                self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            pass
        finally:
            with lock:
                listeners.discard(q)


def tokens_cli(args: list[str]) -> int:
    tokens = read_tokens()
    if args == ["list"]:
        for name in tokens:
            print(name)
        return 0
    if len(args) == 2 and args[0] == "add" and NAME.match(args[1]):
        if args[1] in tokens:
            print("token %s already exists" % args[1], file=sys.stderr)
            return 1
        token = secrets.token_urlsafe(24)
        while token.startswith("-"):
            token = secrets.token_urlsafe(24)
        tokens[args[1]] = token
        write_tokens(tokens)
        print(tokens[args[1]])
        return 0
    if len(args) == 2 and args[0] == "link":
        if args[1] not in tokens:
            print("unknown token %s" % args[1], file=sys.stderr)
            return 1
        if not PUBLIC_URL:
            print("set LOGRELAY_PUBLIC_URL to the public address of this server first", file=sys.stderr)
            return 1
        print("upload link, pasted by the tester at the end of a recording:")
        print("  %s/send/%s" % (PUBLIC_URL, tokens[args[1]]))
        print("or a command that sends everything, logs included live:")
        print("  & ([scriptblock]::Create((irm %s))) -Server '%s' -Token '%s'" % (INSTALL_URL, PUBLIC_URL, tokens[args[1]]))
        return 0
    if len(args) == 2 and args[0] == "revoke":
        if tokens.pop(args[1], None) is None:
            print("unknown token %s" % args[1], file=sys.stderr)
            return 1
        write_tokens(tokens)
        return 0
    print("usage: logrelay.py tokens add <name> | list | link <name> | revoke <name>  (name: a-z, 0-9, -)", file=sys.stderr)
    return 2


if __name__ == "__main__":
    if sys.argv[1:2] == ["tokens"]:
        sys.exit(tokens_cli(sys.argv[2:]))
    clean_up()
    threading.Thread(target=clean_up_every_hour, daemon=True).start()
    print("logrelay on %s:%d" % (BIND, PORT), flush=True)
    ThreadingHTTPServer((BIND, PORT), Handler).serve_forever()
