#!/bin/bash
# Android debug kit for macOS: records the screen and the logs of an Android phone while a bug is reproduced.
# https://github.com/AcartN/android-debug-kit
# Written for the bash 3.2 that comes with macOS.

KIT_VERSION='1.4.0'
REPO='AcartN/android-debug-kit'
PORTABLE_SCRCPY_VERSION='5.1'
PORTABLE_SCRCPY_SHA256_ARM64='7b7a3323ab4936bcfee60b4312c58406a8367339f528f5d3a0b871798a8eaa26'
PORTABLE_SCRCPY_SHA256_X86_64='54a6b3184c72d6fb1a0dda7cb1f38cc6c83ea76f1d8d5ff221fe1a6870a2af93'
# A debug video, not a demo: small, no sound
SCRCPY_OPTIONS=(--no-audio --video-bit-rate=1M --max-size=1024 --max-fps=15 --window-title=PhoneScreen)
SESSION_FILES=(screen.mkv logcat-before.txt logcat-local.txt scrcpy.log)

NO_UPDATE=0
if [ "$1" = '--no-update' ]; then
    NO_UPDATE=1
fi

KIT_SCRIPT="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
KIT_DIR="$(dirname "$KIT_SCRIPT")"
SESSIONS_DIR="$KIT_DIR/sessions"
TOOLS_DIR="$KIT_DIR/tools"
APP_DIR="$KIT_DIR/app"
CONFIG_FILE="$KIT_DIR/config"
LOCK_FILE="$KIT_DIR/.lock"
ADB=''
OWN_ADB=0
HAVE_LOCK=0
RECORDING_DIR=''

CONFIG_SERVER=''
CONFIG_TOKEN=''
CONFIG_APK=''

printf '\033]0;Android debug kit\007'

write_step() {
    echo ''
    echo '============================================================'
    echo " $1"
    echo '============================================================'
}

ask() {
    # ask "Prompt" -> the answer in REPLY; end of input counts as an empty answer
    REPLY=''
    read -r -p "$1: " REPLY || true
}

exit_kit() {
    if [ -n "$RECORDING_DIR" ]; then
        stop_session "$RECORDING_DIR"
        RECORDING_DIR=''
    fi
    if [ "$OWN_ADB" = 1 ] && [ -n "$ADB" ]; then
        "$ADB" kill-server >/dev/null 2>&1 </dev/null
    fi
    if [ "$HAVE_LOCK" = 1 ]; then
        rm -f "$LOCK_FILE"
    fi
    exit "$1"
}

on_interrupt() {
    echo ''
    echo ' - Interrupted.'
    exit_kit 130
}
trap on_interrupt INT TERM HUP

stop_with_error() {
    echo ''
    printf ' \033[31m[ERROR] %s\033[0m\n' "$1"
    echo ''
    echo ' A step failed. Take a screenshot of this window and send it to the team.'
    ask 'Press Enter to close this window'
    exit_kit 1
}

download() {
    # download URL DESTINATION
    curl -fL --progress-bar -o "$2" "$1"
}

sha256_of() {
    shasum -a 256 "$1" | awk '{print tolower($1)}'
}

# ---------- Update ----------

update_kit() {
    echo 'Checking for a new version of the kit...'
    local latest="$KIT_SCRIPT.new"
    if ! curl -fsL -o "$latest" "https://github.com/$REPO/releases/latest/download/debug-kit.sh" || [ ! -s "$latest" ]; then
        rm -f "$latest"
        echo ' - Could not check for a new version, going on with this one.'
        return
    fi
    if ! /bin/bash -n "$latest" 2>/dev/null || [ "$(sha256_of "$latest")" = "$(sha256_of "$KIT_SCRIPT")" ]; then
        rm -f "$latest"
        return
    fi
    mv -f "$latest" "$KIT_SCRIPT"
    chmod +x "$KIT_SCRIPT"
    echo ' - A new version was downloaded, restarting...'
    exec /bin/bash "$KIT_SCRIPT" --no-update
}

# ---------- Config ----------

load_config() {
    [ -f "$CONFIG_FILE" ] || return
    local line key value
    while IFS= read -r line || [ -n "$line" ]; do
        key="${line%%=*}"
        value="${line#*=}"
        case "$key" in
            server) CONFIG_SERVER="$value" ;;
            token) CONFIG_TOKEN="$value" ;;
            apk) CONFIG_APK="$value" ;;
        esac
    done <"$CONFIG_FILE"
}

save_config() {
    printf 'server=%s\ntoken=%s\napk=%s\n' "$CONFIG_SERVER" "$CONFIG_TOKEN" "$CONFIG_APK" >"$CONFIG_FILE.part" &&
        mv -f "$CONFIG_FILE.part" "$CONFIG_FILE"
}

# ---------- Lock ----------

take_lock() {
    # shlock is atomic, and takes over a lock left by a process that no longer runs
    if /usr/bin/shlock -f "$LOCK_FILE" -p $$; then
        HAVE_LOCK=1
        return 0
    fi
    # shlock only checks that the id is used: after a restart, another program may have it
    local pid
    pid="$(cat "$LOCK_FILE" 2>/dev/null)"
    if ! ps -o command= -p "$pid" 2>/dev/null | grep -q 'debug-kit\.sh'; then
        rm -f "$LOCK_FILE"
        if /usr/bin/shlock -f "$LOCK_FILE" -p $$; then
            HAVE_LOCK=1
            return 0
        fi
    fi
    return 1
}

# ---------- scrcpy and adb ----------

scrcpy_major() {
    "$1" --version 2>&1 </dev/null | sed -n 's/^scrcpy \([0-9][0-9]*\)\..*/\1/p' | head -n 1
}

find_installed_scrcpy() {
    local exe
    exe="$(command -v scrcpy 2>/dev/null)"
    if [ -n "$exe" ]; then
        local major
        major="$(scrcpy_major "$exe")"
        if [ -n "$major" ] && [ "$major" -ge 2 ]; then
            echo "$exe"
        fi
    fi
}

get_portable_scrcpy() {
    local arch sha
    # uname -m says x86_64 under Rosetta: ask the hardware
    if [ "$(/usr/sbin/sysctl -n hw.optional.arm64 2>/dev/null)" = 1 ]; then
        arch='aarch64'
        sha="$PORTABLE_SCRCPY_SHA256_ARM64"
    else
        arch='x86_64'
        sha="$PORTABLE_SCRCPY_SHA256_X86_64"
    fi
    local name="scrcpy-macos-$arch-v$PORTABLE_SCRCPY_VERSION"
    local folder="$TOOLS_DIR/$name"
    if [ -f "$folder/.ready" ]; then
        PORTABLE_DIR="$folder"
        return
    fi
    echo ' - scrcpy: downloading it (13 MB, only the first time)...' >&2
    rm -rf "$folder"
    local archive="$TOOLS_DIR/scrcpy.tar.gz"
    if ! download "https://github.com/Genymobile/scrcpy/releases/download/v$PORTABLE_SCRCPY_VERSION/$name.tar.gz" "$archive.part"; then
        rm -f "$archive.part"
        stop_with_error 'download failed, see the message above. Behind a proxy or a corporate network, try another network.'
    fi
    if [ "$(sha256_of "$archive.part")" != "$sha" ]; then
        rm -f "$archive.part"
        stop_with_error 'corrupted download, run the kit again.'
    fi
    if ! tar -xzf "$archive.part" -C "$TOOLS_DIR"; then
        rm -f "$archive.part"
        stop_with_error 'the scrcpy archive could not be opened, run the kit again.'
    fi
    rm -f "$archive.part"
    echo ok >"$folder/.ready"
    PORTABLE_DIR="$folder"
}

# ---------- Processes ----------

# "pid|start time", so that a process id reused by another program is never touched
process_entry() {
    echo "$1|$(ps -o lstart= -p "$1" 2>/dev/null)"
}

is_own_process() {
    # is_own_process ENTRY
    local pid="${1%%|*}"
    local start="${1#*|}"
    [ -n "$pid" ] && [ "$pid" -gt 0 ] 2>/dev/null || return 1
    [ -n "$start" ] || return 1
    [ "$(ps -o lstart= -p "$pid" 2>/dev/null)" = "$start" ]
}

wait_for_exit() {
    # wait_for_exit PID TENTHS_OF_SECOND
    local i=0
    while [ "$i" -lt "$2" ] && kill -0 "$1" 2>/dev/null; do
        sleep 0.1
        i=$((i + 1))
    done
}

state_value() {
    sed -n "s/^$2=//p" "$1/.recording" 2>/dev/null | head -n 1
}

stop_session() {
    local folder="$1"
    [ -f "$folder/.recording" ] || return
    local entry pid
    # Stopping adb first lets curl reach the end of the logs and close the upload properly
    entry="$(state_value "$folder" live_adb)"
    if [ -n "$entry" ] && is_own_process "$entry"; then
        kill "${entry%%|*}" 2>/dev/null
    elif [ -z "$entry" ] && [ -s "$folder/.live-adb" ]; then
        # Started too late to be recorded: an adb logcat with that id is this one
        pid="$(cat "$folder/.live-adb")"
        if ps -o command= -p "$pid" 2>/dev/null | grep -q 'adb.* logcat'; then
            kill "$pid" 2>/dev/null
        fi
    fi
    entry="$(state_value "$folder" live_curl)"
    if [ -n "$entry" ] && is_own_process "$entry"; then
        pid="${entry%%|*}"
        wait_for_exit "$pid" 50
        kill "$pid" 2>/dev/null
    fi
    entry="$(state_value "$folder" logcat)"
    if [ -n "$entry" ] && is_own_process "$entry"; then
        kill "${entry%%|*}" 2>/dev/null
    fi
    entry="$(state_value "$folder" scrcpy)"
    if [ -n "$entry" ] && is_own_process "$entry"; then
        # SIGTERM closes the window: scrcpy then finishes the video file properly
        pid="${entry%%|*}"
        kill -TERM "$pid" 2>/dev/null
        wait_for_exit "$pid" 200
        kill -KILL "$pid" 2>/dev/null
    fi
    rm -f "$folder/.recording" "$folder/.live-adb"
}

send_session() {
    # send_session FOLDER: uses CONFIG_SERVER and CONFIG_TOKEN
    local folder="$1"
    local session
    session="$(basename "$folder")"
    echo " - Sending session $session..."
    local failed=0 name file
    for name in "${SESSION_FILES[@]}"; do
        file="$folder/$name"
        [ -s "$file" ] || continue
        if ! curl -fS --progress-bar -o /dev/null -T "$file" -H "Authorization: Bearer $CONFIG_TOKEN" -H "X-Session: $session" "$CONFIG_SERVER/upload/$name" </dev/null; then
            failed=1
        fi
    done
    if [ "$failed" = 1 ]; then
        echo '   Some files could not be sent, see the message above.'
        return 1
    fi
    rm -f "$folder/.to-send"
    echo '   Sent.'
    return 0
}

send_pending_sessions() {
    [ -n "$CONFIG_SERVER" ] && [ -n "$CONFIG_TOKEN" ] || return
    local folder
    for folder in "$SESSIONS_DIR"/*/; do
        folder="${folder%/}"
        [ -d "$folder" ] || continue
        if [ -f "$folder/.to-send" ] && [ ! -f "$folder/.recording" ]; then
            if ! send_session "$folder"; then
                echo '   They will be sent on the next run. An error 401 means the upload link is no'
                echo '   longer valid: ask the team for a new one.'
            fi
        fi
    done
}

# ---------- App ----------

remote_stamp() {
    curl -fsSIL "$1" 2>/dev/null </dev/null | tr -d '\r' | awk '
        /^HTTP\// { n = 0; delete lines; next }
        {
            key = tolower($0)
            if (key ~ /^(etag|last-modified|content-length):/) { lines[++n] = key }
        }
        END {
            # sorted, as on Windows
            for (i = 1; i <= n; i++) for (j = i + 1; j <= n; j++) if (lines[j] < lines[i]) { t = lines[i]; lines[i] = lines[j]; lines[j] = t }
            out = ""
            for (i = 1; i <= n; i++) out = out (i > 1 ? ";" : "") lines[i]
            print out
        }'
}

# The package name written in the app file (binary AndroidManifest.xml), or nothing when it cannot be read
apk_package() {
    unzip -p "$1" AndroidManifest.xml 2>/dev/null | /usr/bin/perl -e '
        binmode STDIN;
        local $/;
        my $d = <STDIN>;
        exit 1 unless defined $d && length($d) >= 8;
        my $len = length $d;
        sub u16 { my $o = shift; return 0 if $o + 2 > $len; return unpack("v", substr($d, $o, 2)); }
        sub u32 { my $o = shift; return 0 if $o + 4 > $len; return unpack("V", substr($d, $o, 4)); }
        my @s;
        my $o = u16(2);
        while ($o + 8 <= $len) {
            my $t = u16($o);
            my $h = u16($o + 2);
            my $z = u32($o + 4);
            last if $z < 8;
            if ($t == 0x0001) {
                # String pool, in UTF-8 or UTF-16
                my $n = u32($o + 8);
                my $utf8 = (u32($o + 16) & 0x100) != 0;
                my $st = u32($o + 20);
                for (my $i = 0; $i < $n; $i++) {
                    my $a = $o + $st + u32($o + $h + 4 * $i);
                    last if $a >= $len;
                    if ($utf8) {
                        $a += (ord(substr($d, $a, 1)) & 0x80) ? 2 : 1;
                        my $l = ord(substr($d, $a, 1));
                        $a += 1;
                        if ($l & 0x80) {
                            $l = (($l & 0x7F) << 8) | ord(substr($d, $a, 1));
                            $a += 1;
                        }
                        push @s, substr($d, $a, $l);
                    } else {
                        my $l = u16($a);
                        $a += 2;
                        if ($l & 0x8000) {
                            $l = (($l & 0x7FFF) << 16) | u16($a);
                            $a += 2;
                        }
                        push @s, join("", map { chr } unpack("v*", substr($d, $a, 2 * $l)));
                    }
                }
            } elsif ($t == 0x0102) {
                my $name = $s[u32($o + 20)];
                if (defined $name && $name eq "manifest") {
                    # The <manifest> element: its "package" attribute
                    my $as = u16($o + 24);
                    my $az = u16($o + 26);
                    my $ac = u16($o + 28);
                    for (my $i = 0; $i < $ac; $i++) {
                        my $a = $o + 16 + $as + $az * $i;
                        my $attr = $s[u32($a + 4)];
                        if (defined $attr && $attr eq "package") {
                            my $r = u32($a + 8);
                            $r = u32($a + 16) if $r == 0xFFFFFFFF;
                            print $s[$r] if defined $s[$r];
                            exit 0;
                        }
                    }
                    exit 1;
                }
            }
            $o += $z;
        }
        exit 1;
    ' 2>/dev/null
}

# An app file is a zip file: it starts with "PK"
is_apk_file() {
    [ -f "$1" ] && [ "$(head -c 2 "$1" 2>/dev/null)" = 'PK' ]
}

# Sets APP_PATH and APP_PACKAGE
use_app() {
    APP_PATH="$1"
    APP_PACKAGE="$(apk_package "$1")"
}

# Sets APP_PATH (empty when there is no app: the tester can then drag one in)
get_app() {
    APP_PATH=''
    APP_PACKAGE=''
    [ -n "$CONFIG_APK" ] || return
    case "$CONFIG_APK" in
        http://* | https://*) ;;
        *)
            if [ ! -f "$CONFIG_APK" ]; then
                echo " - The app file used last time is gone: $CONFIG_APK"
                return
            fi
            echo " - App: $CONFIG_APK"
            use_app "$CONFIG_APK"
            return
            ;;
    esac
    local apk="$APP_DIR/app.apk"
    local stamp_file="$APP_DIR/app.source"
    # Downloaded again unless the server says the file has not changed
    local stamp
    stamp="$(remote_stamp "$CONFIG_APK")"
    local source="$CONFIG_APK|$stamp"
    if [ -n "$stamp" ] && [ -f "$apk" ] && [ -f "$stamp_file" ] && [ "$(cat "$stamp_file")" = "$source" ]; then
        echo ' - App: already downloaded'
        use_app "$apk"
        return
    fi
    echo ' - App: downloading...'
    if ! download "$CONFIG_APK" "$apk.part"; then
        rm -f "$apk.part"
        local saved=''
        [ -f "$stamp_file" ] && saved="$(cat "$stamp_file")"
        if [ "${saved%%|*}" = "$CONFIG_APK" ] && [ -f "$apk" ]; then
            echo ' - App: the download failed, using the copy downloaded before from the same link.'
            use_app "$apk"
            return
        fi
        echo ' - The app could not be downloaded, see the message above. A 404 error means the link'
        echo '   is no longer valid. Ask the team for the app file, and drag it in below.'
        return
    fi
    if ! is_apk_file "$apk.part"; then
        rm -f "$apk.part"
        echo ' - The app link did not give an app file (a login page?). Ask the team for the app'
        echo '   file, and drag it in below.'
        return
    fi
    mv -f "$apk.part" "$apk"
    printf '%s\n' "$source" >"$stamp_file"
    use_app "$apk"
}

# A path given by dragging a file into the terminal: Terminal escapes spaces with "\",
# other terminals put quotes around it, and a space is often added at the end
read_app_path() {
    local path="$1"
    path="$(printf '%s' "$path" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    case "$path" in
        \"*\") path="${path#\"}"; path="${path%\"}" ;;
        \'*\') path="${path#\'}"; path="${path%\'}" ;;
        *) path="$(printf '%s' "$path" | sed -e 's/\\\(.\)/\1/g')" ;;
    esac
    case "$path" in
        '~/'*) path="$HOME/${path#\~/}" ;;
    esac
    printf '%s' "$path"
}

installed_hash() {
    local path
    path="$("$ADB" shell pm path "$1" 2>/dev/null </dev/null | tr -d '\r' | grep '^package:' | head -n 1)"
    [ -n "$path" ] || return
    path="${path#package:}"
    "$ADB" shell sha256sum "$path" 2>/dev/null </dev/null | tr -d '\r' | head -n 1 | awk '{print tolower($1)}'
}

install_app() {
    local apk="$1" package="$2"
    echo ' - Installing the app on the phone. This can take a minute or two, please wait...'
    local output
    output="$("$ADB" install -r -d -t "$apk" 2>&1 </dev/null | tr -d '\r')"
    if printf '%s\n' "$output" | grep -qE 'INSTALL_FAILED_UPDATE_INCOMPATIBLE|INSTALL_FAILED_VERSION_DOWNGRADE'; then
        # The package to replace is the one named by the failure, else the app's own package
        local conflict="$package"
        local named
        named="$(printf '%s\n' "$output" | sed -n -E 's/.*(Existing package|Package) ([A-Za-z0-9_.]+) signatures do not match.*/\2/p' | head -n 1)"
        if [ -n "$named" ]; then
            conflict="$named"
        fi
        if [ -n "$conflict" ]; then
            echo " - The installed app ($conflict) cannot be updated by this one: uninstalling it..."
            "$ADB" uninstall "$conflict" >/dev/null 2>&1 </dev/null
            output="$("$ADB" install -t "$apk" 2>&1 </dev/null | tr -d '\r')"
        fi
    fi
    if ! printf '%s\n' "$output" | grep -q '^Success'; then
        printf '%s\n' "$output"
        echo ''
        echo ' Common causes: not enough storage on the phone, "Install via USB"'
        echo ' disabled (Xiaomi), or the install prompt not accepted on the phone.'
        echo ' "Downgrade detected": the phone has a newer version of the app. Uninstall'
        echo ' it on the phone (its data is erased), then run the kit again.'
        stop_with_error 'the app could not be installed.'
    fi
    echo ' - Installed. Open the app on the phone and set it up if needed.'
}

# ---------- Main ----------

mkdir -p "$SESSIONS_DIR" "$TOOLS_DIR" "$APP_DIR"

if [ "$NO_UPDATE" != 1 ]; then
    update_kit
fi

if ! take_lock; then
    printf ' \033[31m[ERROR] The debug kit is already running in another window.\033[0m\n'
    ask 'Press Enter to close this window'
    exit 1
fi

load_config
CONFIG_SERVER="${CONFIG_SERVER%/}"

echo "Android debug kit $KIT_VERSION"
echo "Folder: $KIT_DIR"

write_step 'Step 1/4: debug environment'
for tool in curl unzip zip shasum /usr/bin/perl; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        stop_with_error "$tool not found on this Mac."
    fi
done
echo ' - scrcpy: looking for it on this computer...'
SCRCPY="$(find_installed_scrcpy)"
SDK_ADB="$HOME/Library/Android/sdk/platform-tools/adb"
if [ -x "$SDK_ADB" ]; then
    ADB="$SDK_ADB"
    ADB_ORIGIN='Android SDK of this computer'
elif command -v adb >/dev/null 2>&1; then
    ADB="$(command -v adb)"
    ADB_ORIGIN="$ADB"
fi
if [ -z "$SCRCPY" ] || [ -z "$ADB" ]; then
    PORTABLE_DIR=''
    get_portable_scrcpy
    if [ -z "$SCRCPY" ]; then
        SCRCPY="$PORTABLE_DIR/scrcpy"
    fi
    if [ -z "$ADB" ]; then
        ADB="$PORTABLE_DIR/adb"
        ADB_ORIGIN='bundled with scrcpy'
        OWN_ADB=1
    fi
fi
echo " - scrcpy: $SCRCPY"
echo " - adb: $ADB_ORIGIN"
if [ "$OWN_ADB" = 1 ]; then
    echo ''
    echo ' macOS may ask whether adb can accept incoming network connections.'
    echo ' The kit does not need it: click Deny.'
    echo ''
fi
# scrcpy uses the same adb, so that two adb versions never fight over the phone
export ADB
echo ' - adb: starting...'
"$ADB" start-server >/dev/null 2>&1 </dev/null

for folder in "$SESSIONS_DIR"/*/; do
    [ -d "$folder" ] && stop_session "${folder%/}"
done

write_step 'Step 2/4: phone connection'
echo ' Plug the phone in with USB, with USB debugging enabled.'
last_state=''
while true; do
    states="$("$ADB" devices 2>/dev/null </dev/null | tr -d '\r' | awk 'NR > 1 && NF >= 2 { print $2 }')"
    count="$(printf '%s' "$states" | grep -c .)"
    if [ "$count" -gt 1 ]; then
        state='several'
    elif [ "$count" -eq 1 ]; then
        state="$states"
    else
        state='none'
    fi
    if [ "$state" != "$last_state" ]; then
        case "$state" in
            device) ;;
            none) echo ' - No phone detected. Check the cable (not a charge-only one) and USB debugging.' ;;
            unauthorized) echo ' - Unlock the phone and tap "Allow" on the USB debugging prompt.' ;;
            offline) echo ' - The phone is not responding. Unplug it and plug it back in.' ;;
            several) echo ' - More than one device is connected. Unplug the others.' ;;
            *) echo " - Phone state: $state. Unlock it, then unplug it and plug it back in." ;;
        esac
    fi
    last_state="$state"
    if [ "$state" = 'device' ]; then
        break
    fi
    sleep 2
done
model="$("$ADB" shell getprop ro.product.model 2>/dev/null </dev/null | tr -d '\r' | head -n 1)"
android="$("$ADB" shell getprop ro.build.version.release 2>/dev/null </dev/null | tr -d '\r' | head -n 1)"
echo " - Phone connected: $model, Android $android"

write_step 'Step 3/4: app to test'
get_app
echo ''
if [ -n "$APP_PATH" ]; then
    echo ' Press Enter to use this app, or drag another .apk file into this window,'
    echo ' then press Enter.'
else
    echo ' To install an app, drag its .apk file into this window, then press Enter.'
    echo ' Press Enter alone to keep the app already on the phone.'
fi
while true; do
    ask 'App file'
    given="$(read_app_path "$REPLY")"
    if [ -z "$given" ]; then
        break
    fi
    if [ -f "$given" ]; then
        given="$(cd "$(dirname "$given")" && pwd)/$(basename "$given")"
    fi
    case "$(printf '%s' "$given" | tr '[:upper:]' '[:lower:]')" in
        *.apk)
            if is_apk_file "$given"; then
                use_app "$given"
                CONFIG_APK="$given"
                save_config
                echo " - App: $given"
                break
            fi
            ;;
    esac
    echo " - Not an app file (.apk): $given. Try again, or press Enter alone."
done
if [ -z "$APP_PATH" ]; then
    echo ' - No app to install: the app already on the phone is used.'
else
    echo ' - Checking the app file...'
    expected="$(sha256_of "$APP_PATH")"
    installed=''
    if [ -n "$APP_PACKAGE" ]; then
        echo ' - Checking the app already on the phone...'
        installed="$(installed_hash "$APP_PACKAGE")"
    fi
    if [ -n "$installed" ] && [ "$installed" = "$expected" ]; then
        echo ' - This app is already installed: nothing to do.'
    else
        echo ''
        echo ' The app is going to be installed.'
        echo ' WARNING: if the phone has another version of the app that cannot be'
        echo ' updated, it is uninstalled and its data is erased.'
        echo ''
        while true; do
            ask 'Type YES then Enter to install, or NO then Enter to cancel'
            answer="$(printf '%s' "$REPLY" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' | tr '[:lower:]' '[:upper:]')"
            if [ "$answer" = 'YES' ]; then
                break
            fi
            if [ "$answer" = 'NO' ]; then
                echo ' Cancelled: nothing was changed.'
                ask 'Press Enter to close this window'
                exit_kit 0
            fi
            echo ' - Please type the three letters YES (or NO), then press Enter.'
        done
        install_app "$APP_PATH" "$APP_PACKAGE"
        echo ''
        ask 'When the app is ready on the phone, press Enter to go on (step 4)'
    fi
fi

write_step 'Step 4/4: recording the bug'
send_pending_sessions
echo ' A window will show the phone screen and record it as a video,'
echo ' while the phone logs are recorded.'
echo " Everything is kept on this computer, in $SESSIONS_DIR."
send=0
if [ -n "$CONFIG_SERVER" ] && [ -n "$CONFIG_TOKEN" ]; then
    host="$(printf '%s' "$CONFIG_SERVER" | sed -E 's#^[a-zA-Z]+://##; s#[/:].*##')"
    echo ''
    ask "Also send the video and the logs to the team ($host)? (Y/N)"
    case "$(printf '%s' "$REPLY" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')" in
        y | yes) send=1 ;;
    esac
fi
echo ''
echo ' When you press Enter, the recording STARTS: a window opens with the'
echo ' phone screen. Then reproduce the bug on the phone.'
ask 'Press Enter to start recording'

session="$(date +%Y%m%d-%H%M%S)"
out="$SESSIONS_DIR/$session"
mkdir -p "$out"
if [ "$send" = 1 ]; then
    echo send >"$out/.to-send"
fi

# The children read an empty input: adb forwards its input to the phone, and would take the Enter typed here
echo ' - Saving the phone logs from before the recording...'
"$ADB" logcat -d -v threadtime >"$out/logcat-before.txt" 2>/dev/null </dev/null
"$ADB" logcat -c >/dev/null 2>&1 </dev/null

: >"$out/.recording"
RECORDING_DIR="$out"
# disown: stopping them later must not print "Terminated" or "Killed"
"$SCRCPY" "${SCRCPY_OPTIONS[@]}" "--record=$out/screen.mkv" >"$out/scrcpy.log" 2>&1 </dev/null &
screen_pid=$!
disown "$screen_pid"
echo "scrcpy=$(process_entry "$screen_pid")" >>"$out/.recording"
"$ADB" logcat -v threadtime >"$out/logcat-local.txt" 2>/dev/null </dev/null &
logcat_pid=$!
disown "$logcat_pid"
echo "logcat=$(process_entry "$logcat_pid")" >>"$out/.recording"
if [ "$send" = 1 ]; then
    # The group's errors are hidden: stopping its adb would print "Terminated"
    { "$ADB" logcat -v threadtime </dev/null & echo $! >"$out/.live-adb"; wait; } 2>/dev/null |
        curl -fsS -T - -H "Authorization: Bearer $CONFIG_TOKEN" -H "X-Session: $session" "$CONFIG_SERVER/ingest" >/dev/null 2>&1 &
    live_curl=$!
    disown "$live_curl"
    i=0
    while [ "$i" -lt 50 ] && [ ! -s "$out/.live-adb" ]; do
        sleep 0.1
        i=$((i + 1))
    done
    echo "live_curl=$(process_entry "$live_curl")" >>"$out/.recording"
    if [ -s "$out/.live-adb" ]; then
        echo "live_adb=$(process_entry "$(cat "$out/.live-adb")")" >>"$out/.recording"
    fi
fi

sleep 3
if ! kill -0 "$screen_pid" 2>/dev/null; then
    stop_session "$out"
    RECORDING_DIR=''
    rm -f "$out/.to-send"
    tail -n 15 "$out/scrcpy.log" 2>/dev/null
    stop_with_error 'the screen window could not start, see the message above.'
fi

echo " - RECORDING (session $session)."
if [ "$send" = 1 ]; then
    echo ' - Logs are sent live; the video is sent at the end.'
fi
echo ''
echo ' Reproduce the bug on the phone, then come back here.'
ask 'Press Enter to stop recording'

echo ' - Stopping the recording and finishing the video file, please wait...'
stop_session "$out"
RECORDING_DIR=''
echo ' - Recording stopped.'

zip_file="$SESSIONS_DIR/$session.zip"
files=()
for name in "${SESSION_FILES[@]}"; do
    [ -f "$out/$name" ] && files+=("$name")
done
if [ "${#files[@]}" -gt 0 ]; then
    echo ' - Creating the zip of the session...'
    rm -f "$zip_file"
    (cd "$out" && zip -q "$zip_file" "${files[@]}")
fi
# No server given in the command: the tester can still paste the upload link the team gave
if [ "$send" != 1 ] && { [ -z "$CONFIG_SERVER" ] || [ -z "$CONFIG_TOKEN" ]; }; then
    echo ''
    echo ' To send the video and logs to the team, paste the upload link they gave you,'
    echo ' then press Enter. Press Enter alone to keep them on this computer only.'
    # The last "/send/" wins, so that a server behind a path prefix works too
    link_pattern='^(https?://[^/[:space:]?#]+(/[^[:space:]?#]*)?)/send/([A-Za-z0-9_-]{20,})/?$'
    while true; do
        ask 'Upload link'
        link="$(printf '%s' "$REPLY" | sed -e "s/^[[:space:]\"'<>]*//" -e "s/[[:space:]\"'<>]*\$//")"
        if [ -z "$link" ]; then
            break
        fi
        if ! [[ "$link" =~ $link_pattern ]]; then
            echo ' - This is not an upload link (https://.../send/...). Try again, or press Enter alone.'
            continue
        fi
        # The link is used for this recording only: it is asked again next time
        CONFIG_SERVER="${BASH_REMATCH[1]}"
        CONFIG_TOKEN="${BASH_REMATCH[3]}"
        echo send >"$out/.to-send"
        if send_session "$out"; then
            break
        fi
        rm -f "$out/.to-send"
        CONFIG_SERVER=''
        CONFIG_TOKEN=''
        echo ' - This link was refused or the server could not be reached (error above).'
        echo '   Paste another link, or press Enter alone.'
    done
elif [ "$send" = 1 ]; then
    send_pending_sessions
fi

echo ''
echo " Done. Video and logs: $out"
if [ -f "$zip_file" ]; then
    echo " Everything in one file, to send to the team if needed: $zip_file"
    open -R "$zip_file" 2>/dev/null
fi
ask 'Press Enter to close this window'
exit_kit 0
