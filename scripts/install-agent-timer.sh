#!/usr/bin/env bash
# Starts the working loop every minute on this machine: with a systemd user timer on Linux, and with a
# launchd agent on macOS. A round with no work makes no call to Claude. The timer runs while the user
# is logged in.
# To stop it on Linux: systemctl --user disable --now minion-army-agent.timer
# To stop it on macOS: launchctl bootout gui/$(id -u)/minion-army.agent
set -euo pipefail

engine=$(cd "$(dirname "$0")/.." && pwd)

if [[ "$(uname -s)" == Darwin ]]; then
  # The scripts need Bash 4 or later and flock: brew install bash flock. The agent keeps the PATH of
  # the shell that installed it, so Homebrew's bash comes before the old one of macOS.
  bash_major=$(bash -c 'echo "${BASH_VERSINFO[0]}"')
  if ((bash_major < 4)) || ! command -v flock >/dev/null; then
    echo "The loop needs Bash 4 or later and flock first on PATH: brew install bash flock" >&2
    exit 1
  fi
  label=minion-army.agent
  plist=$HOME/Library/LaunchAgents/$label.plist
  logs=$HOME/Library/Logs/minion-army
  mkdir -p "${plist%/*}" "$logs"
  # The job is one process that runs a round and waits a minute, as the systemd timer does. launchd
  # keeps it alive. A StartInterval job can stay pending for good on a Mac, so the job does not use
  # one. Nice keeps the machine quick for its user while the agents work. AbandonProcessGroup lets
  # the slots, which scripts/run-detached.sh starts, finish their work when the job stops. The job
  # reads the private agent.env itself, so the token never goes in the plist. caffeinate keeps the
  # Mac awake while the job runs: -i against idle sleep, -s against system sleep on power. -w ends it
  # with the job. The display may still sleep, and a closed lid without a display still sleeps.
  cat >"$plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key>
  <array>
    <string>$(command -v bash)</string>
    <string>-c</string>
    <string>set -a; [ -f "\$HOME/.config/minion-army/agent.env" ] &amp;&amp; . "\$HOME/.config/minion-army/agent.env"; set +a; /usr/bin/caffeinate -i -s -w \$\$ &amp; while :; do "$engine/scripts/agent-loop.sh"; sleep 60; done</string>
  </array>
  <key>WorkingDirectory</key><string>$engine</string>
  <key>EnvironmentVariables</key>
  <dict><key>PATH</key><string>$PATH</string></dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>AbandonProcessGroup</key><true/>
  <key>Nice</key><integer>10</integer>
  <key>StandardOutPath</key><string>$logs/minion-army-agent.log</string>
  <key>StandardErrorPath</key><string>$logs/minion-army-agent.log</string>
</dict>
</plist>
PLIST
  plutil -lint "$plist" >/dev/null
  launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
  launchctl bootstrap "gui/$(id -u)" "$plist"
  # RunAtLoad can wait until the next login. kickstart starts the job now.
  launchctl kickstart "gui/$(id -u)/$label"
  echo "The working loop now starts every minute. Logs: $logs"
  echo "To stop it: launchctl bootout gui/$(id -u)/$label"
  exit 0
fi
units=${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user
mkdir -p "$units"

cat >"$units/minion-army-agent.service" <<UNIT
[Unit]
Description=minion-army: one round of the working loop

[Service]
Type=oneshot
WorkingDirectory=$engine
# A timer has no login shell, so the unit keeps the tools from the shell that installed it.
Environment=PATH=$PATH
# This private file holds CLAUDE_CODE_OAUTH_TOKEN for unattended runs. It stays outside the repository.
EnvironmentFile=-%h/.config/minion-army/agent.env
ExecStart=$engine/scripts/agent-loop.sh
UNIT

cat >"$units/minion-army-agent.timer" <<UNIT
[Unit]
Description=minion-army: start the working loop every minute

[Timer]
OnBootSec=1min
OnUnitInactiveSec=1min
AccuracySec=5s

[Install]
WantedBy=timers.target
UNIT

systemctl --user daemon-reload
systemctl --user enable --now minion-army-agent.timer
echo "The working loop now starts every minute. Logs: journalctl --user -u minion-army-agent"
