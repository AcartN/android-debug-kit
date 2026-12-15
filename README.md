# Android debug kit

Records the screen and the logs of an Android phone while someone reproduces a bug, from a Windows
computer or a Mac, with one command. Made for testers who are not developers: no Android Studio, nothing to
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
   The first time adb starts, Windows may ask whether it can use the network (firewall): the kit
   does not need it, click Cancel.
2. **Phone connection**: plug the phone in with USB, tap "Allow" on the phone if asked.
3. **App to test**: the kit waits here. Press Enter to use the app given by the team, or drag an
   `.apk` file into the terminal window (this pastes its path), then press Enter. The app is
   installed if it is not on the phone yet. Press Enter alone to keep the app already on the phone.
4. **Recording**: a window shows the phone screen. Reproduce the bug, then come back to the
   terminal and press Enter.

At the end, if the team gave you an upload link (`https://.../send/...`), paste it in the terminal:
the video and the logs are sent (the link is asked again on the next recording). Otherwise press
Enter: the File Explorer shows the zip of the session, to send to the team another way.

To start again later: run the same command, or double-click `debug-kit.cmd` in the
`AndroidDebugKit` folder of your user profile. The kit updates itself to the latest version on each
run.

To remove everything: delete the `AndroidDebugKit` folder, then uninstall scrcpy
(`winget uninstall Genymobile.scrcpy`).

### On a Mac

Open the Terminal app (Applications > Utilities > Terminal), paste the command you received, press
Enter, and follow the same 4 steps. The differences:

- Step 1 downloads scrcpy and adb into the kit folder on the first run (13 MB). If an Android SDK
  is already on the Mac, its adb is used. macOS may ask whether adb can accept incoming network
  connections: the kit does not need it, click Deny.
- Step 3: drag the `.apk` file from the Finder into the Terminal window, then press Enter.
- At the end, the Finder shows the zip of the session.

To start again later: run the same command, or double-click `debug-kit.command` in the
`AndroidDebugKit` folder of your home folder. To remove everything: delete that folder.

## For the team

The simplest command records locally and produces a zip:

```powershell
irm https://github.com/AcartN/android-debug-kit/releases/latest/download/install.ps1 | iex
```

With a [server](server/README.md), give the tester an upload link too (`tokens link` prints it):
they paste it at the end of each recording, and the kit sends the session. The link holds the
tester's token and is not saved: it is asked again on every recording. Tell the tester not to open
it in a browser: it is only for the kit. To also send the logs live, give `-Server` and `-Token`.

With options:

```powershell
& ([scriptblock]::Create((irm https://github.com/AcartN/android-debug-kit/releases/latest/download/install.ps1))) -Apk https://files.example.com/app-debug.apk
```

| Option | Meaning |
|---|---|
| `-Apk` | the app to install: a direct download link, or a file path. A link is downloaded again only when the file changes on the server |
| `-Server` | your [server](server/README.md), to receive every session, logs included live |
| `-Token` | the tester's token on that server |

On a Mac, the command is:

```bash
curl -fsSL https://github.com/AcartN/android-debug-kit/releases/latest/download/install.sh | bash
```

and the options are given after `bash -s --`, with the same meanings:

```bash
curl -fsSL https://github.com/AcartN/android-debug-kit/releases/latest/download/install.sh | bash -s -- --apk https://files.example.com/app-debug.apk --server https://logs.example.com --token <token>
```

The kit reads the package name inside the app file: it skips the install when the same app is
already on the phone, and can replace a version that Android refuses to update (after the tester
confirms, since the app's data is then erased).

Options are saved in `AndroidDebugKit\config.json` (`AndroidDebugKit/config` on a Mac): later runs keep them. To change the app, run
the command again with the new `-Apk`, or let the tester drag the new `.apk` file into the terminal
at step 3: the kit remembers it for the next runs, instead of the link given before. If the link
fails (expired, needs a login), the kit says so at step 3 and the tester can drag a file instead.

The link given to `-Apk` must download the file directly (for example a Nextcloud public share link
with `/download` at the end). Links that need a login, like Slack files or a private cloud, do not work:
send the file itself, and the tester drags it into the terminal at step 3.

### Why a command and not a downloaded script

Windows marks every file downloaded from a browser, a chat or an email, and shows a security warning
when such a script is started. A command pasted in PowerShell downloads the kit itself, so there is
no warning, and the code that runs is the one published here.

### Known limits

- Windows 10 or 11 (curl and winget come with them).
- On computers locked down by an IT department, PowerShell scripts or winget can be blocked.
- macOS: any recent version, on Apple silicon or Intel. Nothing to install beforehand: the kit
  only uses tools that come with macOS (bash, curl, unzip, zip, perl).
- On old Windows 10 installs, if the command fails with "Could not create SSL/TLS secure channel",
  run `[Net.ServicePointManager]::SecurityProtocol = 'Tls12'` first.

## Publishing a version

Push a tag starting with `v` (for example `v1.0.0`): the release workflow publishes `install.ps1`,
`debug-kit.ps1`, `install.sh` and `debug-kit.sh` as release assets, and every kit picks the new version up on its next run.

## License

[MIT](LICENSE)
