#Requires -Version 5.1
# Android debug kit: records the screen and the logs of an Android phone while a bug is reproduced.
# https://github.com/AcartN/android-debug-kit
param(
    [switch]$NoUpdate
)

$KitVersion = '1.3.1'
$Repo = 'AcartN/android-debug-kit'
$PortableScrcpyVersion = '3.1'
$PortableScrcpySha256 = '0c05ea395d95cfe36bee974eeb435a3db87ea5594ff738370d5dc3068a9538ca'
# A debug video, not a demo: small, no sound
$ScrcpyOptions = '--no-audio --video-bit-rate=1M --max-size=1024 --max-fps=15 --window-title=PhoneScreen'
$SessionFiles = @('screen.mkv', 'logcat-before.txt', 'logcat-local.txt', 'scrcpy.log')

$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
$Host.UI.RawUI.WindowTitle = 'Android debug kit'

$KitDir = Split-Path -Parent $PSCommandPath
$SessionsDir = Join-Path $KitDir 'sessions'
$ToolsDir = Join-Path $KitDir 'tools'
$AppDir = Join-Path $KitDir 'app'
$ConfigFile = Join-Path $KitDir 'config.json'
$Curl = Join-Path $env:SystemRoot 'System32\curl.exe'
$script:Adb = $null
$script:OwnAdb = $false

function Write-Step([string]$Title) {
    Write-Host ''
    Write-Host '============================================================'
    Write-Host " $Title"
    Write-Host '============================================================'
}

function Exit-Kit([int]$Code) {
    if ($script:OwnAdb -and $script:Adb) {
        & $script:Adb kill-server 2>&1 | Out-Null
    }
    exit $Code
}

function Stop-WithError([string]$Message) {
    Write-Host ''
    Write-Host " [ERROR] $Message" -ForegroundColor Red
    Write-Host ''
    Write-Host ' A step failed. Take a screenshot of this window and send it to the team.'
    [void](Read-Host 'Press Enter to close this window')
    Exit-Kit 1
}

function Invoke-Download([string]$Url, [string]$Destination) {
    & $Curl --ssl-no-revoke -fL --progress-bar -o $Destination $Url
    return ($LASTEXITCODE -eq 0)
}

function Get-Sha256([string]$Path) {
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLower()
}

# ---------- Update ----------

function Update-Kit {
    Write-Host 'Checking for a new version of the kit...'
    $latest = "$PSCommandPath.new"
    & $Curl --ssl-no-revoke -fsSL -o $latest "https://github.com/$Repo/releases/latest/download/debug-kit.ps1"
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $latest)) {
        Remove-Item -LiteralPath $latest -ErrorAction SilentlyContinue
        Write-Host ' - Could not check for a new version, going on with this one.'
        return
    }
    $parseErrors = $null
    [void][Management.Automation.Language.Parser]::ParseFile($latest, [ref]$null, [ref]$parseErrors)
    if ($parseErrors.Count -gt 0 -or (Get-Sha256 $latest) -eq (Get-Sha256 $PSCommandPath)) {
        Remove-Item -LiteralPath $latest
        return
    }
    Move-Item -LiteralPath $latest -Destination $PSCommandPath -Force
    Write-Host ' - A new version was downloaded, restarting...'
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath -NoUpdate
    exit $LASTEXITCODE
}

# ---------- scrcpy and adb ----------

function Get-ScrcpyMajor([string]$Exe) {
    $output = (& $Exe --version 2>&1 | Out-String)
    if ($output -match 'scrcpy (\d+)\.') {
        return [int]$Matches[1]
    }
    return 0
}

# A real scrcpy install has adb and scrcpy-server next to scrcpy.exe; shims and links have neither
function Find-InstalledScrcpy {
    $candidates = @()
    $roots = @(
        (Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages'),
        (Join-Path $env:ProgramFiles 'WinGet\Packages')
    )
    foreach ($root in $roots) {
        if (Test-Path -LiteralPath $root) {
            foreach ($package in Get-ChildItem -LiteralPath $root -Directory -Filter 'Genymobile.scrcpy_*') {
                $candidates += Get-ChildItem -LiteralPath $package.FullName -Recurse -File -Filter 'scrcpy.exe' | ForEach-Object { $_.FullName }
            }
        }
    }
    $candidates += Get-Command scrcpy.exe -All -ErrorAction SilentlyContinue | ForEach-Object { $_.Source }
    $script:ScrcpyTooOld = $false
    foreach ($exe in $candidates) {
        $dir = Split-Path -Parent $exe
        if (-not (Test-Path -LiteralPath (Join-Path $dir 'adb.exe')) -or -not (Test-Path -LiteralPath (Join-Path $dir 'scrcpy-server'))) {
            continue
        }
        if ((Get-ScrcpyMajor $exe) -ge 2) {
            return $exe
        }
        $script:ScrcpyTooOld = $true
    }
    return $null
}

function Install-ScrcpyWithWinget {
    $marker = Join-Path $ToolsDir 'winget-failed'
    if ((Test-Path -LiteralPath $marker) -and (Get-Item -LiteralPath $marker).LastWriteTime -gt (Get-Date).AddDays(-1)) {
        return
    }
    if (-not (Get-Command winget.exe -ErrorAction SilentlyContinue)) {
        Write-Host ' - scrcpy: winget is not available on this computer, using a portable copy instead.'
        return
    }
    $action = 'install'
    if ($script:ScrcpyTooOld) {
        $action = 'upgrade'
    }
    Write-Host " - scrcpy: $action with winget..."
    & winget.exe $action -e --id Genymobile.scrcpy --source winget --accept-source-agreements --accept-package-agreements
    Write-Host ' - scrcpy: checking the installation. The first start of a new program can take'
    Write-Host '   up to a minute while Windows scans it, please wait...'
    if (-not (Find-InstalledScrcpy)) {
        Set-Content -LiteralPath $marker -Value 'winget failed'
        Write-Host ' - scrcpy: winget could not install it, using a portable copy instead.'
    }
}

function Get-PortableScrcpy {
    $folder = Join-Path $ToolsDir "scrcpy-win64-v$PortableScrcpyVersion"
    $exe = Join-Path $folder 'scrcpy.exe'
    if (Test-Path -LiteralPath (Join-Path $folder '.ready')) {
        return $exe
    }
    Write-Host ' - scrcpy: downloading a portable copy...'
    if (Test-Path -LiteralPath $folder) {
        Remove-Item -LiteralPath $folder -Recurse -Force
    }
    $zip = Join-Path $ToolsDir 'scrcpy.zip'
    $url = "https://github.com/Genymobile/scrcpy/releases/download/v$PortableScrcpyVersion/scrcpy-win64-v$PortableScrcpyVersion.zip"
    if (-not (Invoke-Download $url "$zip.part")) {
        Stop-WithError 'download failed, see the message above. Behind a proxy or a corporate network, try another network.'
    }
    if ((Get-Sha256 "$zip.part") -ne $PortableScrcpySha256) {
        Remove-Item -LiteralPath "$zip.part"
        Stop-WithError 'corrupted download, run the kit again.'
    }
    Move-Item -LiteralPath "$zip.part" -Destination $zip -Force
    Expand-Archive -LiteralPath $zip -DestinationPath $ToolsDir -Force
    Remove-Item -LiteralPath $zip
    Set-Content -LiteralPath (Join-Path $folder '.ready') -Value 'ok'
    return $exe
}

function Invoke-Adb {
    $output = & $script:Adb @args 2>&1 | ForEach-Object { "$_" }
    return $output
}

# ---------- Sessions ----------

# A process of this session: same id, name and start time as recorded, so that a reused id is never touched
function Test-OwnProcess($Entry, [string]$Name) {
    if (-not $Entry -or $Entry.id -le 0) {
        return $false
    }
    $process = Get-Process -Id $Entry.id -ErrorAction SilentlyContinue
    if (-not $process -or "$($process.ProcessName).exe" -ne $Name) {
        return $false
    }
    try {
        return ($process.StartTime.ToFileTimeUtc() -eq [long]$Entry.start)
    } catch {
        return $false
    }
}

function Get-Descendants([int]$ProcessId) {
    $all = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)
    $byId = @{}
    foreach ($process in $all) {
        $byId[[int]$process.ProcessId] = $process
    }
    $found = @{}
    $parents = @($ProcessId)
    while ($parents.Count -gt 0) {
        $next = @()
        foreach ($process in $all) {
            $id = [int]$process.ProcessId
            $parentId = [int]$process.ParentProcessId
            if ($found.ContainsKey($id) -or $parents -notcontains $parentId -or -not $byId.ContainsKey($parentId)) {
                continue
            }
            # Windows keeps the id of an exited parent: a real child was created after its parent
            if ($process.CreationDate -lt $byId[$parentId].CreationDate) {
                continue
            }
            $found[$id] = $process
            $next += $id
        }
        $parents = $next
    }
    return @($found.Values)
}

function Get-ProcessEntry($Process) {
    $start = 0
    try {
        $start = $Process.StartTime.ToFileTimeUtc()
    } catch {
    }
    return [ordered]@{ id = $Process.Id; start = $start }
}

function Stop-Session([string]$Folder) {
    $stateFile = Join-Path $Folder '.recording'
    if (-not (Test-Path -LiteralPath $stateFile)) {
        return
    }
    $state = Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json
    if (Test-OwnProcess $state.live 'cmd.exe') {
        # Stopping adb first lets curl reach the end of the logs and close the upload properly
        Get-Descendants $state.live.id | Where-Object { $_.Name -eq 'adb.exe' } |
            ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
        for ($i = 0; $i -lt 10 -and (Get-Process -Id $state.live.id -ErrorAction SilentlyContinue); $i++) {
            Start-Sleep -Milliseconds 500
        }
        if (Get-Process -Id $state.live.id -ErrorAction SilentlyContinue) {
            & taskkill.exe /pid $state.live.id /t /f 2>&1 | Out-Null
        }
    }
    if (Test-OwnProcess $state.logcat 'adb.exe') {
        Stop-Process -Id $state.logcat.id -Force -ErrorAction SilentlyContinue
    }
    if (Test-OwnProcess $state.scrcpy 'scrcpy.exe') {
        # Closing the window lets scrcpy finish the video file properly
        & taskkill.exe /pid $state.scrcpy.id 2>&1 | Out-Null
        for ($i = 0; $i -lt 20 -and (Get-Process -Id $state.scrcpy.id -ErrorAction SilentlyContinue); $i++) {
            Start-Sleep -Seconds 1
        }
        Stop-Process -Id $state.scrcpy.id -Force -ErrorAction SilentlyContinue
    }
    $log = Join-Path $Folder 'scrcpy.log'
    $parts = @('scrcpy.out', 'scrcpy.err') | ForEach-Object { Join-Path $Folder $_ } | Where-Object { Test-Path -LiteralPath $_ }
    if ($parts) {
        Get-Content -LiteralPath $parts | Set-Content -LiteralPath $log
        Remove-Item -LiteralPath $parts
    }
    Remove-Item -LiteralPath $stateFile
}

function Send-Session([string]$Folder, $Config) {
    $session = Split-Path -Leaf $Folder
    Write-Host " - Sending session $session..."
    $failed = $false
    foreach ($name in $SessionFiles) {
        $file = Join-Path $Folder $name
        if (-not (Test-Path -LiteralPath $file) -or (Get-Item -LiteralPath $file).Length -eq 0) {
            continue
        }
        & $Curl --ssl-no-revoke -fS --progress-bar -o NUL -T $file -H "Authorization: Bearer $($Config.token)" -H "X-Session: $session" "$($Config.server)/upload/$name"
        if ($LASTEXITCODE -ne 0) {
            $failed = $true
        }
    }
    if ($failed) {
        Write-Host '   Some files could not be sent, see the message above.'
        return $false
    }
    Remove-Item -LiteralPath (Join-Path $Folder '.to-send')
    Write-Host '   Sent.'
    return $true
}

function Send-PendingSessions($Config) {
    if (-not $Config.server -or -not $Config.token) {
        return
    }
    foreach ($folder in Get-ChildItem -LiteralPath $SessionsDir -Directory) {
        if ((Test-Path -LiteralPath (Join-Path $folder.FullName '.to-send')) -and -not (Test-Path -LiteralPath (Join-Path $folder.FullName '.recording'))) {
            if (-not (Send-Session $folder.FullName $Config)) {
                Write-Host '   They will be sent on the next run. An error 401 means the upload link is no'
                Write-Host '   longer valid: ask the team for a new one.'
            }
        }
    }
}

# ---------- App ----------

function Get-RemoteStamp([string]$Url) {
    $headers = & $Curl --ssl-no-revoke -fsSIL $Url 2>$null
    if ($LASTEXITCODE -ne 0) {
        return ''
    }
    $last = ($headers -join "`n") -split "`n(?=HTTP/)" | Select-Object -Last 1
    $stamp = ($last -split "`n" | Where-Object { $_ -match '^(etag|last-modified|content-length):' } | Sort-Object) -join ';'
    return $stamp.Trim()
}

# The package name written in the app file (binary AndroidManifest.xml), or '' when it cannot be read
function Get-ApkPackage([string]$Path) {
    try {
        Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
        $zip = [IO.Compression.ZipFile]::OpenRead($Path)
        try {
            $entry = $zip.GetEntry('AndroidManifest.xml')
            if (-not $entry) {
                return ''
            }
            $source = $entry.Open()
            $memory = New-Object IO.MemoryStream
            $source.CopyTo($memory)
            $source.Dispose()
            $data = $memory.ToArray()
        } finally {
            $zip.Dispose()
        }
        $strings = New-Object 'System.Collections.Generic.List[string]'
        $offset = [long][BitConverter]::ToUInt16($data, 2)
        while ($offset + 8 -le $data.Length) {
            $type = [BitConverter]::ToUInt16($data, $offset)
            $headerSize = [BitConverter]::ToUInt16($data, $offset + 2)
            $size = [long][BitConverter]::ToUInt32($data, $offset + 4)
            if ($size -lt 8) {
                break
            }
            if ($type -eq 0x0001) {
                # String pool, in UTF-8 or UTF-16
                $count = [BitConverter]::ToUInt32($data, $offset + 8)
                $utf8 = ([BitConverter]::ToUInt32($data, $offset + 16) -band 0x100) -ne 0
                $start = [long][BitConverter]::ToUInt32($data, $offset + 20)
                for ($i = 0; $i -lt $count; $i++) {
                    $at = $offset + $start + [BitConverter]::ToUInt32($data, $offset + $headerSize + 4 * $i)
                    if ($utf8) {
                        if ($data[$at] -band 0x80) {
                            $at += 2
                        } else {
                            $at += 1
                        }
                        $length = [int]$data[$at]
                        $at += 1
                        if ($length -band 0x80) {
                            $length = (($length -band 0x7F) -shl 8) -bor $data[$at]
                            $at += 1
                        }
                        $strings.Add([Text.Encoding]::UTF8.GetString($data, $at, $length))
                    } else {
                        $length = [int][BitConverter]::ToUInt16($data, $at)
                        $at += 2
                        if ($length -band 0x8000) {
                            $length = (($length -band 0x7FFF) -shl 16) -bor [BitConverter]::ToUInt16($data, $at)
                            $at += 2
                        }
                        $strings.Add([Text.Encoding]::Unicode.GetString($data, $at, 2 * $length))
                    }
                }
            } elseif ($type -eq 0x0102 -and $strings[[int][BitConverter]::ToUInt32($data, $offset + 20)] -eq 'manifest') {
                # The <manifest> element: its "package" attribute
                $attributeStart = [BitConverter]::ToUInt16($data, $offset + 24)
                $attributeSize = [BitConverter]::ToUInt16($data, $offset + 26)
                $attributeCount = [BitConverter]::ToUInt16($data, $offset + 28)
                for ($i = 0; $i -lt $attributeCount; $i++) {
                    $at = $offset + 16 + $attributeStart + $attributeSize * $i
                    if ($strings[[int][BitConverter]::ToUInt32($data, $at + 4)] -eq 'package') {
                        $raw = [BitConverter]::ToUInt32($data, $at + 8)
                        if ($raw -eq [uint32]::MaxValue) {
                            $raw = [BitConverter]::ToUInt32($data, $at + 16)
                        }
                        return $strings[[int]$raw]
                    }
                }
                return ''
            }
            $offset += $size
        }
    } catch {
    }
    return ''
}

# An app to install: its file, and its package name, used to see whether it is already installed
function New-App([string]$Path) {
    return [pscustomobject]@{ path = $Path; package = (Get-ApkPackage $Path) }
}

# Returns the app to install, or $null when there is none (the tester can then drag one in)
function Get-App($Config) {
    if (-not $Config.apk) {
        return $null
    }
    if ($Config.apk -notmatch '^https?://') {
        if (-not (Test-Path -LiteralPath $Config.apk)) {
            Write-Host " - The app file used last time is gone: $($Config.apk)"
            return $null
        }
        Write-Host " - App: $($Config.apk)"
        return New-App $Config.apk
    }
    $apk = Join-Path $AppDir 'app.apk'
    $stampFile = Join-Path $AppDir 'app.source'
    # Downloaded again unless the server says the file has not changed
    $stamp = Get-RemoteStamp $Config.apk
    $source = "$($Config.apk)|$stamp"
    if ($stamp -and (Test-Path -LiteralPath $apk) -and (Test-Path -LiteralPath $stampFile)) {
        if ((Get-Content -LiteralPath $stampFile -Raw).Trim() -eq $source) {
            Write-Host ' - App: already downloaded'
            return New-App $apk
        }
    }
    Write-Host ' - App: downloading...'
    if (-not (Invoke-Download $Config.apk "$apk.part")) {
        Remove-Item -LiteralPath "$apk.part" -ErrorAction SilentlyContinue
        $sameLink = (Test-Path -LiteralPath $stampFile) -and (Get-Content -LiteralPath $stampFile -Raw).Trim().StartsWith("$($Config.apk)|")
        if ($sameLink -and (Test-Path -LiteralPath $apk)) {
            Write-Host ' - App: the download failed, using the copy downloaded before from the same link.'
            return New-App $apk
        }
        Write-Host ' - The app could not be downloaded, see the message above. A 404 error means the link'
        Write-Host '   is no longer valid. Ask the team for the app file, and drag it in below.'
        return $null
    }
    if (-not (Test-ApkFile "$apk.part")) {
        Remove-Item -LiteralPath "$apk.part"
        Write-Host ' - The app link did not give an app file (a login page?). Ask the team for the app'
        Write-Host '   file, and drag it in below.'
        return $null
    }
    Move-Item -LiteralPath "$apk.part" -Destination $apk -Force
    Set-Content -LiteralPath $stampFile -Value $source -Encoding UTF8
    return New-App $apk
}

# A path given by dragging a file into the terminal: quoted when it has spaces, sometimes with a leading "& "
function Read-AppPath([string]$Text) {
    $path = $Text.Trim()
    if ($path.StartsWith('& ')) {
        $path = $path.Substring(2).Trim()
    }
    return $path.Trim('"').Trim("'")
}

function Save-Config($Config) {
    $Config | ConvertTo-Json | Set-Content -LiteralPath $ConfigFile -Encoding UTF8
}

# An app file is a zip file: it starts with "PK"
function Test-ApkFile([string]$Path) {
    $stream = [IO.File]::OpenRead($Path)
    try {
        $bytes = New-Object byte[] 2
        return ($stream.Read($bytes, 0, 2) -eq 2 -and $bytes[0] -eq 0x50 -and $bytes[1] -eq 0x4B)
    } finally {
        $stream.Dispose()
    }
}

function Get-InstalledHash([string]$Package) {
    $path = Invoke-Adb shell pm path $Package | Where-Object { $_ -like 'package:*' } | Select-Object -First 1
    if (-not $path) {
        return ''
    }
    $path = $path.Substring(8).Trim()
    $hash = Invoke-Adb shell sha256sum $path | Select-Object -First 1
    return ("$hash" -split '\s+')[0].ToLower()
}

function Install-App([string]$Apk, [string]$Package) {
    Write-Host ' - Installing the app on the phone. This can take a minute or two, please wait...'
    $output = (Invoke-Adb install -r -d -t $Apk) -join "`n"
    if ($output -match 'INSTALL_FAILED_UPDATE_INCOMPATIBLE|INSTALL_FAILED_VERSION_DOWNGRADE') {
        # The package to replace is the one named by the failure, else the app's own package
        $conflict = $Package
        if ($output -match '(?:Existing package|Package) ([A-Za-z0-9_.]+) signatures do not match') {
            $conflict = $Matches[1]
        }
        if ($conflict) {
            Write-Host " - The installed app ($conflict) cannot be updated by this one: uninstalling it..."
            Invoke-Adb uninstall $conflict | Out-Null
            $output = (Invoke-Adb install -t $Apk) -join "`n"
        }
    }
    if ($output -notmatch '(?m)^Success') {
        Write-Host $output
        Write-Host ''
        Write-Host ' Common causes: not enough storage on the phone, "Install via USB"'
        Write-Host ' disabled (Xiaomi), or the install prompt not accepted on the phone.'
        Write-Host ' "Downgrade detected": the phone has a newer version of the app. Uninstall'
        Write-Host ' it on the phone (its data is erased), then run the kit again.'
        Stop-WithError 'the app could not be installed.'
    }
    Write-Host ' - Installed. Open the app on the phone and set it up if needed.'
}

# ---------- Main ----------

New-Item -ItemType Directory -Force -Path $SessionsDir, $ToolsDir, $AppDir | Out-Null

if (-not $NoUpdate) {
    Update-Kit
}

try {
    $lock = [IO.File]::Open((Join-Path $KitDir '.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
} catch {
    Write-Host ' [ERROR] The debug kit is already running in another window.' -ForegroundColor Red
    [void](Read-Host 'Press Enter to close this window')
    exit 1
}

$Config = [pscustomobject]@{ server = ''; token = ''; apk = '' }
if (Test-Path -LiteralPath $ConfigFile) {
    $saved = Get-Content -LiteralPath $ConfigFile -Raw | ConvertFrom-Json
    foreach ($key in 'server', 'token', 'apk') {
        if ($saved.$key) {
            $Config.$key = [string]$saved.$key
        }
    }
}
$Config.server = $Config.server.TrimEnd('/')

Write-Host "Android debug kit $KitVersion"
Write-Host "Folder: $KitDir"

Write-Step 'Step 1/4: debug environment'
if (-not (Test-Path -LiteralPath $Curl)) {
    Stop-WithError 'curl.exe not found: this version of Windows is too old.'
}
Write-Host ' - scrcpy: looking for it on this computer...'
$scrcpy = Find-InstalledScrcpy
if (-not $scrcpy) {
    Install-ScrcpyWithWinget
    $scrcpy = Find-InstalledScrcpy
}
if ($scrcpy) {
    Write-Host " - scrcpy: $scrcpy"
} else {
    $scrcpy = Get-PortableScrcpy
    Write-Host ' - scrcpy: portable copy'
}
$sdkAdb = Join-Path $env:LOCALAPPDATA 'Android\Sdk\platform-tools\adb.exe'
if (Test-Path -LiteralPath $sdkAdb) {
    $script:Adb = $sdkAdb
    Write-Host ' - adb: Android SDK of this computer'
} else {
    $script:Adb = Join-Path (Split-Path -Parent $scrcpy) 'adb.exe'
    $script:OwnAdb = $true
    Write-Host ' - adb: bundled with scrcpy'
    Write-Host ''
    Write-Host ' Windows may ask whether adb can use the network (Windows Security,'
    Write-Host ' firewall). The kit does not need it: click Cancel.'
    Write-Host ''
}
# scrcpy uses the same adb, so that two adb versions never fight over the phone
$env:ADB = $script:Adb
# Started apart and waited for with WaitForExit: Start-Process -Wait would also wait for the adb server
Write-Host ' - adb: starting...'
(Start-Process -FilePath $script:Adb -ArgumentList 'start-server' -WindowStyle Hidden -PassThru).WaitForExit()

foreach ($folder in Get-ChildItem -LiteralPath $SessionsDir -Directory) {
    Stop-Session $folder.FullName
}

Write-Step 'Step 2/4: phone connection'
Write-Host ' Plug the phone in with USB, with USB debugging enabled.'
$lastState = ''
while ($true) {
    $devices = @(Invoke-Adb devices | Where-Object { $_ -match '^\S+\t\S+' })
    $state = 'none'
    if ($devices.Count -gt 1) {
        $state = 'several'
    } elseif ($devices.Count -eq 1) {
        $state = ($devices[0] -split '\s+')[1]
    }
    if ($state -ne $lastState) {
        switch ($state) {
            'device' { }
            'none' { Write-Host ' - No phone detected. Check the cable (not a charge-only one) and USB debugging.' }
            'unauthorized' { Write-Host ' - Unlock the phone and tap "Allow" on the USB debugging prompt.' }
            'offline' { Write-Host ' - The phone is not responding. Unplug it and plug it back in.' }
            'several' { Write-Host ' - More than one device is connected. Unplug the others.' }
            default { Write-Host " - Phone state: $state. Unlock it, then unplug it and plug it back in." }
        }
    }
    $lastState = $state
    if ($state -eq 'device') {
        break
    }
    Start-Sleep -Seconds 2
}
$model = (Invoke-Adb shell getprop ro.product.model | Select-Object -First 1)
$android = (Invoke-Adb shell getprop ro.build.version.release | Select-Object -First 1)
Write-Host " - Phone connected: $model, Android $android"

Write-Step 'Step 3/4: app to test'
$app = Get-App $Config
Write-Host ''
if ($app) {
    Write-Host ' Press Enter to use this app, or drag another .apk file into this window,'
    Write-Host ' then press Enter.'
} else {
    Write-Host ' To install an app, drag its .apk file into this window, then press Enter.'
    Write-Host ' Press Enter alone to keep the app already on the phone.'
}
while ($true) {
    $given = Read-AppPath (Read-Host 'App file')
    if (-not $given) {
        break
    }
    if ((Test-Path -LiteralPath $given -PathType Leaf) -and $given -like '*.apk') {
        $given = (Resolve-Path -LiteralPath $given).ProviderPath
    }
    if ([IO.Path]::IsPathRooted($given) -and (Test-Path -LiteralPath $given -PathType Leaf) -and $given -like '*.apk' -and (Test-ApkFile $given)) {
        $app = New-App $given
        $Config.apk = $given
        Save-Config $Config
        Write-Host " - App: $given"
        break
    }
    Write-Host " - Not an app file (.apk): $given. Try again, or press Enter alone."
}
if (-not $app) {
    Write-Host ' - No app to install: the app already on the phone is used.'
} else {
    Write-Host ' - Checking the app file...'
    $expected = Get-Sha256 $app.path
    $installed = ''
    if ($app.package) {
        Write-Host ' - Checking the app already on the phone...'
        $installed = Get-InstalledHash $app.package
    }
    if ($installed -and $installed -eq $expected) {
        Write-Host ' - This app is already installed: nothing to do.'
    } else {
        Write-Host ''
        Write-Host ' The app is going to be installed.'
        Write-Host ' WARNING: if the phone has another version of the app that cannot be'
        Write-Host ' updated, it is uninstalled and its data is erased.'
        Write-Host ''
        while ($true) {
            $answer = "$(Read-Host 'Type YES then Enter to install, or NO then Enter to cancel')".Trim()
            if ($answer -eq 'YES') {
                break
            }
            if ($answer -eq 'NO') {
                Write-Host ' Cancelled: nothing was changed.'
                [void](Read-Host 'Press Enter to close this window')
                Exit-Kit 0
            }
            Write-Host ' - Please type the three letters YES (or NO), then press Enter.'
        }
        Install-App $app.path $app.package
        Write-Host ''
        [void](Read-Host 'When the app is ready on the phone, press Enter to go on (step 4)')
    }
}

Write-Step 'Step 4/4: recording the bug'
Send-PendingSessions $Config
Write-Host ' A window will show the phone screen and record it as a video,'
Write-Host ' while the phone logs are recorded.'
Write-Host " Everything is kept on this computer, in $SessionsDir."
$send = $false
if ($Config.server -and $Config.token) {
    Write-Host ''
    $answer = Read-Host "Also send the video and the logs to the team ($(([uri]$Config.server).Host))? (Y/N)"
    $send = ($answer -match '^(y|yes)$')
}
Write-Host ''
Write-Host ' When you press Enter, the recording STARTS: a window opens with the'
Write-Host ' phone screen. Then reproduce the bug on the phone.'
[void](Read-Host 'Press Enter to start recording')

$session = Get-Date -Format 'yyyyMMdd-HHmmss'
$out = Join-Path $SessionsDir $session
New-Item -ItemType Directory -Force -Path $out | Out-Null
if ($send) {
    Set-Content -LiteralPath (Join-Path $out '.to-send') -Value 'send'
}

# The children read an empty input: adb forwards its input to the phone, and would take the Enter typed here
$noInput = Join-Path $out '.no-input'
Set-Content -LiteralPath $noInput -Value $null
Write-Host ' - Saving the phone logs from before the recording...'
$before = Start-Process -FilePath $script:Adb -ArgumentList 'logcat -d -v threadtime' -NoNewWindow -PassThru -RedirectStandardInput $noInput `
    -RedirectStandardOutput (Join-Path $out 'logcat-before.txt') -RedirectStandardError (Join-Path $out 'logcat-before.err')
$before.WaitForExit()
Remove-Item -LiteralPath (Join-Path $out 'logcat-before.err') -ErrorAction SilentlyContinue
Invoke-Adb logcat -c | Out-Null

$state = [ordered]@{ scrcpy = $null; logcat = $null; live = $null }
$screen = Start-Process -FilePath $scrcpy -ArgumentList "$ScrcpyOptions `"--record=$(Join-Path $out 'screen.mkv')`"" -NoNewWindow -PassThru -RedirectStandardInput $noInput `
    -RedirectStandardOutput (Join-Path $out 'scrcpy.out') -RedirectStandardError (Join-Path $out 'scrcpy.err')
$state.scrcpy = Get-ProcessEntry $screen
$logcat = Start-Process -FilePath $script:Adb -ArgumentList 'logcat -v threadtime' -NoNewWindow -PassThru -RedirectStandardInput $noInput `
    -RedirectStandardOutput (Join-Path $out 'logcat-local.txt') -RedirectStandardError (Join-Path $out 'logcat-local.err')
$state.logcat = Get-ProcessEntry $logcat
if ($send) {
    $pipe = "/c `"`"$($script:Adb)`" logcat -v threadtime | `"$Curl`" --ssl-no-revoke -fsS -T - -H `"Authorization: Bearer $($Config.token)`" -H `"X-Session: $session`" `"$($Config.server)/ingest`"`""
    $live = Start-Process -FilePath $env:ComSpec -ArgumentList $pipe -NoNewWindow -PassThru -RedirectStandardInput $noInput `
        -RedirectStandardOutput (Join-Path $out 'live.out') -RedirectStandardError (Join-Path $out 'live.err')
    $state.live = Get-ProcessEntry $live
}
$state | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $out '.recording')

Start-Sleep -Seconds 3
if ($screen.HasExited) {
    Stop-Session $out
    Remove-Item -LiteralPath (Join-Path $out '.to-send') -ErrorAction SilentlyContinue
    Get-Content -LiteralPath (Join-Path $out 'scrcpy.log') -Tail 15 -ErrorAction SilentlyContinue
    Stop-WithError 'the screen window could not start, see the message above.'
}

Write-Host " - RECORDING (session $session)."
if ($send) {
    Write-Host ' - Logs are sent live; the video is sent at the end.'
}
Write-Host ''
Write-Host ' Reproduce the bug on the phone, then come back here.'
[void](Read-Host 'Press Enter to stop recording')

Write-Host ' - Stopping the recording and finishing the video file, please wait...'
Stop-Session $out
Remove-Item -LiteralPath (Join-Path $out 'logcat-local.err'), (Join-Path $out 'live.out'), (Join-Path $out 'live.err'), $noInput -ErrorAction SilentlyContinue
Write-Host ' - Recording stopped.'

$zip = Join-Path $SessionsDir "$session.zip"
$files = $SessionFiles | ForEach-Object { Join-Path $out $_ } | Where-Object { Test-Path -LiteralPath $_ }
if ($files) {
    Write-Host ' - Creating the zip of the session...'
    Compress-Archive -LiteralPath $files -DestinationPath $zip -Force
}
# No server given in the command: the tester can still paste the upload link the team gave
if (-not $send -and -not ($Config.server -and $Config.token)) {
    Write-Host ''
    Write-Host ' To send the video and logs to the team, paste the upload link they gave you,'
    Write-Host ' then press Enter. Press Enter alone to keep them on this computer only.'
    while ($true) {
        $link = "$(Read-Host 'Upload link')".Trim().Trim('"', "'", '<', '>', ' ')
        if (-not $link) {
            break
        }
        # The last "/send/" wins, so that a server behind a path prefix works too
        if ($link -notmatch '^(https?://[^/\s?#]+(?:/[^\s?#]*?)?)/send/([A-Za-z0-9_-]{20,})/?$') {
            Write-Host ' - This is not an upload link (https://.../send/...). Try again, or press Enter alone.'
            continue
        }
        # The link is used for this recording only: it is asked again next time
        $Config.server = $Matches[1]
        $Config.token = $Matches[2]
        Set-Content -LiteralPath (Join-Path $out '.to-send') -Value 'send'
        if (Send-Session $out $Config) {
            break
        }
        Remove-Item -LiteralPath (Join-Path $out '.to-send') -ErrorAction SilentlyContinue
        $Config.server = ''
        $Config.token = ''
        Write-Host ' - This link was refused or the server could not be reached (error above).'
        Write-Host '   Paste another link, or press Enter alone.'
    }
} elseif ($send) {
    Send-PendingSessions $Config
}

Write-Host ''
Write-Host " Done. Video and logs: $out"
if (Test-Path -LiteralPath $zip) {
    Write-Host " Everything in one file, to send to the team if needed: $zip"
    Start-Process -FilePath explorer.exe -ArgumentList "/select,`"$zip`""
}
[void](Read-Host 'Press Enter to close this window')
Exit-Kit 0
