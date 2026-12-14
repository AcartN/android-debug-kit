# Server (optional)

`logrelay.py` receives the sessions sent by the kit and shows them in a web page: live logs while
the tester reproduces the bug, then the video and the log files. One Python 3.10+ file, standard
library only.

Without a server, the kit still works: it produces a zip that the tester sends you.

## What it does

- **Tokens**: one per tester, named, reusable until you revoke it. The token is the only thing a
  tester needs; sessions are stored per token name.
- **Receiving**: live logs (`/ingest`) and finished files (`/upload/<file>`), both with the token.
  A file is kept only once fully received.
- **Limits**: 5 GB for all sessions together (the oldest are deleted first), 7 days of retention,
  2 GB per file, 3 uploads at the same time. All configurable, see the top of `logrelay.py`.
- **Viewer**: `/` shows the live logs (with a regex filter), the sessions, their videos and files.
- **App download** (optional): `/download/app-<token>.apk` serves one app file to token holders,
  if you have no other place to share it from.

## Run it

```sh
export LOGRELAY_PUBLIC_URL=https://logs.example.com
python3 logrelay.py tokens add tester-1        # prints the token
python3 logrelay.py tokens link tester-1       # prints the upload link and the command to give to the tester
python3 logrelay.py                            # listens on 127.0.0.1:8790
```

Revoke a token at any time with `python3 logrelay.py tokens revoke tester-1`.

Example systemd unit:

```ini
[Unit]
Description=Android debug kit server
After=network.target

[Service]
User=logrelay
WorkingDirectory=/var/lib/logrelay
Environment=LOGRELAY_PUBLIC_URL=https://logs.example.com
ExecStart=/usr/bin/python3 /opt/logrelay/logrelay.py
Restart=on-failure

[Install]
WantedBy=multi-user.target
```

## Expose it

Keep the server on `127.0.0.1` behind a reverse proxy with HTTPS, and expose **only** the routes the
testers need. The viewer has no login: keep it on a private network (VPN, Tailscale) or behind
the proxy's authentication.

| Route | Who |
|---|---|
| `/ingest`, `/upload/*`, `/download/*` | public, protected by the tokens |
| `/`, `/stream`, `/sessions.json`, `/files/*` | you only |

Example with Caddy:

```
logs.example.com {
    @public path /ingest /upload/* /download/*
    handle @public {
        reverse_proxy 127.0.0.1:8790 {
            flush_interval -1
        }
    }
    respond 404
}
```

`flush_interval -1` and no request buffering matter for the live logs, which are one long streamed
upload. With nginx, set `proxy_request_buffering off;` and a large `client_max_body_size` on
`/ingest` and `/upload/`.
