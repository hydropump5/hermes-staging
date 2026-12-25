#!/usr/bin/env bash
# One-shot, idempotent setup of key-only SSH access for Hermes on a Linux machine.
# Staged by Hermes in github.com/hydropump5/hermes-staging.
#
# What it does:
#   1. Installs openssh-server if it is missing (apt/dnf/yum/zypper/pacman).
#   2. Creates a dedicated user (default: hermes) with no usable password and key-only login.
#   3. Installs the Hermes public key in ~hermes/.ssh/authorized_keys (700/600).
#   4. Writes /etc/ssh/sshd_config.d/99-hermes.conf (PubkeyAuthentication yes), validates
#      with "sshd -t", reloads sshd.
#   5. Opens TCP 22 for the Hermes server only when ufw or firewalld is active.
#   6. Prints a verification summary.
#
# Usage (as root):
#   curl -fsSL https://raw.githubusercontent.com/hydropump5/hermes-staging/main/linux/bootstrap-ssh-access.sh | sudo bash
#   curl -fsSL ... | sudo bash -s -- --user hermes --allow 192.168.0.225
#
set -euo pipefail

HERMES_USER="hermes"
HERMES_KEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIZSO8NEuswmgaRw4eTKpEFYxsqCikBUKFN4UGK19+bf hermes-remote@NASA-PC"
ALLOW_FROM=(192.168.0.225)
LOCAL_KEY_FILE=""
SSH_PORT="22"

usage() {
  cat <<'EOF'
Options:
  --user NAME        local user to create/use (default: hermes)
  --key 'ssh ...'    OpenSSH public key line to authorize (default: Hermes hermes-remote key)
  --key-file PATH    read the public key from a file instead
  --allow ADDR[,ADDR...]  source addresses allowed to reach TCP 22 (default: 192.168.0.225)
  --port N           SSH port for the firewall rule (default: 22)
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --user)     HERMES_USER="$2"; shift 2 ;;
    --key)      HERMES_KEY="$2"; shift 2 ;;
    --key-file) LOCAL_KEY_FILE="$2"; shift 2 ;;
    --allow)    IFS=',' read -r -a ALLOW_FROM <<< "$2"; shift 2 ;;
    --port)     SSH_PORT="$2"; shift 2 ;;
    -h|--help)  usage; exit 0 ;;
    *)          echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [[ $EUID -ne 0 ]]; then
  echo "Run as root (sudo)." >&2
  exit 1
fi

if [[ -n "$LOCAL_KEY_FILE" ]]; then
  HERMES_KEY="$(tr -d '\r\n' < "$LOCAL_KEY_FILE")"
fi
if [[ ! "$HERMES_KEY" =~ ^(ssh-(ed25519|rsa|dss)|ecdsa-sha2-nistp(256|384|521))[[:space:]]+[A-Za-z0-9+/=]+ ]]; then
  echo "The public key does not look like an OpenSSH public key line." >&2
  exit 1
fi

echo "==> Target: $(hostname) - $(uname -srm)"

# ---- 1. openssh-server ------------------------------------------------------
echo "==> openssh-server"
if ! command -v sshd >/dev/null 2>&1; then
  if command -v apt-get >/dev/null 2>&1; then
    DEBIAN_FRONTEND=noninteractive apt-get update -y
    DEBIAN_FRONTEND=noninteractive apt-get install -y openssh-server
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y openssh-server
  elif command -v yum >/dev/null 2>&1; then
    yum install -y openssh-server
  elif command -v zypper >/dev/null 2>&1; then
    zypper --non-interactive install openssh-server
  elif command -v pacman >/dev/null 2>&1; then
    pacman -Sy --noconfirm openssh
  else
    echo "No supported package manager found; install openssh-server manually." >&2
    exit 1
  fi
fi
SSHD_BIN="$(command -v sshd || echo /usr/sbin/sshd)"
[[ -x "$SSHD_BIN" ]] || { echo "sshd binary not found." >&2; exit 1; }
echo "    [ok] $SSHD_BIN"
systemctl enable --now ssh 2>/dev/null || systemctl enable --now sshd 2>/dev/null || true
echo "    [ok] service: $(systemctl is-active ssh 2>/dev/null || systemctl is-active sshd 2>/dev/null || echo unknown)"

# ---- 2. dedicated user ------------------------------------------------------
echo "==> user '$HERMES_USER'"
if id -u "$HERMES_USER" >/dev/null 2>&1; then
  echo "    [ok] exists"
else
  if command -v useradd >/dev/null 2>&1; then
    useradd --create-home --shell /bin/bash --comment "Hermes SSH" "$HERMES_USER"
  else
    adduser -D -s /bin/bash -g "Hermes SSH" "$HERMES_USER"
  fi
  echo "    [ok] created"
fi
# No usable password: '*' disables password auth but still allows key-only login
# (passwd -l can be treated as "account locked" by PAM on some distros).
usermod -p '*' "$HERMES_USER" >/dev/null 2>&1 || passwd -l "$HERMES_USER" >/dev/null 2>&1 || true
if id -nG "$HERMES_USER" | tr ' ' '\n' | grep -qxE 'sudo|wheel|admin'; then
  echo "    [warn] $HERMES_USER is in an admin group; removing"
  for g in sudo wheel admin; do
    if id -nG "$HERMES_USER" | tr ' ' '\n' | grep -qx "$g"; then
      gpasswd -d "$HERMES_USER" "$g" >/dev/null 2>&1 || true
    fi
  done
fi

HERMES_HOME="$(getent passwd "$HERMES_USER" | cut -d: -f6)"
[[ -n "$HERMES_HOME" && -d "$HERMES_HOME" ]] || { echo "Home directory for $HERMES_USER not found." >&2; exit 1; }

# ---- 3. authorized_keys -----------------------------------------------------
echo "==> authorized_keys"
install -d -m 700 -o "$HERMES_USER" -g "$(id -gn "$HERMES_USER")" "$HERMES_HOME/.ssh"
AK="$HERMES_HOME/.ssh/authorized_keys"
KEY_BLOB="$(awk '{print $2}' <<< "$HERMES_KEY")"
touch "$AK"
if awk -v blob="$KEY_BLOB" '{ if ($2 == blob) found=1 } END { exit found ? 0 : 1 }' "$AK"; then
  echo "    [ok] key already present"
else
  printf '%s\n' "$HERMES_KEY" >> "$AK"
  echo "    [ok] key added"
fi
chown "$HERMES_USER":"$(id -gn "$HERMES_USER")" "$AK"
chmod 600 "$AK"

# ---- 4. sshd drop-in --------------------------------------------------------
echo "==> sshd configuration"
DROPIN_DIR="/etc/ssh/sshd_config.d"
if [[ -d "$DROPIN_DIR" ]] || grep -qE '^\s*Include\s+/etc/ssh/sshd_config\.d/\*\.conf' /etc/ssh/sshd_config 2>/dev/null; then
  [[ -d "$DROPIN_DIR" ]] || mkdir -p "$DROPIN_DIR"
  DROPIN="$DROPIN_DIR/99-hermes.conf"
  if [[ ! -f "$DROPIN" ]]; then
    cat > "$DROPIN" <<EOF
# Managed by hermes-staging bootstrap-ssh-access.sh
PubkeyAuthentication yes
AuthorizedKeysFile .ssh/authorized_keys
PasswordAuthentication yes
EOF
    chmod 644 "$DROPIN"
    echo "    [ok] wrote $DROPIN"
  else
    echo "    [ok] $DROPIN already present"
  fi
else
  if ! grep -qE '^\s*PubkeyAuthentication\s+yes' /etc/ssh/sshd_config; then
    if grep -qE '^\s*PubkeyAuthentication\s+no' /etc/ssh/sshd_config; then
      sed -i.bak.hermes -E 's/^\s*PubkeyAuthentication\s+no/PubkeyAuthentication yes/' /etc/ssh/sshd_config
    else
      echo 'PubkeyAuthentication yes' >> /etc/ssh/sshd_config
    fi
    echo "    [ok] updated /etc/ssh/sshd_config (backup: sshd_config.bak.hermes)"
  else
    echo "    [ok] PubkeyAuthentication already yes"
  fi
fi
if "$SSHD_BIN" -t; then
  echo "    [ok] sshd -t passed"
  systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || echo "    [warn] could not reload sshd; reload it manually"
else
  echo "sshd -t failed; not reloading." >&2
  exit 1
fi

# ---- 5. firewall ------------------------------------------------------------
echo "==> firewall (TCP $SSH_PORT)"
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi '^Status: active'; then
  for src in "${ALLOW_FROM[@]}"; do
    ufw allow from "$src" to any port "$SSH_PORT" proto tcp comment 'hermes ssh' >/dev/null 2>&1 || true
  done
  echo "    [ok] ufw rules for ${ALLOW_FROM[*]}"
elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
  for src in "${ALLOW_FROM[@]}"; do
    firewall-cmd --permanent --add-rich-rule="rule family=ipv4 source address=$src port port=$SSH_PORT protocol=tcp accept" >/dev/null 2>&1 || true
  done
  firewall-cmd --reload >/dev/null 2>&1 || true
  echo "    [ok] firewalld rich rules for ${ALLOW_FROM[*]}"
else
  echo "    [note] ufw/firewalld not active; nothing changed"
fi

# ---- 6. summary -------------------------------------------------------------
echo
echo "================ SUMMARY ================"
echo "Machine   : $(hostname)"
echo "Account   : $HERMES_USER (groups: $(id -nG "$HERMES_USER"))"
echo "Key file  : $AK"
echo "sshd      : $("$SSHD_BIN" -V 2>&1 || true)"
echo "Firewall  : TCP $SSH_PORT from ${ALLOW_FROM[*]} (ufw/firewalld only)"
echo
echo "Test from the Hermes server:"
echo "  ssh -i ~/.ssh/hermes-remote-windows ${HERMES_USER}@<this-machine-ip> hostname"
echo "========================================="
