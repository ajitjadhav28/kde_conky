# Dual-Panel Conky System & GCP Infrastructure Dashboard

A high-performance, open-source dual-panel Conky dashboard tailored for Linux (Fedora / KDE Plasma 6 Wayland). Integrates real-time system hardware diagnostics, Cairo circular gauges, pure Lua container metrics, and Google Cloud Platform (GCP) infrastructure monitoring.

![License](https://img.shields.io/badge/License-MIT-blue.svg)
![Platform](https://img.shields.io/badge/Platform-Fedora%20%7C%20KDE%20Plasma%206%20Wayland-informational.svg)

---

## 🌟 Features

### 🖥️ Left Panel: System Hardware Monitor (`conky.conf`)
- **CPU & Pressure Stall Information (PSI)**: Live CPU usage, frequency, hardware temperatures, and Cairo-drawn circular gauge rings for CPU, Memory, and IO pressure stalls.
- **CPU Core Tiers**: Dynamically separated P-cores (Performance), E-cores (Efficiency), and LP E-cores (Low-Power Efficiency).
- **RAM & ZRAM**: Real-time memory consumption, Swap usage, and ZRAM compression ratio.
- **Hardware Sensors**: Physical fan RPM (anchored on stable ACPI `PNP0C0B:00` platform device), NVMe drive temperature, ACPI battery state, and USB-C Power Delivery contracts (e.g. `20V / 3.25A (65W)`).
- **Pure Lua Container Storage**: Parsed directly from `docker system df` and `podman system df` in 100% pure Lua memory. Format: `61.3GB (I:14.2GB,BC:45.1GB)`.
- **Top Resource Consumers**: Real-time process and thread counters with top CPU/Memory consumers.

### ☁️ Right Panel: GCP Infrastructure & Service SLOs (`gcp_conky.conf`)
- **Cloud Run Services & SLO Table**:
  - **Status Indicator** *(Refreshed every 1 minute)*: `` (Green Check Circle) for `READY`, `` (Red Cross Circle) for `DOWN`.
  - **Instance Scale** *(Refreshed every 1 minute)*: Active vs Maximum instances (e.g. `1/5`).
  - **Latency (p99)** *(24-Hour Window)*: p99 latency queried via `ALIGN_PERCENTILE_99`. Formatted in milliseconds (`< 1000ms`, e.g. `19ms`) or seconds with 2 decimals (`>= 1000ms`, e.g. `5.67s`, `32.96s`).
  - **Availability (MTD SLO)**: Month-To-Date availability percentage calculated from HTTP 5xx error ratios ($\frac{\text{Total} - \text{5xx}}{\text{Total}} \times 100\%$).
  - **Req/min** *(1-Hour Window)*: Calculated over the previous 1-hour window ($\frac{\text{Total Requests in 1h}}{60.0}$), giving a smooth, accurate traffic throughput indicator.
- **Compute Engine (VM)**: Live status, instance type, zone, CPU %, Memory %, and Disk % utilization.
- **Cloud SQL**: Database engine version, CPU %, Memory %, and Disk % utilization.
- **GCP Billing & Cost Breakdown**: Yesterday's bill, Month-To-Date (MTD), Estimated monthly bill, and previous month totals.
- **Live Domain Uptime Prober**: Pure Lua async HTTP prober checking target domains with randomized 10s–30s fetch intervals and Firefox User-Agent headers to bypass WAF blocks.

---

## 🏗️ Architecture & Refresh Cadence

```
                     ┌──────────────────────────────────┐
                     │          launch_conky.sh         │
                     │  (Pinned to LP E-Cores 12, 13)   │
                     └────────────────┬─────────────────┘
                                      │
              ┌───────────────────────┴───────────────────────┐
              ▼                                               ▼
   ┌───────────────────────┐                       ┌───────────────────────┐
   │      conky.conf       │                       │    gcp_conky.conf     │
   │   (Left System Panel) │                       │  (Right GCP Panel)    │
   └──────────┬────────────┘                       └──────────┬────────────┘
              │                                               │
              ▼                                               ▼
   ┌───────────────────────┐                       ┌───────────────────────┐
   │    draw_gauges.lua    │                       │  gcp_cache_daemon.py  │
   │     sys_stats.lua     │                       │  (Async GCP Cache)    │
   └───────────────────────┘                       └───────────────────────┘
```

### ⏱️ Two-Tier Refresh System:
1. **High-Frequency Tier (Every 60s / 1 Minute)**:
   - Cloud Run Service Status (`READY` / `DOWN`).
   - Active Instance Counts (`1/5`).
2. **Low-Frequency Tier (Every 3600s / 1 Hour)**:
   - **Req/min**: Evaluated over the **previous 1-hour window** ($\frac{\text{Requests}}{60.0}$).
   - **Latency (p99)**: Evaluated over the **previous 1-hour window**.
   - **Availability (MTD)**: Month-To-Date calculation ($\frac{\text{Total} - \text{5xx}}{\text{Total}} \times 100\%$).
   - VM & Cloud SQL CPU/Memory/Disk utilization.
   - GCP Billing & daily cost estimates.

---

## 🔒 Security & Open-Source Configuration

All sensitive GCP project IDs, account aliases, VM/SQL instance names, and domain target URLs are externalized into `config.json` (which is excluded from Git tracking via `.gitignore`).

### 1. Setup Configuration
Copy `config.example.json` to `config.json` and fill in your details:

```bash
cp ~/.config/conky/config.example.json ~/.config/conky/config.json
```

```json
{
  "gcp_project_id": "your-gcp-project-id",
  "gcp_account_name": "your-gcp-account-alias",
  "cloud_run_services": [
    "electronicwings",
    "ew-mcu-api",
    "ewsim",
    "ewskills",
    "system-verilog",
    "verilog-api"
  ],
  "worker_vm_name": "your-vm-name",
  "cloud_sql_name": "your-sql-instance-name",
  "domains": [
    {"key": "electronicwings", "label": "electronicwings.com", "url": "https://www.electronicwings.com"},
    {"key": "ewskills", "label": "ewskills.com", "url": "https://www.ewskills.com"},
    {"key": "ewsim", "label": "ewsim.io", "url": "https://ewsim.io"}
  ],
  "gitlab_pat": "glpat-your-personal-access-token"
}
```

---

## 🪟 KDE Plasma 6 (Wayland) Window Setup

To ensure Conky panels stay backgrounded, translucent, and pinned across all virtual desktops:

### 1. Conky Window Settings
In `conky.conf` and `gcp_conky.conf`:
```lua
own_window = true,
own_window_type = 'normal',
own_window_transparent = false,
own_window_argb_visual = true,
own_window_argb_value = 180,
own_window_colour = '#000000',
own_window_hints = 'undecorated,below,sticky,skip_taskbar,skip_pager',
double_buffer = true,
no_buffers = false,
```

### 2. KWin Window Rule (`~/.config/kwinrulesrc`)
Forces Conky underneath application windows and pins it across all virtual desktops:

```ini
[conky_pin_all]
Description=Pin Conky Panels Below All Applications on All Desktops
wmclass=conky
wmclassmatch=1
desktops=all
desktopsrule=2
layer=below
layerrule=2
skiptaskbar=true
skiptaskbarrule=2
skippager=true
skippagerrule=2
```

Reload KWin rules via DBus:
```bash
qdbus6 org.kde.KWin /KWin reconfigure
```

---

## 🚀 Quick Launch

Start both panels pinned to LP E-cores:

```bash
bash ~/.config/conky/launch_conky.sh
```

---

## 📄 License
Released under the [MIT License](LICENSE).
