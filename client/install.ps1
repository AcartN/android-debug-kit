# Android debug kit installer: puts the kit in the AndroidDebugKit folder of the user profile, then starts it.
# https://github.com/AcartN/android-debug-kit
#
#   irm https://github.com/AcartN/android-debug-kit/releases/latest/download/install.ps1 | iex
#   & ([scriptblock]::Create((irm https://github.com/AcartN/android-debug-kit/releases/latest/download/install.ps1))) -Server https://logs.example.com -Token <token> -Apk <link or path> -Package <package name>
#
# The options are saved: running the command again without them keeps the previous ones.
param(
    [string]$Server,
    [string]$Token,
    [string]$Apk,
    [string]$Package
)

& {
    param($Options)
    $ProgressPreference = 'SilentlyContinue'
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

    $kit = Join-Path $HOME 'AndroidDebugKit'
    New-Item -ItemType Directory -Force -Path $kit | Out-Null
    $kitScript = Join-Path $kit 'debug-kit.ps1'
    Write-Host 'Downloading the Android debug kit...'
    try {
        Invoke-WebRequest -UseBasicParsing -Uri 'https://github.com/AcartN/android-debug-kit/releases/latest/download/debug-kit.ps1' -OutFile "$kitScript.part"
        Move-Item -LiteralPath "$kitScript.part" -Destination $kitScript -Force
    } catch {
        Write-Host "[ERROR] download failed: $($_.Exception.Message)" -ForegroundColor Red
        if (-not (Test-Path -LiteralPath $kitScript)) {
            return
        }
        Write-Host 'Using the version already on this computer.'
    }

    $configFile = Join-Path $kit 'config.json'
    $config = [ordered]@{ server = ''; token = ''; apk = ''; package = '' }
    if (Test-Path -LiteralPath $configFile) {
        $saved = Get-Content -LiteralPath $configFile -Raw | ConvertFrom-Json
        foreach ($key in @($config.Keys)) {
            if ($saved.$key) {
                $config[$key] = [string]$saved.$key
            }
        }
    }
    # A file path is saved in full: later runs start from the kit folder
    if ($Options.apk -and $Options.apk -notmatch '^https?://') {
        $resolved = Resolve-Path -LiteralPath $Options.apk -ErrorAction SilentlyContinue
        if (-not $resolved) {
            Write-Host "[ERROR] app file not found: $($Options.apk)" -ForegroundColor Red
            return
        }
        $Options.apk = $resolved.ProviderPath
    }
    foreach ($key in @($config.Keys)) {
        if ($Options[$key]) {
            $config[$key] = $Options[$key]
        }
    }
    $config | ConvertTo-Json | Set-Content -LiteralPath $configFile -Encoding UTF8

    $launcher = "@echo off`r`npowershell.exe -NoProfile -ExecutionPolicy Bypass -File `"%~dp0debug-kit.ps1`"`r`n"
    [IO.File]::WriteAllText((Join-Path $kit 'debug-kit.cmd'), $launcher)

    Write-Host "Kit folder: $kit (double-click debug-kit.cmd there to start it again)"
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $kitScript -NoUpdate
} @{ server = $Server; token = $Token; apk = $Apk; package = $Package }
