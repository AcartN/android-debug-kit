#!/bin/bash
# Android debug kit installer for macOS: puts the kit in the AndroidDebugKit folder of the home folder, then starts it.
# https://github.com/AcartN/android-debug-kit
#
#   curl -fsSL https://github.com/AcartN/android-debug-kit/releases/latest/download/install.sh | bash
#   curl -fsSL https://github.com/AcartN/android-debug-kit/releases/latest/download/install.sh | bash -s -- --server https://logs.example.com --token <token> --apk <link or path>
#
# The options are saved: running the command again without them keeps the previous ones.

main() {
    local server='' token='' apk=''
    while [ $# -gt 0 ]; do
        case "$1" in
            --server | -Server)
                [ $# -ge 2 ] || { echo "[ERROR] missing value for $1"; return 1; }
                server="$2"
                shift 2
                ;;
            --token | -Token)
                [ $# -ge 2 ] || { echo "[ERROR] missing value for $1"; return 1; }
                token="$2"
                shift 2
                ;;
            --apk | -Apk)
                [ $# -ge 2 ] || { echo "[ERROR] missing value for $1"; return 1; }
                apk="$2"
                shift 2
                ;;
            *) echo "[ERROR] unknown option: $1"; return 1 ;;
        esac
    done

    local kit="$HOME/AndroidDebugKit"
    mkdir -p "$kit" || return 1
    local script="$kit/debug-kit.sh"
    echo 'Downloading the Android debug kit...'
    if curl -fsSL -o "$script.part" 'https://github.com/AcartN/android-debug-kit/releases/latest/download/debug-kit.sh' && /bin/bash -n "$script.part"; then
        mv -f "$script.part" "$script"
        chmod +x "$script"
    else
        rm -f "$script.part"
        echo '[ERROR] download failed.'
        if [ ! -f "$script" ]; then
            return 1
        fi
        echo 'Using the version already on this computer.'
    fi

    local config="$kit/config"
    local saved_server='' saved_token='' saved_apk='' line key value
    if [ -f "$config" ]; then
        while IFS= read -r line || [ -n "$line" ]; do
            key="${line%%=*}"
            value="${line#*=}"
            case "$key" in
                server) saved_server="$value" ;;
                token) saved_token="$value" ;;
                apk) saved_apk="$value" ;;
            esac
        done <"$config"
    fi
    # A file path is saved in full: later runs start from the kit folder
    if [ -n "$apk" ]; then
        case "$apk" in
            http://* | https://*) ;;
            *)
                if [ ! -f "$apk" ]; then
                    echo "[ERROR] app file not found: $apk"
                    return 1
                fi
                apk="$(cd "$(dirname "$apk")" && pwd)/$(basename "$apk")"
                ;;
        esac
    fi
    [ -n "$server" ] && saved_server="$server"
    [ -n "$token" ] && saved_token="$token"
    [ -n "$apk" ] && saved_apk="$apk"
    printf 'server=%s\ntoken=%s\napk=%s\n' "$saved_server" "$saved_token" "$saved_apk" >"$config"

    local launcher="$kit/debug-kit.command"
    printf '#!/bin/bash\nexec /bin/bash "$(dirname "$0")/debug-kit.sh"\n' >"$launcher"
    chmod +x "$launcher"

    echo "Kit folder: $kit (double-click debug-kit.command there to start it again)"
    # The command was piped into bash: the kit reads the keyboard, not the pipe
    if [ -t 0 ]; then
        exec /bin/bash "$script" --no-update
    elif (: </dev/tty) 2>/dev/null; then
        exec /bin/bash "$script" --no-update </dev/tty
    else
        echo "Start the kit with: $launcher"
    fi
}

# Everything is in a function: bash runs it only once the whole script has arrived
main "$@"
