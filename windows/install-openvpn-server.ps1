<#
.SYNOPSIS
    Installs and configures an OpenVPN server on this Windows machine (routed mode, UDP 1194).

.DESCRIPTION
    Staged by Hermes in github.com/hydropump5/hermes-staging.

    What this script does:
      1. Installs OpenVPN (community edition) with winget if it is not already installed.
      2. Builds a private CA plus server and client certificates using the OpenSSL binary
         bundled with OpenVPN (no Easy-RSA shell needed; everything is non-interactive).
      3. Writes an inline-cert server config to C:\ProgramData\hermes-openvpn\server\server.ovpn,
         copies it into OpenVPN's config-auto folder and starts the OpenVPN service.
      4. Writes a ready client profile with inline certs/keys to
         C:\ProgramData\hermes-openvpn\clients\<ClientName>.ovpn.
      5. Opens UDP 1194 inbound in Windows Firewall.

    What it does NOT do:
      - It does not forward the port on your router. On OPNsense add a port forward:
        WAN UDP 1194 -> this PC's LAN address, UDP 1194.
      - VPN clients get the VPN subnet (10.8.0.0/24) and can reach services on THIS PC
        (SSH, RDP, SMB, ...) at 10.8.0.1. Reaching the rest of the home LAN from a VPN
        client needs a static route on the router (10.8.0.0/24 via this PC) and IP
        forwarding (-EnableIpForwarding). For a whole-LAN VPN, terminating the VPN on
        OPNsense is simpler and safer than on a Windows desktop.

    The generated client .ovpn contains a private key. It stays under C:\ProgramData
    on this PC and must not be committed to a repository or pasted into chat.

.PARAMETER ClientName
    Name of the client certificate/profile to create. Default: drew.

.PARAMETER RemoteHost
    Address written into the client profile (LAN IP, public IP, or DDNS name).
    Defaults to this PC's current LAN IPv4 address.

.PARAMETER LanRoute
    LAN network pushed to clients as 'network mask' (default '192.168.0.0 255.255.255.0').
    Pass '' to push no LAN route.

.PARAMETER EnableIpForwarding
    Also enable IP forwarding on this PC (HKLM IPEnableRouter=1, requires a reboot).
    Only useful together with a static route on the router.

.PARAMETER Force
    Regenerate PKI and configs even if they already exist.

.EXAMPLE
    iwr -useb https://raw.githubusercontent.com/hydropump5/hermes-staging/main/windows/install-openvpn-server.ps1 -OutFile "$env:TEMP\install-openvpn-server.ps1"
    powershell -NoProfile -ExecutionPolicy Bypass -File "$env:TEMP\install-openvpn-server.ps1"
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [int]$Port = 1194,
    [ValidateSet('udp', 'tcp')]
    [string]$Proto = 'udp',
    [string]$ClientName = 'drew',
    [string]$WorkDir = 'C:\ProgramData\hermes-openvpn',
    [string]$VpnSubnet = '10.8.0.0',
    [string]$VpnMask = '255.255.255.0',
    [string]$RemoteHost = '',
    [string]$LanRoute = '192.168.0.0 255.255.255.0',
    [switch]$EnableIpForwarding,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'

function Write-Step([string]$Message) { Write-Host "==> $Message" -ForegroundColor Cyan }
function Write-Ok([string]$Message)   { Write-Host "    [ok] $Message" -ForegroundColor Green }
function Write-Note([string]$Message) { Write-Host "    $Message" }
function Write-Warn([string]$Message) { Write-Host "    [warn] $Message" -ForegroundColor Yellow }

function Test-IsAdministrator {
    $identity  = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object System.Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
}

# Run a native exe without letting stderr output abort the script under PS 5.1.
function Invoke-Native {
    param([string]$FilePath, [string[]]$Arguments)
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = & $FilePath @Arguments 2>&1
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previous
    }
    return [pscustomobject]@{ ExitCode = $code; Output = (($output | Out-String).Trim()) }
}

if ($env:OS -ne 'Windows_NT') { throw 'This script is for Windows only.' }

# ---- Ensure elevation -------------------------------------------------------
if (-not (Test-IsAdministrator)) {
    if (-not $PSCommandPath) {
        throw 'Run this script from an elevated PowerShell window (Run as Administrator).'
    }
    Write-Host 'Not elevated. Requesting elevation - accept the UAC prompt...'
    $shell = (Get-Process -Id $PID).Path
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $PSCommandPath))
    if ($ClientName -ne 'drew')  { $argList += @('-ClientName', ('"{0}"' -f $ClientName)) }
    if ($RemoteHost)             { $argList += @('-RemoteHost', ('"{0}"' -f $RemoteHost)) }
    if ($Force)                  { $argList += '-Force' }
    if ($EnableIpForwarding)     { $argList += '-EnableIpForwarding' }
    Start-Process -FilePath $shell -ArgumentList $argList -Verb RunAs
    exit 0
}

try {
    Write-Step ("Target: {0}" -f $env:COMPUTERNAME)

    # ---- 1. Install OpenVPN ------------------------------------------------
    Write-Step 'OpenVPN installation'
    $openvpnDir = Join-Path $env:ProgramFiles 'OpenVPN'
    $openvpnExe = Join-Path $openvpnDir 'bin\openvpn.exe'
    $opensslExe = Join-Path $openvpnDir 'bin\openssl.exe'
    if (-not (Test-Path -LiteralPath $openvpnExe)) {
        $winget = Get-Command winget -ErrorAction SilentlyContinue
        if (-not $winget) { throw 'winget is not available. Install OpenVPN (community edition) from openvpn.net, then re-run this script.' }
        Write-Note 'Installing OpenVPNTechnologies.OpenVPN with winget (silent)...'
        $res = Invoke-Native -FilePath $winget.Source -Arguments @(
            'install', '--id', 'OpenVPNTechnologies.OpenVPN', '--exact', '--silent',
            '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity'
        )
        Write-Note ("winget exit code: {0}" -f $res.ExitCode)
    } else {
        Write-Note 'OpenVPN is already installed.'
    }
    if (-not (Test-Path -LiteralPath $openvpnExe))   { throw ("openvpn.exe not found at {0} after install." -f $openvpnExe) }
    if (-not (Test-Path -LiteralPath $opensslExe))   { throw ("openssl.exe not found at {0}. Re-run the OpenVPN installer with 'OpenSSL Utilities' enabled." -f $opensslExe) }
    Write-Ok ("openvpn.exe: {0}" -f $openvpnExe)

    # ---- 2. PKI ------------------------------------------------------------
    Write-Step 'Certificates (OpenSSL, non-interactive)'
    $pkiDir = Join-Path $WorkDir 'pki'
    $serverDir = Join-Path $WorkDir 'server'
    $clientsDir = Join-Path $WorkDir 'clients'
    New-Item -ItemType Directory -Force -Path $pkiDir, $serverDir, $clientsDir | Out-Null

    $caCrt = Join-Path $pkiDir 'ca.crt'
    if ($Force -or -not (Test-Path -LiteralPath (Join-Path $pkiDir 'server.crt'))) {
        $serverExt = Join-Path $pkiDir 'server.ext'
        $clientExt = Join-Path $pkiDir 'client.ext'
        Set-Content -LiteralPath $serverExt -Encoding ASCII -Value @(
            'basicConstraints = CA:FALSE',
            'keyUsage = digitalSignature, keyEncipherment',
            'extendedKeyUsage = serverAuth'
        )
        Set-Content -LiteralPath $clientExt -Encoding ASCII -Value @(
            'basicConstraints = CA:FALSE',
            'keyUsage = digitalSignature, keyEncipherment',
            'extendedKeyUsage = clientAuth'
        )

        Push-Location -LiteralPath $pkiDir
        try {
            if ($Force -or -not (Test-Path -LiteralPath $caCrt)) {
                $r = Invoke-Native $opensslExe @('req', '-x509', '-new', '-newkey', 'rsa:3072', '-nodes', '-keyout', 'ca.key', '-out', 'ca.crt', '-days', '3650', '-sha256', '-subj', '/CN=Hermes-OpenVPN-CA', '-addext', 'basicConstraints=critical,CA:TRUE', '-addext', 'keyUsage=critical,keyCertSign,cRLSign')
                if ($r.ExitCode -ne 0) { throw ("openssl ca generation failed: {0}" -f $r.Output) }
            }
            $r = Invoke-Native $opensslExe @('req', '-new', '-newkey', 'rsa:3072', '-nodes', '-keyout', 'server.key', '-out', 'server.csr', '-sha256', '-subj', '/CN=server')
            if ($r.ExitCode -ne 0) { throw ("openssl server key/CSR failed: {0}" -f $r.Output) }
            $r = Invoke-Native $opensslExe @('x509', '-req', '-in', 'server.csr', '-CA', 'ca.crt', '-CAkey', 'ca.key', '-CAcreateserial', '-out', 'server.crt', '-days', '3650', '-sha256', '-extfile', 'server.ext')
            if ($r.ExitCode -ne 0) { throw ("openssl server signing failed: {0}" -f $r.Output) }

            $clientKey = Join-Path $pkiDir ("{0}.key" -f $ClientName)
            if ($Force -or -not (Test-Path -LiteralPath $clientKey)) {
                $r = Invoke-Native $opensslExe @('req', '-new', '-newkey', 'rsa:3072', '-nodes', '-keyout', ("{0}.key" -f $ClientName), '-out', ("{0}.csr" -f $ClientName), '-sha256', '-subj', ("/CN={0}" -f $ClientName))
                if ($r.ExitCode -ne 0) { throw ("openssl client key/CSR failed: {0}" -f $r.Output) }
                $r = Invoke-Native $opensslExe @('x509', '-req', '-in', ("{0}.csr" -f $ClientName), '-CA', 'ca.crt', '-CAkey', 'ca.key', '-CAcreateserial', '-out', ("{0}.crt" -f $ClientName), '-days', '3650', '-sha256', '-extfile', 'client.ext')
                if ($r.ExitCode -ne 0) { throw ("openssl client signing failed: {0}" -f $r.Output) }
            }
        } finally {
            Pop-Location
        }
        Write-Ok ("PKI written to {0}" -f $pkiDir)
    } else {
        Write-Note ("PKI already present in {0} (use -Force to regenerate)." -f $pkiDir)
    }

    # ---- 3. Server config --------------------------------------------------
    Write-Step 'Server configuration'
    $readText = { param($p) (Get-Content -LiteralPath $p -Raw).Trim() }
    $caText     = & $readText (Join-Path $pkiDir 'ca.crt')
    $serverCrt  = & $readText (Join-Path $pkiDir 'server.crt')
    $serverKey  = & $readText (Join-Path $pkiDir 'server.key')
    $clientCrt  = & $readText (Join-Path $pkiDir ("{0}.crt" -f $ClientName))
    $clientKey  = & $readText (Join-Path $pkiDir ("{0}.key" -f $ClientName))

    $serverLines = @(
        '# Hermes OpenVPN server - generated {0}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm')
        ("port {0}" -f $Port)
        ("proto {0}" -f $Proto)
        'dev tun'
        'topology subnet'
        ("server {0} {1}" -f $VpnSubnet, $VpnMask)
        'ifconfig-pool-persist ipp.txt'
    )
    if ($LanRoute) { $serverLines += ('push "route {0}"' -f $LanRoute) }
    $serverLines += @(
        'push "dhcp-option DNS 192.168.0.1"'
        'keepalive 10 120'
        'data-ciphers AES-256-GCM:AES-128-GCM:CHACHA20-POLY1305'
        'tls-server'
        'tls-version-min 1.2'
        'remote-cert-tls client'
        'dh none'
        'persist-key'
        'persist-tun'
        'status status.log'
        'log-append openvpn.log'
        'verb 3'
    )
    $serverOvpn = ($serverLines -join "`r`n") + "`r`n<ca>`r`n" + $caText + "`r`n</ca>`r`n<cert>`r`n" + $serverCrt + "`r`n</cert>`r`n<key>`r`n" + $serverKey + "`r`n</key>`r`n"
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $serverOvpnPath = Join-Path $serverDir 'server.ovpn'
    [System.IO.File]::WriteAllText($serverOvpnPath, $serverOvpn, $utf8NoBom)
    Write-Ok ("Server profile: {0}" -f $serverOvpnPath)

    $configAuto = Join-Path $openvpnDir 'config-auto'
    New-Item -ItemType Directory -Force -Path $configAuto | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $configAuto 'hermes-server.ovpn'), $serverOvpn, $utf8NoBom)
    Write-Ok ("Copied to {0}\hermes-server.ovpn for the OpenVPN service." -f $configAuto)

    # ---- 4. Client profile -------------------------------------------------
    Write-Step 'Client profile'
    if (-not $RemoteHost) {
        $ipInfo = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' } |
            Select-Object -First 1
        if ($ipInfo) { $RemoteHost = $ipInfo.IPAddress } else { $RemoteHost = 'CHANGE-ME' }
    }
    $clientLines = @(
        ('# Hermes OpenVPN client - generated {0}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm'))
        'client'
        'dev tun'
        ("proto {0}" -f $Proto)
        ("remote {0} {1}" -f $RemoteHost, $Port)
        'resolv-retry infinite'
        'nobind'
        'persist-key'
        'persist-tun'
        'remote-cert-tls server'
        'data-ciphers AES-256-GCM:AES-128-GCM:CHACHA20-POLY1305'
        'verb 3'
    )
    $clientOvpn = ($clientLines -join "`r`n") + "`r`n<ca>`r`n" + $caText + "`r`n</ca>`r`n<cert>`r`n" + $clientCrt + "`r`n</cert>`r`n<key>`r`n" + $clientKey + "`r`n</key>`r`n"
    $clientOvpnPath = Join-Path $clientsDir ("{0}.ovpn" -f $ClientName)
    [System.IO.File]::WriteAllText($clientOvpnPath, $clientOvpn, $utf8NoBom)
    Write-Ok ("Client profile: {0} (contains a private key - keep it private)" -f $clientOvpnPath)
    Write-Note ("remote is set to {0}:{1}. Edit the 'remote' line for outside access (public IP or DDNS name)." -f $RemoteHost, $Port)

    # ---- 5. Service --------------------------------------------------------
    Write-Step 'OpenVPN service'
    $svc = $null
    foreach ($name in @('OpenVPNService', 'OpenVPNServiceInteractive')) {
        $svc = Get-Service -Name $name -ErrorAction SilentlyContinue
        if ($svc) { break }
    }
    if ($svc) {
        try {
            Set-Service -Name $svc.Name -StartupType Automatic
            if ($svc.Status -ne 'Running') { Start-Service -Name $svc.Name; Start-Sleep -Seconds 3 }
            $svc = Get-Service -Name $svc.Name
            Write-Ok ("{0}: {1}, Automatic" -f $svc.Name, $svc.Status)
            if ($svc.Status -ne 'Running') { Write-Warn ("{0} is {1}; check {0} logs." -f $svc.Name, $svc.Status) }
        } catch {
            Write-Warn ("Could not start the OpenVPN service: {0}" -f $_.Exception.Message)
        }
    } else {
        Write-Warn 'OpenVPN service not found. Re-run the OpenVPN installer with the OpenVPN Service component, or run the config with OpenVPN GUI.'
    }

    # ---- 6. Firewall -------------------------------------------------------
    Write-Step ("Windows Firewall ({0}/{1} inbound)" -f $Proto.ToUpper(), $Port)
    $ruleName = 'HermesOpenVPN-In'
    if (Get-NetFirewallRule -Name $ruleName -ErrorAction SilentlyContinue) { Remove-NetFirewallRule -Name $ruleName }
    New-NetFirewallRule -Name $ruleName -DisplayName ('OpenVPN Server ({0} {1})' -f $Proto.ToUpper(), $Port) `
        -Enabled True -Direction Inbound -Action Allow -Protocol $Proto -LocalPort $Port -Profile Any | Out-Null
    Write-Ok ("Rule '{0}' allows {1} {2} from any address." -f $ruleName, $Proto.ToUpper(), $Port)

    # ---- 7. Optional IP forwarding ----------------------------------------
    if ($EnableIpForwarding) {
        Write-Step 'IP forwarding'
        $tcpip = 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters'
        Set-ItemProperty -Path $tcpip -Name 'IPEnableRouter' -Value 1 -Type DWord
        Write-Ok 'IPEnableRouter set to 1 (takes effect after a reboot). Add a static route on the router for the VPN subnet to this PC.'
    }

    # ---- 8. Summary --------------------------------------------------------
    Write-Host ''
    Write-Host '================ SUMMARY ================' -ForegroundColor Cyan
    Write-Host ("Machine        : {0}" -f $env:COMPUTERNAME)
    Write-Host ("Listen         : {0}/{1}" -f $Proto.ToUpper(), $Port)
    Write-Host ("VPN subnet     : {0} {1} (server is {2}1)" -f $VpnSubnet, $VpnMask, ($VpnSubnet -replace '\.0$', '.'))
    Write-Host ("Server profile : {0}" -f $serverOvpnPath)
    Write-Host ("Client profile : {0}" -f $clientOvpnPath)
    Write-Host ''
    Write-Host 'Still manual, by design:'
    Write-Host ("  1. OPNsense port forward: WAN {0}/{1} -> this PC's LAN IP {0}" -f $Port, $Proto.ToUpper())
    Write-Host "  2. For outside use, change the client 'remote' line to your public IP or DDNS name."
    Write-Host "  3. Whole-LAN access from VPN clients also needs IP forwarding plus a router static route."
    Write-Host '=========================================' -ForegroundColor Cyan
} catch {
    Write-Host ''
    Write-Host ("FAILED: {0}" -f $_.Exception.Message) -ForegroundColor Red
    exit 1
}
