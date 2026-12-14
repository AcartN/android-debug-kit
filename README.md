# Android debug kit

Records the screen and the logs of an Android phone while someone reproduces a bug, from a Windows
computer, with one command. Made for testers who are not developers: no Android Studio, nothing to
configure, every step is explained in the terminal.

What you get for each recording session:

- `screen.mkv`: a video of the phone screen (small, no sound), made with [scrcpy](https://github.com/Genymobile/scrcpy)
- `logcat-before.txt`: the phone logs from before the recording
- `logcat-local.txt`: the phone logs during the recording
- `scrcpy.log`: the screen tool output
- a zip with all of them, ready to send

Optionally, the kit also installs the app to test on the phone, and sends everything to your own
server, logs included live while the bug is reproduced (see [server](server/README.md)).

## For the tester

Once, on the phone: Settings > About phone > tap "Build number" 7 times, then Settings > System >
Developer options > turn on "USB debugging".

On the computer, open PowerShell (right-click the Start button > "Terminal" on Windows 11,
"Windows PowerShell" on Windows 10), paste the command you received, press Enter, and follow the
4 steps:

1. **Debug environment**: installs scrcpy (and adb, which comes with it) with winget on the first
   run. If winget is missing or blocked, a portable copy is downloaded instead.
2. **Phone connection**: plug the phone in with USB, tap "Allow" on the phone if asked.
3. **App to test**: installs the app given by the team, if any and if not installed yet.
4. **Recording**: a window shows the phone screen. Reproduce the bug, then come back to the
   terminal and press Enter.

At the end, the File Explorer shows the zip of the session: send it to the team (unless it was
sent automatically).

To start again later: run the same command, or double-click `debug-kit.cmd` in the
`AndroidDebugKit` folder of your user profile. The kit updates itself to the latest version on each
run.

To remove everything: delete the `AndroidDebugKit` folder, then uninstall scrcpy
(`winget uninstall Genymobile.scrcpy`).

## For the team

The simplest command records locally and produces a zip:

```powershell
irm https://github.com/AcartN/android-debug-kit/releases/latest/download/install.ps1 | iex
```

With options:

```powershell
& ([scriptblock]::Create((irm https://github.com/AcartN/android-debug-kit/releases/latest/download/install.ps1))) -Apk https://files.example.com/app-debug.apk -Package com.example.app
```

| Option | Meaning |
|---|---|
| `-Apk` | the app to install: a direct download link, or a file path. A link is downloaded again only when the file changes on the server |
| `-Package` | the package name of that app (`com.example.app`). With it, the kit skips the install when the same app is already on the phone, and can replace a version that cannot be updated |
| `-Server` | your [server](server/README.md), to receive the sessions |
| `-Token` | the tester's token on that server |

Options are saved in `AndroidDebugKit\config.json`: later runs keep them. To change the app, run
the command again with the new `-Apk`. A tester can also drop any `.apk` file in the
`AndroidDebugKit` folder: it is used instead of the configured one.

The link given to `-Apk` must download the file directly (for example a Nextcloud public share link
with `/download` at the end). Links that need a login, like Slack files, do not work: send the file
itself and ask the tester to put it in the `AndroidDebugKit` folder.

### Why a command and not a downloaded script

Windows marks every file downloaded from a browser, a chat or an email, and shows a security warning
when such a script is started. A command pasted in PowerShell downloads the kit itself, so there is
no warning, and the code that runs is the one published here.

### Known limits

- Windows 10 or 11 (curl and winget come with them).
- On computers locked down by an IT department, PowerShell scripts or winget can be blocked.
- On old Windows 10 installs, if the command fails with "Could not create SSL/TLS secure channel",
  run `[Net.ServicePointManager]::SecurityProtocol = 'Tls12'` first.

## Publishing a version

Push a tag starting with `v` (for example `v1.0.0`): the release workflow publishes `install.ps1`
and `debug-kit.ps1` as release assets, and every kit picks the new version up on its next run.

## License

[MIT](LICENSE)
