#!/bin/bash
# ─── Conky Launcher with LP-core Affinity ───────────────────────
# Pins both Conky instances to Intel LP E-cores (CPUs 12-13, 700MHz)
# Uses nohup + disown so processes survive terminal subshell exits
# ─────────────────────────────────────────────────────────────────

LP_CORES="12,13"
CONKY_CONF_SYS="$HOME/.config/conky/conky.conf"
CONKY_CONF_GCP="$HOME/.config/conky/gcp_conky.conf"

# Kill any existing conky instances cleanly
killall -9 conky 2>/dev/null
sleep 1

# Detect conky: prefer host binary (rpm-ostree layered), fallback to toolbox
if command -v conky &>/dev/null; then
    CONKY_CMD="conky"
elif toolbox run --container conky-test which conky &>/dev/null 2>&1; then
    CONKY_CMD="toolbox run --container conky-test conky"
else
    notify-send "Conky Error" "conky not found on host or in toolbox 'conky-test'" 2>/dev/null
    exit 1
fi

# Launch System Monitor (left panel) on LP cores detached
nohup taskset -c "$LP_CORES" $CONKY_CMD -c "$CONKY_CONF_SYS" >/dev/null 2>&1 &
disown

# Small stagger to avoid race conditions on window creation
sleep 1

# Launch GCP Infrastructure Monitor (right panel) on LP cores detached
nohup taskset -c "$LP_CORES" $CONKY_CMD -c "$CONKY_CONF_GCP" >/dev/null 2>&1 &
disown

echo "Conky launched detached on LP cores ($LP_CORES) at $(date)"
