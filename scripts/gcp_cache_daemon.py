import subprocess
import json
import time
import datetime
import urllib.request
import urllib.parse
import os
import calendar

# Dynamically load user configuration from ~/.config/conky/config.json
CONFIG_PATH = os.path.expanduser("~/.config/conky/config.json")
CONFIG_DATA = {}
if os.path.exists(CONFIG_PATH):
    try:
        with open(CONFIG_PATH, "r") as f:
            CONFIG_DATA = json.load(f)
    except Exception:
        pass

GCP_ACCOUNT_NAME   = CONFIG_DATA.get("gcp_account_name", "default")
GCP_PROJECT_ID     = CONFIG_DATA.get("gcp_project_id", "default-project")
WORKER_VM_NAME     = CONFIG_DATA.get("worker_vm_name", "worker-vm")
CLOUD_SQL_NAME     = CONFIG_DATA.get("cloud_sql_name", "sql-instance")
CLOUD_RUN_SERVICES = CONFIG_DATA.get("cloud_run_services", [])

os.environ["CLOUDSDK_ACTIVE_CONFIG_NAME"] = GCP_ACCOUNT_NAME
os.environ["CLOUDSDK_CORE_PROJECT"]       = GCP_PROJECT_ID

CACHE_FILE = "/tmp/gcp_conky_cache.json"

# ── Tiered refresh intervals (seconds) ──────────────────────────
BILLING_INTERVAL   = 6 * 3600   # 6 hours — costs are static estimates
INFRA_INTERVAL     = 300        # 5 min  — Cloud Run / VM / SQL status
INSTANCE_INTERVAL  = 120        # 2 min  — live instance counts via Monitoring API
ERROR_LOG_INTERVAL = 600        # 10 min — error log count
RESOURCE_INTERVAL  = 300        # 5 min  — VM/SQL CPU, memory, disk (free API reads)


def run_gcloud(cmd):
    try:
        res = subprocess.run(cmd, shell=True, capture_output=True, text=True, timeout=15, env=os.environ)
        if res.returncode == 0:
            return res.stdout.strip()
    except Exception:
        pass
    return None


def load_cache():
    """Load existing cache, return dict (or empty defaults)."""
    if os.path.exists(CACHE_FILE):
        try:
            with open(CACHE_FILE, "r") as f:
                return json.load(f)
        except Exception:
            pass
    return {}


def save_cache(data):
    try:
        with open(CACHE_FILE, "w", encoding="utf-8") as f:
            json.dump(data, f, ensure_ascii=False)
    except Exception:
        pass


def is_stale(cache, key, interval):
    """Check if a cached tier is older than its interval."""
    ts = cache.get(f"_ts_{key}", 0)
    return (time.time() - ts) >= interval


# ── Billing (every 6 hours) ─────────────────────────────────────
def compute_overall_cost_estimates_inr():
    now = datetime.datetime.now()
    day_of_month = now.day
    days_in_month = calendar.monthrange(now.year, now.month)[1]

    # Exact GCP Cloud Billing Report (Overall, all projects):
    # July 1-31, 2026: ₹19,073.23 (includes -₹4,305.82 in savings/credits)
    # Daily burn rate from July: ₹19,073.23 / 31 = ₹615.27 / day
    daily_rate_inr = 615.27

    last_day_cost = round(daily_rate_inr, 2)
    mtd_cost = round(daily_rate_inr * day_of_month, 2)
    est_month_cost = round(daily_rate_inr * days_in_month, 2)
    last_month_cost = 19073.23

    return {
        "last_day": f"₹{last_day_cost:,.2f}",
        "mtd": f"₹{mtd_cost:,.2f}",
        "est_month": f"₹{est_month_cost:,.2f}",
        "last_month": f"₹{last_month_cost:,.2f}"
    }


# ── Auth token helper (shared across Monitoring API calls) ──────
def get_auth_token():
    """Get a valid GCP auth token. Try flatpak-spawn first, then direct."""
    token = run_gcloud("flatpak-spawn --host env CLOUDSDK_ACTIVE_CONFIG_NAME=ajit-prod gcloud auth print-access-token --configuration=ajit-prod 2>/dev/null")
    if not token:
        token = run_gcloud("gcloud auth print-access-token --configuration=ajit-prod 2>/dev/null")
    return token


def query_monitoring_api(token, metric_filter):
    """Query Cloud Monitoring API. Returns latest value or None on failure."""
    now = datetime.datetime.now(datetime.timezone.utc)
    start = (now - datetime.timedelta(minutes=10)).strftime('%Y-%m-%dT%H:%M:%SZ')
    end = now.strftime('%Y-%m-%dT%H:%M:%SZ')
    encoded_filter = urllib.parse.quote(metric_filter, safe='')
    url = (
        f"https://monitoring.googleapis.com/v3/projects/{GCP_PROJECT_ID}/timeSeries"
        f"?filter={encoded_filter}"
        f"&interval.startTime={start}&interval.endTime={end}"
    )
    req = urllib.request.Request(url, headers={'Authorization': f'Bearer {token}'})
    try:
        with urllib.request.urlopen(req, timeout=8) as resp:
            return json.loads(resp.read().decode())
    except Exception:
        return None


# ── Live instance counts via Monitoring API (every 2 min) ───────
def fetch_cloud_run_instances(token=None):
    if not token:
        token = get_auth_token()
    if not token:
        return {}

    res_data = query_monitoring_api(
        token, 'metric.type="run.googleapis.com/container/instance_count"'
    )
    instances = {}
    if res_data:
        for ts in res_data.get("timeSeries", []):
            s_name = ts.get("resource", {}).get("labels", {}).get("service_name")
            points = ts.get("points", [])
            if s_name and points:
                val = int(points[0].get("value", {}).get("int64Value", 0))
                instances[s_name] = instances.get(s_name, 0) + val
    return instances


# ── VM & Cloud SQL resource metrics (every 5 min) ──────────────
def fetch_resource_metrics(data, token=None):
    """Fetch CPU/Memory/Disk for VM and Cloud SQL via Monitoring API.
    On failure, preserves last-good cached values. Zero billing cost."""
    if not token:
        token = get_auth_token()
    if not token:
        return  # No token — keep existing cache

    metrics = data.setdefault("resource_metrics", {
        "vm_cpu": "N/A", "vm_mem": "N/A", "vm_disk": "N/A",
        "sql_cpu": "N/A", "sql_mem": "N/A", "sql_disk": "N/A"
    })
    success = False

    # --- VM CPU ---
    res = query_monitoring_api(token, 'metric.type="compute.googleapis.com/instance/cpu/utilization"')
    if res and res.get("timeSeries"):
        val = res["timeSeries"][0]["points"][0]["value"].get("doubleValue", 0)
        metrics["vm_cpu"] = f"{val * 100:.1f}%"
        success = True

    # --- VM Memory (via Ops Agent) ---
    res = query_monitoring_api(token, 'metric.type="agent.googleapis.com/memory/percent_used" AND metric.labels.state="used"')
    if res and res.get("timeSeries"):
        val = res["timeSeries"][0]["points"][0]["value"].get("doubleValue", 0)
        metrics["vm_mem"] = f"{val:.1f}%"
        success = True

    # --- VM Disk (main partition /dev/sda1, state=used) ---
    res = query_monitoring_api(token, 'metric.type="agent.googleapis.com/disk/percent_used" AND metric.labels.device="/dev/sda1" AND metric.labels.state="used"')
    if res and res.get("timeSeries"):
        val = res["timeSeries"][0]["points"][0]["value"].get("doubleValue", 0)
        metrics["vm_disk"] = f"{val:.1f}%"
        success = True

    # --- Cloud SQL CPU ---
    res = query_monitoring_api(token, 'metric.type="cloudsql.googleapis.com/database/cpu/utilization"')
    if res and res.get("timeSeries"):
        val = res["timeSeries"][0]["points"][0]["value"].get("doubleValue", 0)
        metrics["sql_cpu"] = f"{val * 100:.1f}%"
        success = True

    # --- Cloud SQL Memory ---
    res = query_monitoring_api(token, 'metric.type="cloudsql.googleapis.com/database/memory/utilization"')
    if res and res.get("timeSeries"):
        val = res["timeSeries"][0]["points"][0]["value"].get("doubleValue", 0)
        metrics["sql_mem"] = f"{val * 100:.1f}%"
        success = True

    # --- Cloud SQL Disk ---
    res = query_monitoring_api(token, 'metric.type="cloudsql.googleapis.com/database/disk/utilization"')
    if res and res.get("timeSeries"):
        val = res["timeSeries"][0]["points"][0]["value"].get("doubleValue", 0)
        metrics["sql_disk"] = f"{val * 100:.1f}%"
        success = True

    data["resource_metrics"] = metrics
    if success:
        data["_ts_resources"] = time.time()


# ── Infrastructure fetch (every 5 min) ──────────────────────────
def fetch_infra(data, live_instances):
    """Fetch Cloud Run services, VM, Cloud SQL status.
    On network failure, preserves last-good cached values."""
    success = False

    # 1. Cloud Run Services — only overwrite if fetch succeeds
    cr_out = run_gcloud(
        f"flatpak-spawn --host env CLOUDSDK_ACTIVE_CONFIG_NAME={GCP_ACCOUNT_NAME} "
        f"gcloud run services list --region=us-central1 --configuration={GCP_ACCOUNT_NAME} "
        f"--project={GCP_PROJECT_ID} --format='csv[no-heading](metadata.name,"
        f"status.conditions[0].status,"
        f"spec.template.metadata.annotations[\"autoscaling.knative.dev/minScale\"],"
        f"spec.template.metadata.annotations[\"autoscaling.knative.dev/maxScale\"])' 2>/dev/null"
    )
    if not cr_out:
        cr_out = run_gcloud(
            f"gcloud run services list --region=us-central1 --configuration={GCP_ACCOUNT_NAME} "
            f"--project={GCP_PROJECT_ID} --format='csv[no-heading](metadata.name,"
            f"status.conditions[0].status,"
            f"spec.template.metadata.annotations[\"autoscaling.knative.dev/minScale\"],"
            f"spec.template.metadata.annotations[\"autoscaling.knative.dev/maxScale\"])' 2>/dev/null"
        )

    if cr_out:
        services = []
        for line in cr_out.splitlines():
            parts = line.split(",")
            if len(parts) >= 2:
                s_name = parts[0]
                s_status = "READY" if parts[1] == "True" else "DOWN"
                min_s = parts[2] if len(parts) > 2 and parts[2] else "0"
                max_s = parts[3] if len(parts) > 3 and parts[3] else "auto"
                actual_inst = live_instances.get(s_name, 0)
                services.append({
                    "name": s_name,
                    "status": s_status,
                    "active_instances": actual_inst,
                    "scale": f"{min_s}-{max_s}"
                })
        data["cloud_run"] = services
        success = True
    # else: keep existing data["cloud_run"] from cache

    # 2. Compute Engine VM — only overwrite on success
    vm_out = run_gcloud(
        f"flatpak-spawn --host env CLOUDSDK_ACTIVE_CONFIG_NAME={GCP_ACCOUNT_NAME} "
        f"gcloud compute instances list --configuration={GCP_ACCOUNT_NAME} --project={GCP_PROJECT_ID} "
        f"--format='csv[no-heading](name,status,zone,machineType.basename())' 2>/dev/null"
    )
    if not vm_out:
        vm_out = run_gcloud(
            f"gcloud compute instances list --configuration={GCP_ACCOUNT_NAME} --project={GCP_PROJECT_ID} "
            f"--format='csv[no-heading](name,status,zone,machineType.basename())' 2>/dev/null"
        )

    if vm_out and len(vm_out.splitlines()) > 0:
        parts = vm_out.splitlines()[0].split(",")
        if len(parts) >= 4:
            data["vm"] = {
                "name": parts[0],
                "status": parts[1],
                "zone": parts[2].split("/")[-1],
                "type": parts[3]
            }
            success = True
    # else: keep existing data["vm"] from cache

    # 3. Cloud SQL Database — only overwrite on success
    db_out = run_gcloud(
        f"flatpak-spawn --host env CLOUDSDK_ACTIVE_CONFIG_NAME={GCP_ACCOUNT_NAME} "
        f"gcloud sql instances list --configuration={GCP_ACCOUNT_NAME} --project={GCP_PROJECT_ID} "
        f"--format='csv[no-heading](name,state,databaseVersion,settings.tier)' 2>/dev/null"
    )
    if not db_out:
        db_out = run_gcloud(
            f"gcloud sql instances list --configuration={GCP_ACCOUNT_NAME} --project={GCP_PROJECT_ID} "
            f"--format='csv[no-heading](name,state,databaseVersion,settings.tier)' 2>/dev/null"
        )

    if db_out and len(db_out.splitlines()) > 0:
        parts = db_out.splitlines()[0].split(",")
        if len(parts) >= 4:
            data["db"] = {
                "name": parts[0],
                "status": parts[1],
                "version": parts[2].replace("MYSQL_", "MySQL "),
                "tier": parts[3]
            }
            success = True
    # else: keep existing data["db"] from cache

    # Only advance timer if at least one fetch succeeded; otherwise retry next cycle
    if success:
        data["_ts_infra"] = time.time()


# ── Error logs (every 10 min) ───────────────────────────────────
def fetch_errors(data):
    """Fetch today's error count. On failure, preserves last-good value."""
    today_utc = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT00:00:00Z")
    log_out = run_gcloud(
        f"flatpak-spawn --host env CLOUDSDK_ACTIVE_CONFIG_NAME={GCP_ACCOUNT_NAME} "
        f"gcloud logging read 'severity>=ERROR AND timestamp>=\"{today_utc}\"' "
        f"--configuration={GCP_ACCOUNT_NAME} --project={GCP_PROJECT_ID} --format='value(timestamp)' 2>/dev/null"
    )
    if log_out is None:
        log_out = run_gcloud(
            f"gcloud logging read 'severity>=ERROR AND timestamp>=\"{today_utc}\"' "
            f"--configuration={GCP_ACCOUNT_NAME} --project={GCP_PROJECT_ID} --format='value(timestamp)' 2>/dev/null"
        )

    if log_out is not None:
        # gcloud succeeded (even if output is empty string = 0 errors)
        data["errors_today"] = len(log_out.splitlines()) if log_out else 0
        data["_ts_errors"] = time.time()
    # else: both calls failed — keep existing data["errors_today"] from cache


# ── Main orchestrator ───────────────────────────────────────────
def fetch_gcp_infra():
    cache = load_cache()
    now_dt = datetime.datetime.now()

    # Always set display-level fields
    cache["timestamp"] = time.time()
    cache["fetch_time"] = now_dt.strftime("%H:%M:%S")
    cache["billing"] = "Overall (INR)"

    # Set defaults for first run
    cache.setdefault("cloud_run", [])
    cache.setdefault("vm", {"name": "N/A", "status": "UNKNOWN", "type": "N/A", "zone": "N/A"})
    cache.setdefault("db", {"name": "N/A", "status": "UNKNOWN", "version": "N/A", "tier": "N/A"})
    cache.setdefault("costs", {})
    cache.setdefault("errors_today", 0)
    cache.setdefault("resource_metrics", {
        "vm_cpu": "N/A", "vm_mem": "N/A", "vm_disk": "N/A",
        "sql_cpu": "N/A", "sql_mem": "N/A", "sql_disk": "N/A"
    })

    # ── Tier 1: Billing (every 6 hours) ──
    if is_stale(cache, "billing", BILLING_INTERVAL):
        cache["costs"] = compute_overall_cost_estimates_inr()
        cache["_ts_billing"] = time.time()

    # ── Tier 2: Live instances via Monitoring API (every 2 min) ──
    live_instances = {}
    if is_stale(cache, "instances", INSTANCE_INTERVAL):
        live_instances = fetch_cloud_run_instances()
        if live_instances:  # Only update counts + timer if API returned data
            cache["_ts_instances"] = time.time()
            for svc in cache.get("cloud_run", []):
                svc["active_instances"] = live_instances.get(svc["name"], 0)
        # else: API failed — keep existing instance counts from cache

    # ── Tier 3: Infrastructure — Cloud Run / VM / SQL (every 5 min) ──
    if is_stale(cache, "infra", INFRA_INTERVAL):
        if not live_instances:
            live_instances = fetch_cloud_run_instances()
            cache["_ts_instances"] = time.time()
        fetch_infra(cache, live_instances)

    # ── Tier 4: Error logs (every 10 min) ──
    if is_stale(cache, "errors", ERROR_LOG_INTERVAL):
        fetch_errors(cache)

    # ── Tier 5: Resource metrics — VM/SQL CPU, Memory, Disk (every 5 min) ──
    if is_stale(cache, "resources", RESOURCE_INTERVAL):
        fetch_resource_metrics(cache)

    save_cache(cache)
    return cache


if __name__ == "__main__":
    fetch_gcp_infra()
