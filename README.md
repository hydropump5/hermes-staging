# hermes-staging

Staging repo for scripts Hermes hands Drew to download and run on his other machines.
Goal: bootstrap remote access and diagnostics with one copy-paste instead of manual setup.

Public repository so the download-and-run one-liners work without a token.
**It contains no secrets** - only scripts and Hermes' SSH *public* key. Never commit private
keys, generated `.ovpn` client profiles, passwords or tokens.

## Target machine

The Windows PC these scripts were first written for is **DREW-DESKTOP**, NIC MAC
`10:ff:e0:bc:53:e9`, reserved in OPNsense at **`192.168.0.251`** (static range
`192.168.0.149`-`192.168.0.254`, outside the DHCP pool that ends at `.148`).
Update this note and the `.251` examples below if the IP ever changes.

**Status (verified 2026-12-25):** SSH key login works from the Hermes server (`hermes@192.168.0.251`,
SSH config alias `basement-pc`; host key `SHA256:KOH3b3ArZz/tVvJMQJZuA8HlMSvVSh+3x0pIaXluXZY`).

- sshd is the Win32-OpenSSH 10.4 MSI build at `C:\Program Files\OpenSSH\sshd.exe` (the optional
  `OpenSSH.Server` feature stayed `InstallPending`, so it is not used).
- Keys are read from `C:\ProgramData\ssh\keys\hermes\authorized_keys` via the global
  `AuthorizedKeysFile __PROGRAMDATA__/ssh/keys/%u/authorized_keys .ssh/authorized_keys` line,
  because Win32-OpenSSH 10.x ignores a pre-staged `C:\Users\hermes\.ssh\authorized_keys` for an
  account with no Windows profile (issue #2499; see fix section below).
- After the first SSH login the profile is `C:\Users\hermes.DREW-DESKTOP` (the old pre-staged
  `C:\Users\hermes\.ssh` folder is now unused but harmless).
- OpenVPN is not needed: LAN SSH from the Hermes server is all that is required, and
  outside access is handled by Tailscale when wanted. Remove the OpenVPN server that was
  installed on 2026-12-25 with `windows/remove-openvpn.ps1` (see "Windows: remove OpenVPN").

## Copy-paste quick runs

Paste one line at a time into an elevated PowerShell window on the Windows PC.

Downloads use the jsDelivr mirror (`cdn.jsdelivr.net/gh/hydropump5/hermes-staging@main/...`)
because `raw.githubusercontent.com` can keep serving the previous version of a just-pushed
file for several minutes (adding `?v=2` to a raw URL does not bypass that). If a fresh fix
seems to be missing, wait a minute and re-run the one-liner, or confirm the file content
first, e.g. `Select-String -Path "$env:TEMP\bootstrap-ssh-access.ps1" -Pattern "Hermes SSH account"`.

**Diagnostics (read-only - run this when SSH or OpenVPN misbehaves, then paste the output):**

```powershell
iwr -useb https://cdn.jsdelivr.net/gh/hydropump5/hermes-staging@main/windows/diagnostics.ps1 -OutFile "$env:TEMP\diagnostics.ps1"; powershell -NoProfile -ExecutionPolicy Bypass -File "$env:TEMP\diagnostics.ps1"
```

**SSH access for Hermes:**

```powershell
iwr -useb https://cdn.jsdelivr.net/gh/hydropump5/hermes-staging@main/windows/bootstrap-ssh-access.ps1 -OutFile "$env:TEMP\bootstrap-ssh-access.ps1"; powershell -NoProfile -ExecutionPolicy Bypass -File "$env:TEMP\bootstrap-ssh-access.ps1"
```

**OpenSSH Server fallback (only if the SSH script fails with "sshd service is not present"):**

```powershell
iwr -useb https://cdn.jsdelivr.net/gh/hydropump5/hermes-staging@main/windows/install-openssh-from-msi.ps1 -OutFile "$env:TEMP\install-openssh-from-msi.ps1"; powershell -NoProfile -ExecutionPolicy Bypass -File "$env:TEMP\install-openssh-from-msi.ps1"
```

**Remove OpenVPN (cleanup - not needed for LAN SSH):**

```powershell
iwr -useb https://cdn.jsdelivr.net/gh/hydropump5/hermes-staging@main/windows/remove-openvpn.ps1 -OutFile "$env:TEMP\remove-openvpn.ps1"; powershell -NoProfile -ExecutionPolicy Bypass -File "$env:TEMP\remove-openvpn.ps1"
```

**Linux hosts (as root):**

```bash
curl -fsSL https://cdn.jsdelivr.net/gh/hydropump5/hermes-staging@main/linux/bootstrap-ssh-access.sh | sudo bash
```

## Contents

| Path | Platform | Purpose |
| --- | --- | --- |
| `windows/bootstrap-ssh-access.ps1` | Windows 10/11 | Install OpenSSH Server, create the `hermes` local user, install the Hermes public key, open TCP 22 to the Hermes server only |
| `windows/install-openssh-from-msi.ps1` | Windows 10/11 | Fallback: install OpenSSH Server from Microsoft's Win32-OpenSSH MSI when the `OpenSSH.Server` optional feature is stuck in `InstallPending` |
| `windows/fix-ssh-key-location.ps1` | Windows 10/11 | Fix key auth for a local account with no Windows profile yet (Win32-OpenSSH issue #2499): key under `C:\ProgramData\ssh\keys\<user>\authorized_keys` + global `AuthorizedKeysFile` |
| `windows/defender-allow-flagged-file.ps1` | Windows 10/11 | Add a Windows Defender exclusion for the file(s) Defender flagged in Downloads (or `-Path` / `-Folder`) |
| `windows/remove-openvpn.ps1` | Windows 10/11 | Uninstall OpenVPN, remove leftovers (services, folders, startup entry, firewall rule, Hermes work dir) |
| `windows/install-openvpn-server.ps1` | Windows 10/11 | Deprecated: OpenVPN server setup (not needed for LAN SSH; superseded by `remove-openvpn.ps1`) |
| `windows/diagnostics.ps1` | Windows 10/11 | Read-only report: OS, adapters, sshd config/service, firewall rules, accounts, OpenVPN state |
| `linux/bootstrap-ssh-access.sh` | Linux | Same SSH bootstrap for Linux (openssh-server, user, key, sshd drop-in, ufw/firewalld) |
| `keys/hermes-remote.pub` | - | Hermes' public key (the same key the scripts embed) |

## Windows: SSH access for Hermes (recommended first)

Open an elevated PowerShell window (Run as Administrator). The scripts also re-launch
themselves elevated if started from a normal window.

```powershell
iwr -useb https://cdn.jsdelivr.net/gh/hydropump5/hermes-staging@main/windows/bootstrap-ssh-access.ps1 -OutFile "$env:TEMP\bootstrap-ssh-access.ps1"
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:TEMP\bootstrap-ssh-access.ps1"
```

What it does (idempotent - safe to re-run):

1. Installs the `OpenSSH.Server` capability if missing, sets `sshd` to Automatic and starts it.
2. Checks `sshd_config`: re-enables `PubkeyAuthentication` if it was set to `no` (with backup) and
   warns if an `AllowUsers` line would block the account. Leaves `PasswordAuthentication` as is.
3. Creates a non-administrator local user `hermes` with a random password that is discarded
   immediately, so login is key-only.
4. Adds the Hermes public key to `C:\Users\hermes\.ssh\authorized_keys` and restricts ACLs to
   SYSTEM, Administrators and `hermes`.
5. Sets the `OpenSSH-Server-In-TCP` firewall rule to allow TCP 22 from `192.168.0.225` only.

Parameters:

| Parameter | Default | Meaning |
| --- | --- | --- |
| `-HermesUser` | `hermes` | local account to create |
| `-AllowFrom` | `192.168.0.225` | one or more source addresses/subnets allowed to reach TCP 22 |
| `-AllowAllSources` | off | allow TCP 22 from anywhere |
| `-PublicKey` / `-PublicKeyPath` | built-in Hermes key | key to authorize |

Verify from the Hermes server after it runs:

```bash
ssh -i ~/.ssh/hermes-remote-windows hermes@192.168.0.251 hostname
```

Keep password login enabled until that succeeds.

## Windows: remove OpenVPN (cleanup)

The OpenVPN server installed on DREW-DESKTOP is not needed for SSH access: the Hermes
server is on the same LAN and reaches `hermes@192.168.0.251` directly. Run this in an
elevated PowerShell window (it also re-launches itself elevated for the UAC prompt) to
remove OpenVPN and its leftovers:

```powershell
iwr -useb https://cdn.jsdelivr.net/gh/hydropump5/hermes-staging@main/windows/remove-openvpn.ps1 -OutFile "$env:TEMP\remove-openvpn.ps1"
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:TEMP\remove-openvpn.ps1"
```

What it does (idempotent - safe to re-run):

1. Stops the OpenVPN GUI and service processes.
2. Uninstalls the OpenVPN community package via winget (falls back to `msiexec /x`).
3. Removes leftover `OpenVPNService*` services and the `HermesOpenVPN-In` firewall rule.
4. Deletes `C:\Program Files\OpenVPN`, `C:\ProgramData\OpenVPN` and
   `C:\ProgramData\hermes-openvpn` (CA, certs, client `.ovpn` profiles) - pass
   `-KeepWorkDir` to keep the Hermes work directory.
5. Removes any OpenVPN GUI startup entry (Run key / Startup folder).
6. Prints a summary; a reboot clears a lingering `TAP-Windows Adapter V9` if one remains.

It does not touch OpenSSH, sshd, the `hermes` account or the SSH firewall rule.

## Windows: OpenVPN server (deprecated)

Not needed for LAN-based SSH access; prefer Tailscale for outside access. Kept only for
reference - use `windows/remove-openvpn.ps1` to clean up an existing install.

```powershell
iwr -useb https://cdn.jsdelivr.net/gh/hydropump5/hermes-staging@main/windows/install-openvpn-server.ps1 -OutFile "$env:TEMP\install-openvpn-server.ps1"
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:TEMP\install-openvpn-server.ps1"
```

Installs OpenVPN (winget `OpenVPNTechnologies.OpenVPN`) if needed, generates a CA plus server and
`drew` client certificates with OpenVPN's bundled `openssl.exe`, writes an inline-certificate
server profile to `C:\ProgramData\hermes-openvpn\server\server.ovpn`, copies it to
`C:\Program Files\OpenVPN\config-auto\hermes-server.ovpn`, starts the OpenVPN service and opens
UDP 1194 in Windows Firewall. The client profile lands at
`C:\ProgramData\hermes-openvpn\clients\drew.ovpn` and contains a private key - keep it private.

Still manual by design:

- OPNsense port forward: `WAN UDP 1194 -> 192.168.0.251 UDP 1194`.
- For outside use, edit the `remote` line in the client profile to your public IP or DDNS name.
- The VPN gives clients access to this PC (`10.8.0.1`). Whole-LAN access from VPN clients also
  needs `-EnableIpForwarding` plus a static route for `10.8.0.0/24` on the router; running the
  VPN on OPNsense is simpler for that.

## Windows: diagnostics

```powershell
iwr -useb https://cdn.jsdelivr.net/gh/hydropump5/hermes-staging@main/windows/diagnostics.ps1 -OutFile "$env:TEMP\diagnostics.ps1"
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:TEMP\diagnostics.ps1"
```

Read-only. Paste the output if SSH or OpenVPN misbehaves.

### Troubleshooting: the SSH script stops at "sshd service is not present"

Windows can report the OpenSSH Server capability as installed while `sshd.exe` or the `sshd`
service never appears (pending or broken feature install). Check these three facts in an
elevated PowerShell window:

```powershell
Get-WindowsCapability -Online -Name 'OpenSSH.Server*' | Select-Object Name, State
Test-Path "$env:WINDIR\System32\OpenSSH\sshd.exe"
Get-Service sshd -ErrorAction SilentlyContinue
```

- Capability `NotPresent` -> run `Add-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0`
  and paste what it prints. `RestartNeeded : True` means reboot; an error code such as
  `0x800f0954` means Windows cannot fetch the feature from Windows Update / Features on Demand.
- Capability `InstallPending` -> the feature is staged and waiting for Windows to finish
  servicing at a full boot. Use Start > Power > **Restart** (not Shut down, which Fast Startup
  turns into a hybrid hibernate), then re-check. If it stays `InstallPending` after a
  restart, install the standalone Microsoft MSI instead (next block) - it does not depend on
  the optional-feature pipeline.
- Still stuck? Use the Win32-OpenSSH MSI fallback, then re-run the SSH bootstrap one-liner:
  ```powershell
  iwr -useb https://cdn.jsdelivr.net/gh/hydropump5/hermes-staging@main/windows/install-openssh-from-msi.ps1 -OutFile "$env:TEMP\install-openssh-from-msi.ps1"; powershell -NoProfile -ExecutionPolicy Bypass -File "$env:TEMP\install-openssh-from-msi.ps1"
  ```
  It downloads the latest `OpenSSH-Win64-v*.msi` from PowerShell/Win32-OpenSSH, installs it
  silently, registers the `sshd` service if the MSI does not, and starts it. Remove the stuck
  capability later with `Remove-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0`
  when convenient.
- Capability `Installed` but `sshd.exe` = `False` -> the install is broken: remove and re-add
  "OpenSSH Server" in Settings > System > Optional features, or run
  `Remove-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0` then the
  `Add-WindowsCapability` line again.
- `sshd.exe` = `True` but no service -> reboot, then re-run the SSH bootstrap one-liner.
- A "reboot pending" flag on its own does not prove OpenSSH needs the reboot - the OpenVPN TAP
  driver install sets the same flag.

After any fix, re-run the SSH bootstrap one-liner (it is idempotent).

### Troubleshooting: SSH port open but key rejected ("Permission denied (publickey)")

If the Hermes server reaches TCP 22 and offers the key, but sshd answers
`Permission denied (publickey,password,keyboard-interactive)`, run the diagnostics script
(elevated). It now collects: sshd.exe paths, every sshd_config it finds, the hermes profile,
`.ssh` folder and `authorized_keys` with `icacls`, SSH host key fingerprints, and the last 12
`OpenSSH/Operational` events. Paste the whole output back to Hermes.

```powershell
iwr -useb https://cdn.jsdelivr.net/gh/hydropump5/hermes-staging@main/windows/diagnostics.ps1 -OutFile "$env:TEMP\diagnostics.ps1"; powershell -NoProfile -ExecutionPolicy Bypass -File "$env:TEMP\diagnostics.ps1"
```

### Temporary sshd debug logging (when the log only says "Connection closed ... [preauth]")

**Step 1 - turn on DEBUG3 (elevated PowerShell).** It restores the original from the `.bak.hermes`
backup if present, backs it up again, inserts `LogLevel DEBUG3` *before* the first `Match` block
(appending it at the end of the file puts it inside `Match Group administrators`, where it does
not apply to `hermes` - that is why the first attempt produced no debug output), restarts sshd,
and prints which config file it used. Then tell Hermes to retry the connection.

```powershell
$cfg = @("$env:ProgramData\ssh\sshd_config", "$env:ProgramFiles\OpenSSH\sshd_config") | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
if (Test-Path -LiteralPath "$cfg.bak.hermes") { Copy-Item -LiteralPath "$cfg.bak.hermes" -Destination $cfg -Force }
Copy-Item -LiteralPath $cfg -Destination "$cfg.bak.hermes" -Force
$lines = @(Get-Content -LiteralPath $cfg)
$out = New-Object System.Collections.Generic.List[string]
$inserted = $false
foreach ($line in $lines) {
  if (-not $inserted -and $line -match '^\s*Match\b') { $out.Add('LogLevel DEBUG3'); $inserted = $true }
  if ($line -notmatch '^\s*LogLevel\b') { $out.Add($line) }
}
if (-not $inserted) { $out.Add('LogLevel DEBUG3') }
Set-Content -LiteralPath $cfg -Value $out -Encoding ASCII
Restart-Service sshd
"debug logging on: $cfg"
(Select-String -LiteralPath $cfg -Pattern '^\s*LogLevel|^\s*Match').Line
```

**Step 2 - after Hermes retries, read the log and turn DEBUG3 back off.** Paste the log lines.

```powershell
Get-WinEvent -LogName OpenSSH/Operational -MaxEvents 40 | Where-Object { $_.TimeCreated -gt (Get-Date).AddMinutes(-15) } | Format-List TimeCreated, Id, Message
$cfg = @("$env:ProgramData\ssh\sshd_config", "$env:ProgramFiles\OpenSSH\sshd_config") | Where-Object { Test-Path -LiteralPath ($_ + '.bak.hermes') } | Select-Object -First 1
Copy-Item -LiteralPath "$cfg.bak.hermes" -Destination $cfg -Force
Restart-Service sshd
"debug logging off"
```

### Send the debug report to Hermes without copy/paste

If you cannot copy text from the PC to the chat device, POST the report to the temporary
listener Hermes runs on the server (`http://192.168.0.225:8790/upload`). It only exists while
Hermes has it running for this troubleshooting session. Run in elevated PowerShell, then tell
Hermes it was sent:

```powershell
$parts = @()
$parts += "== service: " + (Get-CimInstance Win32_Service -Filter "Name='sshd'").PathName
foreach ($cfg in @("$env:ProgramData\ssh\sshd_config", "$env:ProgramFiles\OpenSSH\sshd_config", "$env:SystemRoot\System32\OpenSSH\sshd_config")) {
  if (Test-Path -LiteralPath $cfg) {
    $parts += "== config: $cfg"
    $parts += @(Get-Content -LiteralPath $cfg -ErrorAction SilentlyContinue | Where-Object { $_ -match '^\s*(Port|PubkeyAuthentication|PasswordAuthentication|AuthorizedKeysFile|AllowUsers|AllowGroups|StrictModes|Match|Group|LogLevel)\b' -and $_ -notmatch '^\s*#' } | ForEach-Object { "  " + $_.Trim() })
  }
}
$parts += "== host keys:"
$parts += @(Get-ChildItem -LiteralPath "$env:ProgramFiles\OpenSSH", "$env:ProgramData\ssh" -Filter 'ssh_host_*_key.pub' -ErrorAction SilentlyContinue | ForEach-Object { & ssh-keygen.exe -lf $_.FullName 2>&1 })
$parts += "== icacls authorized_keys:"
$parts += @(icacls.exe "C:\Users\hermes\.ssh\authorized_keys" 2>&1 | Out-String -Width 300)
$parts += "== icacls .ssh dir:"
$parts += @(icacls.exe "C:\Users\hermes\.ssh" 2>&1 | Out-String -Width 300)
$parts += "== events:"
$parts += @(Get-WinEvent -LogName OpenSSH/Operational -MaxEvents 120 -ErrorAction SilentlyContinue | Where-Object { $_.TimeCreated -gt (Get-Date).AddMinutes(-20) } | ForEach-Object { "{0:yyyy-MM-dd HH:mm:ss} [{1}] {2}" -f $_.TimeCreated, $_.Id, ($_.Message -replace '\s+', ' ') })
$body = ($parts -join "`n")
Invoke-RestMethod -Uri "http://192.168.0.225:8790/upload" -Method Post -Body ([Text.Encoding]::UTF8.GetBytes($body)) -ContentType "text/plain; charset=utf-8" -TimeoutSec 30
"sent to Hermes: $($body.Length) chars"
```

### Fix: key file exists but sshd rejects the key for a brand-new account (Win32-OpenSSH issue #2499)

If the OpenSSH log shows `Failed publickey for hermes ... ssh2: ED25519 SHA256:bNiq...` and the
authorized_keys file + ACLs look correct, the cause can be that the local account has never
logged in, so it has no Windows profile (no ProfileList entry / NTUSER.DAT). Win32-OpenSSH 10.x
then never reads the pre-staged `C:\Users\hermes\.ssh\authorized_keys`; DEBUG3 shows no
"trying public key file" line at all. Tracked as PowerShell/Win32-OpenSSH issue #2499.

Run this script (elevated) to apply the issue's workaround: it puts the key in
`C:\ProgramData\ssh\keys\hermes\authorized_keys` with locked-down ACLs, restores sshd_config
from the `.bak.hermes` backup (removing the temporary DEBUG3) and sets the global line
`AuthorizedKeysFile __PROGRAMDATA__/ssh/keys/%u/authorized_keys .ssh/authorized_keys`, then
restarts sshd. Then tell Hermes.

```powershell
iwr -useb https://cdn.jsdelivr.net/gh/hydropump5/hermes-staging@main/windows/fix-ssh-key-location.ps1 -OutFile "$env:TEMP\fix-ssh-key-location.ps1"; powershell -NoProfile -ExecutionPolicy Bypass -File "$env:TEMP\fix-ssh-key-location.ps1"
```

### Windows Defender exclusion for a flagged file in Downloads

**Windows Defender exclusion (flagged app in Downloads):**

```powershell
iwr -useb https://cdn.jsdelivr.net/gh/hydropump5/hermes-staging@main/windows/defender-allow-flagged-file.ps1 -OutFile "$env:TEMP\defender-allow-flagged-file.ps1"; powershell -NoProfile -ExecutionPolicy Bypass -File "$env:TEMP\defender-allow-flagged-file.ps1"
```

Run that in PowerShell (it re-launches itself elevated for the UAC prompt). It reads the last 10
Windows Defender detections, lists them, and adds a per-file exclusion for the existing resources
under a `\\Downloads\\` folder. Nothing wider is excluded. To exclude a specific file or a build
output folder instead, append parameters:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:TEMP\defender-allow-flagged-file.ps1" -Path "C:\Users\drewm\Downloads\<file>.exe"
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:TEMP\defender-allow-flagged-file.ps1" -Folder "C:\Users\drewm\Documents\pi-desktop\src-tauri\target\release"
```

An exclusion does not restore a file Defender already quarantined: use Windows Security > Virus &
threat protection > Protection history > select the item > Allow on device, or rebuild /
re-download the file now that the exclusion exists. Do not exclude the whole Downloads folder.

### PoE 2 build files (staged) - copy into your BuildPlanner folder

The in-game Build Planner `.build` files for these Mobalytics guides are staged on DREW-DESKTOP at
`C:\Users\hermes.DREW-DESKTOP\poe2-build-files\`:

- ED Contagion Lich (deadrabbit): ACT 1, ACT 2, ACT 3, ACT 4 - Endgame.
- Cyclone / Charged Slash Master at Arms Duelist (Lolcohol): Lvl 1-23, Lvl 23-46, Lvl 46-65,
  Early Endgame, Endgame, Late Endgame (Full screen), Speed (NO JEWEL), Speed (High-end).

The `hermes` account cannot write into `C:\Users\drewm\Documents`, so run this block once as
Drew (normal PowerShell, no admin needed) whenever new files were staged, to copy them where the
game reads them:

```powershell
$src = 'C:\Users\hermes.DREW-DESKTOP\poe2-build-files'
$dst = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'My Games\Path of Exile 2\BuildPlanner'
New-Item -ItemType Directory -Force -Path $dst | Out-Null
Copy-Item -Path (Join-Path $src '*.build') -Destination $dst -Force
Get-ChildItem -LiteralPath $dst -Filter '*.build' | Select-Object Name, Length, LastWriteTime
"Installed to: $dst"
```

Then open the in-game Build Planner - the builds appear there.

### Troubleshooting: DREW-DESKTOP online but Hermes cannot reach SSH

If the PC is powered on and in use, but the Hermes server sees no TCP 22 (connection times out
while ARP for 192.168.0.251 still answers), run this block in PowerShell on the PC and paste the
output:

```powershell
ipconfig | Select-String -Pattern 'adapter|IPv4|Media State|Description'
Get-Service sshd | Select-Object Name, Status, StartType
Get-NetFirewallRule -Name OpenSSH-Server-In-TCP | Select-Object Name, Enabled, Direction, Action, Profile
Get-NetFirewallRule -Name OpenSSH-Server-In-TCP | Get-NetFirewallAddressFilter | Select-Object RemoteAddress
Get-NetFirewallRule -Name OpenSSH-Server-In-TCP | Get-NetFirewallPortFilter | Select-Object Protocol, LocalPort
Get-NetConnectionProfile | Select-Object Name, NetworkCategory
```

What to look for: IPv4 = 192.168.0.251 on the connected adapter; sshd Status = Running;
the firewall rule Enabled = True with RemoteAddress 192.168.0.225 and LocalPort 22.

If `sshd` shows **Status = Stopped** and **StartType = Manual**, that is the cause - port 22 is
silent. Fix it in an elevated PowerShell window (once; this sets it back to Automatic):

```powershell
Set-Service sshd -StartupType Automatic
Start-Service sshd
Get-Service sshd | Select-Object Status, StartType
```

Then tell Hermes - the SSH connection works again without any other change.

## Linux: SSH access for Hermes

```bash
curl -fsSL https://cdn.jsdelivr.net/gh/hydropump5/hermes-staging@main/linux/bootstrap-ssh-access.sh | sudo bash
```

Options go after `-s --`:

```bash
curl -fsSL https://cdn.jsdelivr.net/gh/hydropump5/hermes-staging@main/linux/bootstrap-ssh-access.sh | sudo bash -s -- --user hermes --allow 192.168.0.225
```

It installs `openssh-server` if missing, creates the user with no usable password (key-only),
installs the key in `~/.ssh/authorized_keys`, writes `/etc/ssh/sshd_config.d/99-hermes.conf`,
validates with `sshd -t`, reloads sshd, and opens TCP 22 for the allowed source addresses when
ufw or firewalld is active.

## Conventions for future scripts

- One self-contained, idempotent file per task; header comment block saying what it does and does not do.
- `windows/` for PowerShell (comment-based help + `#Requires -Version 5.1`), `linux/` for POSIX/bash.
- No secrets in the repo. Public keys are fine; private keys, client VPN profiles, passwords and tokens never go here.
- After adding a script, run `pwsh -NoProfile -File scripts/check.ps1` on a machine that has PowerShell,
  or on the Hermes server, before telling Drew to run it.
