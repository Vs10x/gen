#!/usr/bin/env bash
# setup_gensyn_node.sh
# Usage: sudo bash setup_gensyn_node.sh
# Designed for Ubuntu 24.04 LTS
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

# --------- USER CONFIG ----------
# change these if you want to use a different repo or tmux session name
GIT_REPO="${GIT_REPO:-https://github.com/gensyn-ai/rl-swarm.git}"
BRANCH="${BRANCH:-main}"
WORKDIR="${WORKDIR:-$HOME/rl-swarm}"
TMUX_SESSION="${TMUX_SESSION:-GEN}"
SWAPFILE="/swapfile"
SWAPSIZE_GB="${SWAPSIZE_GB:-20}"
LOGDIR="${WORKDIR}/logs"
LAUNCHER="${WORKDIR}/launch_gensyn.sh"
SERVICE_NAME="gensyn-node.service"
# ---------------------------------

# Determine which user to run as (the non-root invoker when using sudo). If script is run with "sudo bash ...", SUDO_USER is set.
RUN_AS="${SUDO_USER:-$(whoami)}"
USER_HOME="$(eval echo ~${RUN_AS})"

echo "Running setup as user: $RUN_AS (home: $USER_HOME)"
echo "Repo: $GIT_REPO  branch: $BRANCH"
echo "Install directory: $WORKDIR"
sleep 2

# ---------------------------
# 1) basic update & packages
# ---------------------------
apt-get update
apt-get upgrade -y
apt-get install -y \
  apt-transport-https ca-certificates curl gnupg lsb-release software-properties-common \
  git tmux unzip jq python3 python3-pip python3-venv build-essential \
  ca-certificates

# ---------------------------
# 2) Docker install (official)
# ---------------------------
if ! command -v docker >/dev/null 2>&1; then
  echo "Installing Docker..."
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg | gpg --dearmor -o /usr/share/keyrings/docker-archive-keyring.gpg
  echo \
    "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/docker-archive-keyring.gpg] https://download.docker.com/linux/ubuntu $(lsb_release -cs) stable" \
    | tee /etc/apt/sources.list.d/docker.list > /dev/null
  apt-get update
  apt-get install -y docker-ce docker-ce-cli containerd.io
  usermod -aG docker "$RUN_AS" || true
else
  echo "Docker already installed."
fi

# ---------------------------
# 3) Node.js 20 install
# ---------------------------
if ! command -v node >/dev/null 2>&1 || [[ "$(node --version 2>/dev/null || '')" != v20* ]]; then
  echo "Installing Node.js 20..."
  curl -fsSL https://deb.nodesource.com/setup_20.x | bash -
  apt-get install -y nodejs
else
  echo "Node 20 present: $(node --version)"
fi

# ---------------------------
# 4) optional: install yarn/corepack
# ---------------------------
if ! command -v yarn >/dev/null 2>&1; then
  echo "Enabling corepack to manage yarn..."
  corepack enable || true
  corepack prepare yarn@stable --activate || true
fi

# ---------------------------
# 5) Create swap if missing
# ---------------------------
if swapon --show | grep -q '^'; then
  echo "Existing swap(s):"
  swapon --show || true
fi

if ! grep -q "$SWAPFILE" /etc/fstab 2>/dev/null; then
  if [ -f "$SWAPFILE" ]; then
    echo "Existing $SWAPFILE detected. Skipping creation."
  else
    echo "Creating swapfile $SWAPFILE (${SWAPSIZE_GB}G)..."
    fallocate -l "${SWAPSIZE_GB}G" "$SWAPFILE"
    chmod 600 "$SWAPFILE"
    mkswap "$SWAPFILE"
    swapon "$SWAPFILE"
    echo "$SWAPFILE none swap sw 0 0" >> /etc/fstab
  fi
else
  echo "$SWAPFILE already in /etc/fstab"
fi

# ---------------------------
# 6) Clone repo (or pull)
# ---------------------------
if [ -d "$WORKDIR" ]; then
  echo "Repo directory exists. Pulling latest..."
  chown -R "$RUN_AS":"$RUN_AS" "$WORKDIR"
  sudo -u "$RUN_AS" git -C "$WORKDIR" fetch --all || true
  sudo -u "$RUN_AS" git -C "$WORKDIR" reset --hard "origin/$BRANCH" || true
else
  echo "Cloning repository..."
  mkdir -p "$(dirname "$WORKDIR")"
  sudo -u "$RUN_AS" git clone --branch "$BRANCH" "$GIT_REPO" "$WORKDIR"
fi

# ---------------------------
# 7) Move any zipped credentials found in $HOME into repo (optional)
# ---------------------------
shopt -s nullglob
for z in "$USER_HOME"/*.zip; do
  echo "Found zip: $z  -> extracting into $WORKDIR/keys"
  mkdir -p "$WORKDIR/keys"
  sudo -u "$RUN_AS" unzip -o "$z" -d "$WORKDIR/keys"
done
shopt -u nullglob

# ---------------------------
# 8) Create logs dir and launcher script
# ---------------------------
mkdir -p "$LOGDIR"
chown -R "$RUN_AS":"$RUN_AS" "$LOGDIR"

cat > "$LAUNCHER" <<'EOF'
#!/usr/bin/env bash
# launch_gensyn.sh - keeps the gensyn node inside tmux and auto-restarts on failure
set -euo pipefail
WORKDIR="${WORKDIR_DYNAMIC:-$HOME/rl-swarm}"
TMUX_SESSION="${TMUX_SESSION_DYNAMIC:-GEN}"
LOGDIR="${LOGDIR_DYNAMIC:-$HOME/rl-swarm/logs}"
LAUNCH_CMD="${LAUNCH_CMD_DYNAMIC:-bash run_rl_swarm.sh}"

mkdir -p "$LOGDIR"
cd "$WORKDIR"

# Loop forever: run the command; if it exits, log and restart after a pause.
while true; do
  ts() { date +"%Y-%m-%d %H:%M:%S"; }
  echo "[$(ts)] Starting gensyn command: $LAUNCH_CMD" >> "$LOGDIR/launcher.log"
  # start inside tmux attached window (session persists)
  tmux new-session -d -s "$TMUX_SESSION" "cd \"$WORKDIR\" && $LAUNCH_CMD"
  # Wait while tmux session exists
  while tmux has-session -t "$TMUX_SESSION" 2>/dev/null; do
    sleep 5
  done
  echo "[$(ts)] Session $TMUX_SESSION exited; will restart in 10s" >> "$LOGDIR/launcher.log"
  sleep 10
done
EOF

# Make launcher owned by the target user and allow dynamic env injection if required
chown "$RUN_AS":"$RUN_AS" "$LAUNCHER"
chmod +x "$LAUNCHER"

# ---------------------------
# 9) Create systemd service to start launcher at boot (runs as RUN_AS)
# ---------------------------
SERVICE_PATH="/etc/systemd/system/$SERVICE_NAME"
cat > "$SERVICE_PATH" <<EOF
[Unit]
Description=Gensyn rl-swarm launcher (tmux)
After=network.target docker.service

[Service]
Type=simple
User=$RUN_AS
WorkingDirectory=$USER_HOME
# Environment can be set or overridden by drop-in if needed
Environment="WORKDIR_DYNAMIC=$WORKDIR"
Environment="TMUX_SESSION_DYNAMIC=$TMUX_SESSION"
Environment="LOGDIR_DYNAMIC=$LOGDIR"
Environment="LAUNCH_CMD_DYNAMIC=bash run_rl_swarm.sh"
ExecStart=/bin/bash $LAUNCHER
Restart=always
RestartSec=10
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now "$SERVICE_NAME"

# ---------------------------
# 10) Final informative output
# ---------------------------
echo "------------------------------------------"
echo "Setup finished."
echo "Repo at: $WORKDIR"
echo "Launcher: $LAUNCHER"
echo "Logs: $LOGDIR (launcher.log + tmux session log printed to tmux window)"
echo "Systemd service: $SERVICE_NAME"
echo "To view tmux session: tmux attach -t $TMUX_SESSION"
echo "To view launcher log: tail -n 200 $LOGDIR/launcher.log"
echo "To check service status: sudo systemctl status $SERVICE_NAME"
echo "If docker usage requires re-login, you may need to log out/in for docker group to take effect for $RUN_AS"
echo "------------------------------------------"
