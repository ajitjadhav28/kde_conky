# Conky DevOps Desktop Dashboard

Custom Conky system monitor configuration and Python integrations for Fedora Linux / KDE Plasma (Wayland).

## Directory Layout
- `conky.conf`: Main Wayland-compatible Conky layout and resource monitor configuration.
- `scripts/`: Custom Python and Lua data fetchers.
  - `sample_status.py`: Formatted status script for:
    - GitLab Merge Requests
    - Google Cloud Run Error Logs
    - Service Uptime / Downtime alerts

## Autostart Entry
The application autostarts on login via:
`~/.config/autostart/conky.desktop`

## Run Manually
```bash
conky -c ~/.config/conky/conky.conf
```
