-- ── System Stats Engine in Pure Lua for Conky ──────────────────
-- Everything that can come from sysfs/procfs is read directly, in-process.
--
-- The few things that genuinely need an external command (SSID, local IP,
-- domain probes, container disk usage) go through spawn_async() and land in a
-- cache file, because io.popen blocks conky's single render thread -- and
-- `docker system df` alone takes 1.0s, which is a visible panel freeze.
--
-- Fork budget matters here beyond CPU: this panel is pinned to the 700MHz LP
-- E-cores specifically so it doesn't wake the compute tile, and every fork,
-- exec and D-Bus round trip works against that.
-- ─────────────────────────────────────────────────────────────────

-- Run a shell pipeline in the background, publishing to `outfile` via atomic
-- rename so a reader never sees a half-written file. os.execute() still waits
-- for the intermediate shell, but the trailing `&` makes that shell exit
-- immediately -- ~1ms, regardless of how long the real work takes.
local function spawn_async(cmd, outfile)
    os.execute(string.format("{ %s ; } >'%s.tmp' 2>/dev/null && mv -f '%s.tmp' '%s' &",
        cmd, outfile, outfile, outfile))
end

local function slurp(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local c = f:read("*all")
    f:close()
    return c
end

-- sysfs values carry a trailing newline; strip it before comparing or printing.
local function trim_ws(s)
    return s and s:match("^%s*(.-)%s*$") or nil
end

-- 1a. Power Source (AC / Battery). On AC, appends the negotiated USB-PD
-- contract -- that is the charger's ceiling, not consumption, so it tells you
-- which brick you're on and when a burst is exceeding it.
function conky_power_source()
    local f = io.open("/sys/class/power_supply/ACAD/online", "r")
    local on_ac = false
    if f then
        on_ac = (f:read("*line") or "0"):find("1") ~= nil
        f:close()
    end
    if not on_ac then return "Battery" end

    for _, port in ipairs({ "001", "002" }) do
        local pd = "/sys/class/power_supply/ucsi-source-psy-USBC000:" .. port
        local fv = io.open(pd .. "/voltage_max", "r")
        local fc = io.open(pd .. "/current_max", "r")
        if fv and fc then
            local v = (tonumber(fv:read("*all")) or 0) / 1e6
            local c = (tonumber(fc:read("*all")) or 0) / 1e6
            fv:close()
            fc:close()
            if v * c > 0 then return string.format("AC %.0fW", v * c) end
        else
            if fv then fv:close() end
            if fc then fc:close() end
        end
    end
    return "AC"
end

-- 1c. Power Draw
--
-- True system wattage comes from the RAPL "psys" domain: the charger IC
-- measures whole-board current and reports it to the SoC, so it is valid on AC
-- *and* on battery -- unlike the battery gauge, which reads 0 while plugged in.
-- The counters are root-only, so power-sampler.service publishes them here.
local PSTATS = "/run/power_stats"

local function read_power_stats()
    local f = io.open(PSTATS, "r")
    if not f then return nil end
    local line = f:read("*line")
    f:close()
    if not line then return nil end

    local t = {}
    for k, v in line:gmatch("(%w+)=([%d%.]+)") do t[k] = tonumber(v) end
    -- ts is written last, so its absence means we caught a partial write; a
    -- stale ts means the sampler died. Either way, fall back rather than lie.
    if not t.ts or math.abs(os.time() - t.ts) > 15 then return nil end
    return t
end

local function read_num(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local v = tonumber(f:read("*all"))
    f:close()
    return v
end

-- Battery draw, used only as a fallback when the sampler isn't running.
local function battery_watts()
    local b = "/sys/class/power_supply/BAT1"
    local w = read_num(b .. "/power_now")
    if w then return w / 1e6 end
    local c, v = read_num(b .. "/current_now"), read_num(b .. "/voltage_now")
    if c and v then return (c * v) / 1e12 end
    return nil
end

-- Left field: charge state and, while on battery, how long it lasts.
function conky_power_state()
    local b = "/sys/class/power_supply/BAT1"
    local f = io.open(b .. "/status", "r")
    local status = f and (f:read("*line") or "Unknown") or "Unknown"
    if f then f:close() end

    local pct = read_num(b .. "/capacity") or 0
    local code = ({ Charging = "C", Discharging = "D", Full = "F",
                    ["Not charging"] = "N" })[status] or "?"

    -- charge_now is in uAh and current_now in uA, so the ratio is hours.
    local now, cur = read_num(b .. "/charge_now"), read_num(b .. "/current_now")
    local eta
    if cur and cur > 0 and now then
        local hours
        if status == "Discharging" then
            hours = now / cur
        elseif status == "Charging" then
            local full = read_num(b .. "/charge_full")
            if full then hours = (full - now) / cur end
        end
        if hours and hours > 0 and hours < 48 then
            eta = string.format("%dh%02dm", math.floor(hours), math.floor(hours % 1 * 60))
        end
    end

    if eta then
        return string.format("%d%% %s %s", pct, code, eta)
    end
    return string.format("%d%% %s", pct, code)
end

-- Right field: measured wattage. System total first, package second.
function conky_power_draw()
    local p = read_power_stats()
    if p and p.sys then
        if p.pkg then
            return string.format("%.1fW sys  %.1f pkg", p.sys, p.pkg)
        end
        return string.format("%.1fW sys", p.sys)
    end
    if p and p.pkg then
        return string.format("%.1fW pkg", p.pkg)
    end

    local w = battery_watts()
    if w and w > 0 then return string.format("%.1fW batt", w) end
    return "n/a"
end

-- 1d. NVMe wear
--
-- SMART lives behind an admin ioctl on /dev/nvme0 (0600 root:root), so a
-- separate hourly oneshot publishes it here -- see nvme-wear.service. It is
-- deliberately NOT folded into power-sampler.service, which runs with an empty
-- capability set and PrivateDevices=yes; granting it block-device access to
-- pick up a number that moves once a month would be a bad trade.
--
-- Hourly is already heavy oversampling: percentage_used is an integer percent
-- that advances a few times a year. The point of the low rate is to leave the
-- drive in its APST low-power state rather than poking it awake.
local NVME_WEAR_FILE = "/run/nvme_wear"
local nvme_cache, nvme_cache_time = nil, 0

-- Published once a day, so re-reading more often than once a minute is waste.
local function nvme_fields()
    local now = os.time()
    if (now - nvme_cache_time) >= 60 or not nvme_cache then
        nvme_cache_time = now
        nvme_cache = {}
        local c = slurp(NVME_WEAR_FILE)
        if c then
            -- Keys contain underscores (written_gb, rate_gb_day), and %w does
            -- not match "_" in Lua patterns -- %w+ silently captured "gb".
            for k, v in c:gmatch("([%w_]+)=([%-%d%.]+)") do nvme_cache[k] = v end
        end
    end
    return nvme_cache
end

function conky_nvme_wear(field)
    local t = nvme_fields()
    if not t.used then return "" end

    if field == "tbw" then
        local gb = tonumber(t.written_gb) or 0
        if gb >= 1000 then return string.format("%.2fTB", gb / 1000) end
        return string.format("%dGB", gb)
    elseif field == "rate" then
        -- Always carry the unit, including when there is no value yet. This
        -- row has no column header, so a bare "collecting" or "—" left the
        -- reader with no way to know what the cell was even measuring.
        local r = tonumber(t.rate_gb_day)
        local span = tonumber(t.span_days) or 0
        if not r or span < 1 then return "— GB/day" end
        return string.format("%d GB/day", r)
    elseif field == "life" then
        -- Blank until percentage_used has enough resolution to project from;
        -- see the note in nvme-wear about the integer-percent coarseness.
        if not t.life_years or t.life_years == "-" then return "— yrs" end
        return string.format("~%sy", t.life_years)
    elseif field == "used" then
        return string.format("%s%% used", t.used)
    end

    -- Default: the short form for the STORAGE header.
    local spare = tonumber(t.spare)
    if spare and spare < 100 then
        return string.format("%s%% worn, spare %s%%", t.used, spare)
    end
    return string.format("%s%% worn", t.used)
end

-- Host-side write volume, from the block layer rather than the drive.
--
-- This is the counter that answers "what is my workflow doing to the SSD":
-- it is world-readable, costs one file read, updates continuously, and needs
-- no privilege at all -- so a build can be watched live. It counts what the OS
-- submitted, whereas SMART counts what the drive actually committed; the two
-- differ by write amplification, which on btrfs-over-LUKS with container
-- workloads is not small.
--
-- Resets to zero every boot, so it measures the session, not the lifetime.
-- Lifetime comes from SMART above.
local disk_stat_path
local prev_wsect, prev_uptime, disk_cache = nil, nil, {}

local function fmt_bytes(b)
    if b >= 1024 * 1024 * 1024 then return string.format("%.1fGiB", b / 1073741824) end
    if b >= 1024 * 1024 then return string.format("%.0fMiB", b / 1048576) end
    if b >= 1024 then return string.format("%.0fKiB", b / 1024) end
    return string.format("%dB", b)
end

function conky_disk_write(field)
    if disk_stat_path == nil then
        disk_stat_path = false
        for _, d in ipairs({ "nvme0n1", "nvme1n1", "sda" }) do
            local p = "/sys/block/" .. d .. "/stat"
            if slurp(p) then disk_stat_path = p break end
        end
    end
    if not disk_stat_path then return "N/A" end

    -- /proc/uptime has 10ms resolution; os.time() only has 1s, which would put
    -- up to 50% error on a rate measured over a 2s window.
    local up = tonumber((slurp("/proc/uptime") or ""):match("^([%d%.]+)"))
    local stat = slurp(disk_stat_path)
    if not stat or not up then return "N/A" end

    -- Field 7 of blk stat is sectors written, always 512-byte units.
    local n, wsect = 0, nil
    for tok in stat:gmatch("%S+") do
        n = n + 1
        if n == 7 then wsect = tonumber(tok) break end
    end
    if not wsect then return "N/A" end

    local total = wsect * 512
    if prev_wsect and up > prev_uptime then
        local dt = up - prev_uptime
        -- Only refresh on a real interval; conky calls this once per field.
        if dt >= 0.5 then
            disk_cache.rate = (wsect - prev_wsect) * 512 / dt
            prev_wsect, prev_uptime = wsect, up
        end
    else
        prev_wsect, prev_uptime = wsect, up
    end

    if field == "total" then return fmt_bytes(total) end
    if field == "rate" then
        if not disk_cache.rate then return "—" end
        return fmt_bytes(disk_cache.rate) .. "/s"
    end
    if field == "avg" then
        -- Session mean, which smooths out the spikes the live rate shows.
        if up <= 0 then return "—" end
        return fmt_bytes(total / (up / 3600)) .. "/h"
    end
    return "N/A"
end

-- 2. ZRAM Compression Stats
local function format_bytes(b)
    if b < 1024 then return string.format("%.1fB", b) end
    b = b / 1024
    if b < 1024 then return string.format("%.1fM", b) end
    b = b / 1024
    return string.format("%.1fG", b)
end

function conky_zram(field)
    local f_stat = io.open("/sys/block/zram0/mm_stat", "r")
    if not f_stat then return "N/A" end
    local content = f_stat:read("*all") or ""
    f_stat:close()

    local orig_bytes_str, compr_bytes_str = content:match("(%d+)%s+(%d+)")
    if not (orig_bytes_str and compr_bytes_str) then return "N/A" end

    local orig_b = tonumber(orig_bytes_str) or 0
    local compr_b = tonumber(compr_bytes_str) or 0

    local zram_size_b = 8589934592
    local f_size = io.open("/sys/block/zram0/disksize", "r")
    if f_size then
        local sz = tonumber(f_size:read("*line") or "")
        if sz and sz > 0 then zram_size_b = sz end
        f_size:close()
    end

    local ratio = (compr_b > 0) and (orig_b / compr_b) or 1.0

    if field == "orig" then
        return string.format("%.2fG", orig_b / 1000000000.0)
    elseif field == "compr" then
        return (compr_b >= 1073741824) and string.format("%.2fG", compr_b / 1073741824.0) or string.format("%dM", math.floor(compr_b / 1048576.0))
    elseif field == "zram" then
        return string.format("%.2fG", zram_size_b / 1073741824.0)
    elseif field == "ratio" then
        return string.format("%.1f:1", ratio)
    end

    local orig_str = string.format("%.2fG", orig_b / 1000000000.0)
    local compr_str = (compr_b >= 1073741824) and string.format("%.2fG", compr_b / 1073741824.0) or string.format("%dM", math.floor(compr_b / 1048576.0))
    local zram_str = string.format("%.2fG", zram_size_b / 1073741824.0)

    return string.format("%s:%s/%s (%.1f:1)", orig_str, compr_str, zram_str, ratio)
end

-- 3. SecureBoot Status
--
-- Cannot change without a reboot, so it is resolved once and memoized -- this
-- used to shell out to `ls` on every frame. The GUID is EFI_GLOBAL_VARIABLE,
-- fixed by the UEFI spec, so the path needs no globbing.
local secureboot_cached
function conky_secureboot()
    if secureboot_cached then return secureboot_cached end

    secureboot_cached = "False"
    local f = io.open("/sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c", "rb")
    if f then
        -- 4-byte efivar attribute header, then the one-byte value.
        local bytes = f:read(5)
        f:close()
        if bytes and #bytes >= 5 and string.byte(bytes, 5) == 1 then
            secureboot_cached = "True"
        end
    end
    return secureboot_cached
end

-- 4. USB PD Stats (Power Delivery Port 1 and Port 2)
function conky_pd(port_num)
    port_num = tostring(port_num or "1")
    if port_num == "5" then port_num = "1" end
    if port_num == "6" then port_num = "2" end

    local path = string.format("/sys/class/power_supply/ucsi-source-psy-USBC000:00%s", port_num)
    local f_online = io.open(path .. "/online", "r")
    
    if not f_online then
        local hw_num = (port_num == "1") and "5" or "6"
        local v_path = string.format("/sys/class/hwmon/hwmon%s/in0_input", hw_num)
        local c_path = string.format("/sys/class/hwmon/hwmon%s/curr1_input", hw_num)
        local fv = io.open(v_path, "r")
        local fc = io.open(c_path, "r")
        if fv and fc then
            local v = (tonumber(fv:read("*all")) or 0) / 1000000.0
            local c = (tonumber(fc:read("*all")) or 0) / 1000000.0
            fv:close()
            fc:close()
            if v > 0 or c > 0 then
                return string.format("%.1fV/%.1fA", v, c)
            end
        end
        return "Offline"
    end

    local online = f_online:read("*line") or "0"
    f_online:close()

    if online ~= "1" then
        return "Offline"
    end

    local v_max, c_max = 0.0, 0.0
    local fv = io.open(path .. "/voltage_max", "r")
    if fv then
        v_max = (tonumber(fv:read("*all")) or 0) / 1000000.0
        fv:close()
    end
    local fc = io.open(path .. "/current_max", "r")
    if fc then
        c_max = (tonumber(fc:read("*all")) or 0) / 1000000.0
        fc:close()
    end

    local watts = v_max * c_max
    if watts > 0 then
        return string.format("%.0fV/%.2fA (%.0fW)", v_max, c_max, watts)
    elseif v_max > 0 then
        return string.format("%.0fV/%.2fA", v_max, c_max)
    else
        return "Connected"
    end
end

-- 4b. Thermal Zone Sensors (AMB zone2 / PCIE zone4)
function conky_thermal(zone_num)
    zone_num = tostring(zone_num or "2")
    local path = string.format("/sys/class/thermal/thermal_zone%s/temp", zone_num)
    local f = io.open(path, "r")
    if f then
        local val = tonumber(f:read("*all"))
        f:close()
        if val then
            return string.format("%.1f°C", val / 1000.0)
        end
    end
    return "N/A"
end
-- 4b. Memory Segment Calculation (Application RAM, ZRAM, Cache, Free)
-- Called 5x per frame (twice from conky.conf, three times from the stacked bar
-- in draw_gauges), each of which used to walk all ~55 lines of /proc/meminfo
-- and re-read zram mm_stat. Compute once per second and hand out the rest.
local mem_seg_cache, mem_seg_time = nil, 0

local function compute_mem_seg()
    local meminfo = {}
    local f = io.open("/proc/meminfo", "r")
    if f then
        for line in f:lines() do
            local k, v = line:match("^([%w_]+):%s*(%d+)")
            if k and v then
                meminfo[k] = tonumber(v)
            end
            -- Everything needed is in the first handful of lines; the rest of
            -- the file is Hugepages/Vmalloc detail this panel never shows.
            if meminfo.MemTotal and meminfo.MemFree and meminfo.MemAvailable then break end
        end
        f:close()
    end

    local total = meminfo["MemTotal"] or 1
    local free = meminfo["MemFree"] or 0
    local avail = meminfo["MemAvailable"] or free

    local zram_compr_kb = 0
    local zf = io.open("/sys/block/zram0/mm_stat", "r")
    if zf then
        local line = zf:read("*line")
        zf:close()
        if line then
            local orig, compr = line:match("(%d+)%s+(%d+)")
            if compr then
                zram_compr_kb = (tonumber(compr) or 0) / 1024
            end
        end
    end

    local app_used_kb = (total - avail) - zram_compr_kb
    if app_used_kb < 0 then app_used_kb = 0 end
    local cache_kb = (total - free) - (total - avail)
    if cache_kb < 0 then cache_kb = 0 end

    local app_pct = (app_used_kb / total) * 100.0
    local zram_pct = (zram_compr_kb / total) * 100.0
    local cache_pct = (cache_kb / total) * 100.0
    local free_pct = (free / total) * 100.0

    local function fmt_size(kb)
        if kb >= 1048576 then
            return string.format("%.1fG", kb / 1048576)
        else
            return string.format("%dM", math.floor(kb / 1024))
        end
    end

    return {
        app       = string.format("%s (%.1f%%)", fmt_size(app_used_kb), app_pct),
        zram      = string.format("%s (%.1f%%)", fmt_size(zram_compr_kb), zram_pct),
        cache     = string.format("%s (%.1f%%)", fmt_size(cache_kb), cache_pct),
        free      = string.format("%s (%.1f%%)", fmt_size(free), free_pct),
        pct_app   = app_pct,
        pct_zram  = zram_pct,
        pct_cache = cache_pct,
    }
end

function conky_mem_seg(field)
    local now = os.time()
    if now ~= mem_seg_time or not mem_seg_cache then
        mem_seg_time = now
        mem_seg_cache = compute_mem_seg()
    end
    local v = mem_seg_cache[field]
    if v == nil then return "N/A" end
    return v
end

-- 4c. Cooling Fan Speed Sensor (Anchored on stable ACPI PNP0C0B:00 sensor)
--
-- hwmon numbering is assigned in probe order and shifts between boots, so the
-- index is discovered once by walking the stable PNP0C0B:00 platform path.
-- That replaces a per-frame `sh -c "cat ..."`; afterwards it is one io.open.
--
-- Deliberately NOT the asus-nb-wmi fan (hwmon named "asus", label "cpu_fan"):
-- its RPM formula is wrong on this consumer Vivobook and it reports nonsense --
-- sampled 6900, 3500, 12200, 1800 within seconds while the ACPI fan held steady
-- at ~2300. There is only one physical fan; PNP0C0B:00 is the sane reading.
local last_valid_fan_rpm = 0
local fan_path

local function resolve_fan_path()
    for i = 0, 15 do
        local p = string.format("/sys/devices/platform/PNP0C0B:00/hwmon/hwmon%d/fan1_input", i)
        local f = io.open(p, "r")
        if f then f:close() return p end
    end
    local f = io.open("/sys/class/hwmon/hwmon1/fan1_input", "r")
    if f then f:close() return "/sys/class/hwmon/hwmon1/fan1_input" end
    return nil
end

function conky_fan()
    if fan_path == nil then fan_path = resolve_fan_path() or false end
    if fan_path then
        local val = tonumber(slurp(fan_path))
        -- A fan that has spun down reads 0; anything above 7000 is a glitch, so
        -- hold the last plausible value rather than flickering.
        if val and val >= 0 and val <= 7000 then
            last_valid_fan_rpm = val
        end
    end
    return string.format("%d RPM", last_valid_fan_rpm)
end

-- 5. CPU Core Tier Stats (P:0-3, E:4-11, LP:12-13)
local P_CORES = {0, 1, 2, 3}
local E_CORES = {4, 5, 6, 7, 8, 9, 10, 11}
local LP_CORES = {12, 13}
local ALL_CORES = {0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13}

local prev_ticks = {}
local prev_c3 = {}
local prev_counters = {}
local cached_cpu_results = {}
local last_cpu_calc_time = 0

-- Note on what scaling_cur_freq actually reports: under intel_pstate in active
-- HWP mode this is an APERF/MPERF average since the CPU was last read, not the
-- HWP request and not the instantaneous clock. It is genuinely measured, but it
-- averages in idle time, so a mostly-idle core reads a few hundred MHz and
-- jitters between frames. Treat it as "average frequency over the window",
-- never as a busy frequency or a turbo ceiling.
local function get_freqs(core_list)
    local sum, n = 0, 0
    for _, c in ipairs(core_list) do
        local val = tonumber(slurp(string.format(
            "/sys/devices/system/cpu/cpu%d/cpufreq/scaling_cur_freq", c)))
        if val then
            sum = sum + val / 1000.0 -- MHz
            n = n + 1
        end
    end
    if n == 0 then return 0 end
    return sum / n
end

-- ── GPU / NPU accelerators ────────────────────────────────────
--
-- Both live on the SoC tile alongside the uncore, so their idle behaviour is
-- part of the same power story as the core C-states above.
--
-- IMPORTANT -- do not raise the sampling rate of the GPU nodes. Reading
-- gt_act_freq_mhz takes forcewake, which holds the render engine awake.
-- Measured on this machine: at conky's 0.5Hz it is free (RC6 88% whether or not
-- we read it), but in a tight loop RC6 collapses from 89% to 27%. The counters
-- are cheap; the wake-ups are not.
local gpu_dir, npu_dir, gpu_max, npu_max

local function resolve_gpu_dir()
    for i = 0, 4 do
        local d = string.format("/sys/class/drm/card%d", i)
        if slurp(d .. "/gt/gt0/rc6_residency_ms") then return d end
    end
    return false
end

local function resolve_npu_dir()
    for i = 0, 4 do
        local d = string.format("/sys/class/accel/accel%d/device", i)
        if slurp(d .. "/npu_busy_time_us") then return d end
    end
    return false
end

-- Deepest core C-state (C3_ACPI -> CC6/CC7). Reaching it is what lets the
-- package drop into a deeper PC-state, so this is the metric that actually
-- answers "is the compute tile sleeping" -- the tier utilisation figures do
-- not, since a core can be 0% busy and still never enter C3.
local function get_c3_usec(core_list)
    local total = 0
    for _, c in ipairs(core_list) do
        total = total + (tonumber(slurp(string.format(
            "/sys/devices/system/cpu/cpu%d/cpuidle/state3/time", c))) or 0)
    end
    return total
end

-- coretemp labels its inputs "Core N" where N is the topology core_id, which is
-- sparse on hybrid parts (P: 0,4,16,20  E: 8-15  LP: 32,33) and does not match
-- the Linux CPU number. Resolve label -> input path once, grouped by tier, so
-- the per-frame cost is just the reads. Neither the hwmon index nor the tempN
-- index is hardcoded; both are assigned in probe order.
local temp_paths

local function resolve_temp_paths()
    local by_core_id = {}
    for i = 0, 15 do
        local dir = string.format("/sys/class/hwmon/hwmon%d", i)
        local name = slurp(dir .. "/name")
        if name and name:match("^coretemp") then
            for n = 1, 64 do
                local label = slurp(string.format("%s/temp%d_label", dir, n))
                local core_id = label and label:match("^Core (%d+)")
                if core_id then
                    by_core_id[tonumber(core_id)] = string.format("%s/temp%d_input", dir, n)
                end
            end
            break
        end
    end

    -- Map each Linux CPU to its core_id, then to that core's sensor.
    local out = {}
    for _, tier in ipairs({ { "p", P_CORES }, { "e", E_CORES }, { "lp", LP_CORES } }) do
        local paths = {}
        for _, c in ipairs(tier[2]) do
            local core_id = tonumber(slurp(string.format(
                "/sys/devices/system/cpu/cpu%d/topology/core_id", c)))
            local p = core_id and by_core_id[core_id]
            if p then paths[#paths + 1] = p end
        end
        out[tier[1]] = paths
    end
    return out
end

-- Hottest core in the tier. Max rather than mean: one core at its limit is what
-- throttles the package, and an average would hide it.
local function get_temp(tier)
    if not temp_paths then temp_paths = resolve_temp_paths() end
    local max_v
    for _, p in ipairs(temp_paths[tier] or {}) do
        local v = tonumber(slurp(p))
        if v and (not max_v or v > max_v) then max_v = v end
    end
    if not max_v then return "N/A" end
    return string.format("%.0f°C", max_v / 1000.0)
end

-- Returns per-cpu tick tables plus the global intr/ctxt counters, which live in
-- the same file and so cost nothing extra to collect here.
local function read_cpu_ticks()
    local cpus, intr, ctxt = {}, nil, nil
    local f = io.open("/proc/stat", "r")
    if not f then return cpus end
    for line in f:lines() do
        local idx_str, user, nice, sys, idle, iow, irq, sirq, steal = line:match("^cpu(%d+)%s+(%d+)%s+(%d+)%s+(%d+)%s+(%d+)%s+(%d+)%s+(%d+)%s+(%d+)%s+(%d+)")
        if idx_str then
            local idx = tonumber(idx_str)
            local act = tonumber(user) + tonumber(nice) + tonumber(sys) + tonumber(irq) + tonumber(sirq) + tonumber(steal)
            local idl = tonumber(idle) + tonumber(iow)
            cpus[idx] = {active = act, total = act + idl}
        else
            -- "intr" is followed by the total, then a per-IRQ breakdown.
            intr = intr or tonumber(line:match("^intr%s+(%d+)"))
            ctxt = ctxt or tonumber(line:match("^ctxt%s+(%d+)"))
        end
    end
    f:close()
    return cpus, intr, ctxt
end

local function update_cpu_stats()
    local now = os.time()
    if (now - last_cpu_calc_time) < 1 and next(cached_cpu_results) ~= nil then
        return cached_cpu_results
    end

    local now_ticks, intr, ctxt = read_cpu_ticks()
    local utils = {}
    local have_prev = next(prev_ticks) ~= nil

    for idx, curr in pairs(now_ticks) do
        if prev_ticks[idx] then
            local prev = prev_ticks[idx]
            local d_act = curr.active - prev.active
            local d_tot = curr.total - prev.total
            utils[idx] = (d_tot > 0) and ((d_act / d_tot) * 100.0) or 0.0
        else
            utils[idx] = 0.0
        end
    end

    -- Elapsed wall time, derived from cpu0's jiffy delta rather than os.time().
    -- os.time() has 1-second granularity, which would put a ±50% error on a 2s
    -- window; USER_HZ is 100, so this is exact and costs nothing extra.
    local elapsed_usec = 0
    if have_prev and prev_ticks[0] and now_ticks[0] then
        elapsed_usec = (now_ticks[0].total - prev_ticks[0].total) * 10000
    end

    local function avg_util(core_list)
        local sum = 0
        for _, c in ipairs(core_list) do
            sum = sum + (utils[c] or 0.0)
        end
        return (#core_list > 0) and (sum / #core_list) or 0.0
    end

    -- C3 residency as a share of the tier's total core-time in the window.
    local function c3_pct(tier_key, core_list)
        local total = get_c3_usec(core_list)
        local prev = prev_c3[tier_key]
        prev_c3[tier_key] = total
        if not prev or elapsed_usec <= 0 then return nil end
        local pct = (total - prev) / (elapsed_usec * #core_list) * 100.0
        -- The counter only advances when a core *exits* the state, so a core
        -- that slept across several windows dumps all of it into one frame and
        -- can read over 100%. Clamp rather than print an impossible number.
        if pct > 100.0 then return 100.0 elseif pct < 0.0 then return 0.0 end
        return pct
    end

    local function fmt_pct(v)
        if v == nil then return "—" end
        return string.format("%.1f%%", v)
    end

    local function rate(curr, key)
        local prev = prev_counters[key]
        prev_counters[key] = curr
        if not curr or not prev or elapsed_usec <= 0 then return "—" end
        return string.format("%.0f/s", (curr - prev) / (elapsed_usec / 1e6))
    end

    -- GPU: RC6 is a cumulative ms counter, so it needs the same delta/clamp
    -- treatment as the core C-states. gt_act_freq_mhz is the frequency the GPU
    -- is actually running at; gt_cur_freq_mhz is only the request, so it reads
    -- nonzero even when the GPU is parked. Report the former.
    if gpu_dir == nil then gpu_dir = resolve_gpu_dir() end
    local gpu_freq, gpu_busy = "N/A", "—"
    if gpu_dir then
        -- Max is fixed silicon, so pair it with the live value for scale.
        gpu_max = gpu_max or tonumber(slurp(gpu_dir .. "/gt_RP0_freq_mhz"))
        local mhz = tonumber(slurp(gpu_dir .. "/gt_act_freq_mhz"))
        if mhz and gpu_max then
            gpu_freq = string.format("%d/%dMHz", mhz, gpu_max)
        elseif mhz then
            gpu_freq = string.format("%dMHz", mhz)
        end
        local total = tonumber(slurp(gpu_dir .. "/gt/gt0/rc6_residency_ms"))
        local prev = prev_c3.gpu
        prev_c3.gpu = total
        if total and prev and elapsed_usec > 0 then
            -- RC6 is an idle counter in ms; the window is in us. Report the
            -- complement so this column reads the same way as the NPU's busy
            -- figure sitting next to it.
            local idle = (total - prev) * 1000 / elapsed_usec * 100.0
            local pct = 100.0 - idle
            if pct > 100.0 then pct = 100.0 elseif pct < 0.0 then pct = 0.0 end
            gpu_busy = string.format("%.1f%%", pct)
        end
    end

    -- NPU: when runtime-suspended the driver reports 0MHz rather than resuming
    -- the device (verified: repeated reads leave it in D3hot), so print the
    -- power state instead of a misleading zero.
    if npu_dir == nil then npu_dir = resolve_npu_dir() end
    local npu_freq, npu_busy = "N/A", "—"
    if npu_dir then
        npu_max = npu_max or tonumber(slurp(npu_dir .. "/npu_max_frequency_mhz"))
        local status = trim_ws(slurp(npu_dir .. "/power/runtime_status"))
        local mhz = tonumber(slurp(npu_dir .. "/npu_current_frequency_mhz"))
        local cur = (status == "suspended" or not mhz or mhz == 0) and "—" or tostring(mhz)
        npu_freq = npu_max and string.format("%s/%dMHz", cur, npu_max) or (cur .. "MHz")
        local total = tonumber(slurp(npu_dir .. "/npu_busy_time_us"))
        local prev = prev_c3.npu
        prev_c3.npu = total
        if total and prev and elapsed_usec > 0 then
            local pct = (total - prev) / elapsed_usec * 100.0
            if pct > 100.0 then pct = 100.0 elseif pct < 0.0 then pct = 0.0 end
            npu_busy = string.format("%.1f%%", pct)
        end
    end

    -- The graphics RAPL slice is already sampled by power-sampler.service, so
    -- reuse it rather than opening another counter.
    local pstats = read_power_stats()
    local gpu_watt = (pstats and pstats.gfx) and string.format("%.2fW", pstats.gfx) or "—"

    cached_cpu_results = {
        gpu_freq = gpu_freq,
        gpu_busy = gpu_busy,
        gpu_watt = gpu_watt,
        -- Raw numbers for ${lua_bar}, which needs a value rather than a string.
        p_util_n  = avg_util(P_CORES),
        e_util_n  = avg_util(E_CORES),
        lp_util_n = avg_util(LP_CORES),
        -- Whole-package figure. This is the unweighted mean over 14
        -- heterogeneous cores, so it necessarily under-reads on a hybrid part:
        -- all four P-cores pegged is only ~29%. The per-tier bars above exist
        -- precisely because this number alone is misleading.
        total_util = string.format("%.0f%%", avg_util(ALL_CORES)),
        npu_freq = npu_freq,
        npu_busy = npu_busy,
        p_util  = string.format("%.1f%%", avg_util(P_CORES)),
        p_avg   = string.format("%.0fMHz", get_freqs(P_CORES)),
        p_idle  = fmt_pct(c3_pct("p", P_CORES)),
        p_temp  = get_temp("p"),
        e_util  = string.format("%.1f%%", avg_util(E_CORES)),
        e_avg   = string.format("%.0fMHz", get_freqs(E_CORES)),
        e_idle  = fmt_pct(c3_pct("e", E_CORES)),
        e_temp  = get_temp("e"),
        lp_util = string.format("%.1f%%", avg_util(LP_CORES)),
        lp_avg  = string.format("%.0fMHz", get_freqs(LP_CORES)),
        lp_idle = fmt_pct(c3_pct("lp", LP_CORES)),
        lp_temp = get_temp("lp"),
        intr    = rate(intr, "intr"),
        ctxt    = rate(ctxt, "ctxt"),
    }
    prev_ticks = now_ticks
    last_cpu_calc_time = now
    return cached_cpu_results
end

function conky_cpu_stat(cmd)
    local stats = update_cpu_stats()
    return stats[cmd] or "N/A"
end

-- ${lua_bar} needs a bare number, not a formatted string. Shares the same
-- cached pass as everything else, so a bar costs no extra reads.
function conky_cpu_tier_pct(tier)
    local stats = update_cpu_stats()
    return stats[(tier or "p") .. "_util_n"] or 0
end

-- 5b. Governor / EPP / platform profile / throttle time.
--
-- These only move when a power profile is switched, so a 5s cache is plenty.
-- The throttle figure is cumulative since boot: package_throttle_total_time_ms
-- is the honest answer to "am I thermally limited" -- a large *count* with a
-- tiny total time means brief PROCHOT blips, not sustained throttling.
local cpu_state_cache, cpu_state_time = nil, 0

function conky_cpu_state(field)
    local now = os.time()
    if (now - cpu_state_time) >= 5 or not cpu_state_cache then
        cpu_state_time = now
        local cpu0 = "/sys/devices/system/cpu/cpu0"
        local thr = tonumber(slurp(cpu0 .. "/thermal_throttle/package_throttle_total_time_ms"))
        cpu_state_cache = {
            gov     = trim_ws(slurp(cpu0 .. "/cpufreq/scaling_governor")) or "N/A",
            epp     = trim_ws(slurp(cpu0 .. "/cpufreq/energy_performance_preference")) or "N/A",
            profile = trim_ws(slurp("/sys/firmware/acpi/platform_profile")) or "N/A",
            -- Sub-second totals stay in ms; anything longer is easier to read
            -- as seconds, and a nonzero value is the thing worth noticing.
            thr     = thr and (thr < 1000 and string.format("%dms", thr)
                                          or string.format("%.1fs", thr / 1000)) or "N/A",
        }
    end
    return cpu_state_cache[field] or "N/A"
end

-- 6. Micro JSON Parser & Cache Reader for GCP, Domain & Container stats
local function read_json_file(filepath)
    local f = io.open(filepath, "r")
    if not f then return nil end
    local content = f:read("*all")
    f:close()
    return content
end

-- GCP Stats Reader
--
-- gcp_conky.conf contains 52 ${lua conky_gcp_stat ...} calls. Each one used to
-- re-open and re-scan the whole cache file, and the cr_* branch additionally
-- re-split it into service blocks -- 52 opens and ~90 full-string scans per
-- frame for a file that only changes once a minute. Both are now done once and
-- shared across the frame.
local gcp_content, gcp_blocks, gcp_read_time = nil, nil, 0

local function gcp_data()
    local now = os.time()
    if now ~= gcp_read_time then
        gcp_read_time = now
        gcp_content = read_json_file("/tmp/gcp_conky_cache.json")
        gcp_blocks = nil
    end
    if gcp_content and not gcp_blocks then
        gcp_blocks = {}
        for block in gcp_content:gmatch('{([^}]+)}') do
            if block:find('"name"') and (block:find('"scale"') or block:find('"status"')) then
                gcp_blocks[#gcp_blocks + 1] = block
            end
        end
    end
    return gcp_content, gcp_blocks
end

function conky_gcp_stat(key)
    local content, blocks = gcp_data()
    if not content then return "N/A" end

    if key == "errors" then
        local v = content:match('"errors_today"%s*:%s*(%d+)')
        return v or "0"
    elseif key == "fetch_time" then
        local v = content:match('"fetch_time"%s*:%s*"([^"]+)"')
        return v or "N/A"
    elseif key == "billing_info" then
        local v = content:match('"billing"%s*:%s*"([^"]+)"')
        return v or "Active"
    elseif key:find("^cost_") then
        local cost_key = key:sub(6) -- e.g. last_day, mtd, est_month, last_month -> map to JSON key
        if cost_key == "est" then cost_key = "est_month" end
        local v = content:match('"' .. cost_key .. '"%s*:%s*"([^"]+)"')
        if v then
            v = v:gsub("\\u20b9", "₹"):gsub("\\u00a0", " ")
            return v
        end
        return "N/A"
    elseif key == "vm_status" then
        local v = content:match('"vm"%s*:%s*{[^}]*"status"%s*:%s*"([^"]+)"')
        return v or "N/A"
    elseif key == "vm_info" then
        local vm_type = content:match('"vm"%s*:%s*{[^}]*"type"%s*:%s*"([^"]+)"')
        local vm_zone = content:match('"vm"%s*:%s*{[^}]*"zone"%s*:%s*"([^"]+)"')
        if vm_type and vm_zone then
            return string.format("%s (%s)", vm_type, vm_zone)
        end
        return "N/A"
    elseif key == "db_status" then
        local v = content:match('"db"%s*:%s*{[^}]*"status"%s*:%s*"([^"]+)"')
        return v or "N/A"
    elseif key == "db_info" then
        local ver = content:match('"db"%s*:%s*{[^}]*"version"%s*:%s*"([^"]+)"')
        return ver or "N/A"
    elseif key:find("^cr_") then
        local field, idx_str = key:match("^cr_([a-z_]+)_(%d+)$")
        if not field then
            local idx = tonumber(key:sub(4))
            if idx then field = "inst"; idx_str = tostring(idx) end
        end

        local idx = tonumber(idx_str)
        -- Blocks are pre-split once per frame by gcp_data(); index directly
        -- instead of re-scanning the whole document for every cr_* field.
        local block = idx and blocks and blocks[idx + 1]
        if block then
            if field == "st" or field == "status" then
                local st = block:match('"status"%s*:%s*"([^"]+)"') or "UNKNOWN"
                return (st == "READY") and "" or ""
            elseif field == "inst" or field == "scale" then
                local scale = block:match('"scale"%s*:%s*"([^"]+)"')
                if scale and scale:find("/") then return scale end
                local act = block:match('"active_instances"%s*:%s*(%d+)') or "0"
                local max_s = (scale and scale:match("%-(%w+)$")) or "5"
                return string.format("%s/%s", act, max_s)
            elseif field == "lat" or field == "latency" then
                return block:match('"latency"%s*:%s*"([^"]+)"') or "N/A"
            elseif field == "avail" or field == "availability" then
                local av = block:match('"availability"%s*:%s*"([^"]+)"') or "1.00"
                if av == "100.0%" then av = "1.00" end
                return av
            elseif field == "req" or field == "req_min" then
                return block:match('"req_min"%s*:%s*"([^"]+)"') or "0/m"
            end
        end
        return "N/A"
    elseif key:find("^[vmsql]+_") then -- vm_cpu, vm_mem, vm_disk, sql_cpu, sql_mem, sql_disk
        local v = content:match('"' .. key .. '"%s*:%s*"([^"]+)"')
        return v or "N/A"
    end
    return "N/A"
end

-- Domain Uptime Prober in Pure Lua (Randomized 10s-30s intervals)
local domain_cache = {}
local next_domain_check_time = 0
local last_domain_parse = 0
math.randomseed(os.time())

local function get_configured_domains()
    local home = os.getenv("HOME") or "/tmp"
    local config_file = home .. "/.config/conky/config.json"
    local content = read_json_file(config_file)
    if content then
        local domains = {}
        for block in content:gmatch('{([^}]+)}') do
            local k = block:match('"key"%s*:%s*"([^"]+)"')
            local u = block:match('"url"%s*:%s*"([^"]+)"')
            if k and u then
                domains[k] = u
            end
        end
        if next(domains) ~= nil then return domains end
    end
    return {
        electronicwings = "https://www.electronicwings.com",
        ewskills        = "https://www.ewskills.com",
        ewsim           = "https://ewsim.io"
    }
end

-- Probes run in a detached background job and publish to this file; conky only
-- ever reads it. Previously each refresh ran three curls inline, and with
-- `-m 6` a single unreachable domain could freeze the entire panel for 18
-- seconds -- exactly when you most want the panel to keep updating.
local DOMAIN_CACHE_FILE = "/tmp/conky_domains"

local function check_domains_lua()
    local now = os.time()

    if now >= next_domain_check_time then
        local ua = "Mozilla/5.0 (X11; Fedora; Linux x86_64; rv:128.0) Gecko/20100101 Firefox/128.0"
        local parts = {}
        for key, url in pairs(get_configured_domains()) do
            -- The `&` inside makes the three probes run concurrently, so the
            -- whole refresh finishes in one round trip rather than three.
            parts[#parts + 1] = string.format(
                "curl -s -o /dev/null -w '%s %%{http_code} %%{time_total}\\n' -L -A '%s' --connect-timeout 4 -m 6 '%s' &",
                key, ua, url)
        end
        parts[#parts + 1] = "wait"
        spawn_async(table.concat(parts, " "), DOMAIN_CACHE_FILE)

        -- Randomised so the three sites aren't hit on a perfectly regular beat.
        -- Widened from 10-30s: at 10s this was ~8600 requests/day against
        -- production, which is monitoring traffic, not a desktop widget's job.
        next_domain_check_time = now + math.random(30, 60)
    end

    -- Three ${lua conky_domain_stat} calls land per frame; parse the file once
    -- for all of them rather than once each.
    if now ~= last_domain_parse then
        last_domain_parse = now
        local content = slurp(DOMAIN_CACHE_FILE)
        if content then
            for key, code, t_sec in content:gmatch("(%S+)%s+(%d+)%s+([%d%.]+)") do
                local c = tonumber(code) or 0
                local lat = math.floor((tonumber(t_sec) or 0) * 1000)
                domain_cache[key] = string.format("%s (%d / %dms)",
                    (c >= 200 and c < 400) and "UP" or "DOWN", c, lat)
            end
        end
    end
    return domain_cache
end

function conky_domain_stat(domain_key)
    local cache = check_domains_lua()
    return cache[domain_key] or "N/A"
end

-- Container Stats Reader (Podman / Docker) - 30 minute cache to prevent disk I/O churn
local DOCKER_DF_FILE = "/tmp/conky_docker_df"
local PODMAN_DF_FILE = "/tmp/conky_podman_df"
local container_cache = {}
local last_container_spawn = 0
local last_container_parse = 0

local function fetch_container_stats_lua()
    local now = os.time()
    -- Two guards, not one: the expensive `system df` still only runs every 30
    -- minutes, but the cheap re-read of its output runs every 60s so the panel
    -- picks up a refresh in the same half hour it was requested, instead of
    -- always showing the previous cycle's numbers.
    if (now - last_container_parse) < 60 and next(container_cache) ~= nil then
        return container_cache
    end
    last_container_parse = now

    -- Query docker system df and podman system df directly in pure Lua
    local function parse_bytes_lua(sz_str, unit)
        local val = tonumber(sz_str) or 0
        local mult = 1
        unit = (unit or ""):upper()
        if unit == "KB" then mult = 1024
        elseif unit == "MB" then mult = 1024 * 1024
        elseif unit == "GB" then mult = 1024 * 1024 * 1024
        elseif unit == "TB" then mult = 1024 * 1024 * 1024 * 1024 end
        return val * mult
    end

    -- Single-letter suffix: four aligned columns do not fit at 49 chars with
    -- "GB"/"MB", and the unit is unambiguous at these magnitudes.
    local function fmt_bytes_lua(b)
        if b >= (1024 * 1024 * 1024) then
            return string.format("%.1fG", b / (1024 * 1024 * 1024))
        elseif b >= (1024 * 1024) then
            return string.format("%.1fM", b / (1024 * 1024))
        else
            return string.format("%.1fK", b / 1024)
        end
    end

    local function parse_engine_df(content)
        if not content or content == "" then
            return "0B - I: 0B, BC: 0B, VL: 0B"
        end

        local img_b, bc_b, vol_b, cnt_b = 0, 0, 0, 0
        for line in content:gmatch("[^\r\n]+") do
            if not line:find("^TYPE") then
                local sz_val, unit = line:match("%s+([%d%.]+)%s*([KMGT]?B)%s+[%d%.]+")
                if not sz_val then
                    sz_val, unit = line:match("%s+([%d%.]+)%s*([KMGT]?B)")
                end
                if sz_val and unit then
                    local b = parse_bytes_lua(sz_val, unit)
                    if line:find("^Images") then
                        img_b = img_b + b
                    elseif line:find("^Build Cache") then
                        bc_b = bc_b + b
                    elseif line:find("^Local Volumes") or line:find("^Volumes") then
                        vol_b = vol_b + b
                    elseif line:find("^Containers") then
                        cnt_b = cnt_b + b
                    end
                end
            end
        end

        local total = img_b + bc_b + vol_b + cnt_b
        return {
            total_b = total,
            total = fmt_bytes_lua(total),
            img   = fmt_bytes_lua(img_b),
            bc    = fmt_bytes_lua(bc_b),
            vol   = fmt_bytes_lua(vol_b),
        }
    end

    -- Measured on this host: `docker system df` 1062ms, `podman system df`
    -- 692ms. Run inline that was a 1.75s panel freeze every 30 minutes, so
    -- both now refresh in the background and conky reads the results.
    if (now - last_container_spawn) >= 1800 then
        last_container_spawn = now
        spawn_async("docker system df", DOCKER_DF_FILE)
        spawn_async("podman system df || flatpak-spawn --host podman system df", PODMAN_DF_FILE)
    end

    container_cache = {
        docker = parse_engine_df(slurp(DOCKER_DF_FILE)),
        podman = parse_engine_df(slurp(PODMAN_DF_FILE)),
    }
    return container_cache
end

-- Filesystem size for the "% of disk" figure. A partition does not resize
-- under us, so this is resolved once per conky start -- one fork at startup,
-- none thereafter. Lua has no statvfs, and no sysfs node reports the
-- *filesystem* size (/sys/block/.../size is the whole device, which would
-- understate the share badly on a 512G drive holding a 324G filesystem).
local fs_total_b

local function get_fs_total()
    if fs_total_b == nil then
        fs_total_b = false
        local ph = io.popen("df -B1 --output=size /sysroot 2>/dev/null | tail -1")
        if ph then
            local v = tonumber((ph:read("*all") or ""):match("(%d+)"))
            ph:close()
            if v and v > 0 then fs_total_b = v end
        end
    end
    return fs_total_b
end

-- Docker and Podman keep separate stores, so their totals sum cleanly.
function conky_container_total()
    local stats = fetch_container_stats_lua()
    local b = ((stats.docker or {}).total_b or 0) + ((stats.podman or {}).total_b or 0)
    if b <= 0 then return "" end
    local gb = b / (1024 * 1024 * 1024)
    local fs = get_fs_total()
    if fs then
        return string.format("%.1fG · %.0f%% of disk", gb, b / fs * 100)
    end
    return string.format("%.1fG total", gb)
end

-- ${lua conky_container_stat docker img} -- engine, then which figure.
-- Defaults to the total so a bare call still means something.
function conky_container_stat(engine, field)
    local stats = fetch_container_stats_lua()
    local e = stats[engine]
    if not e then return "0" end
    return e[field or "total"] or "0"
end

-- WiFi Stats Reader (IP / SSID / Signal)
--
-- This was three io.popen pipelines (~14 forks) every 5s, two of them nmcli.
-- nmcli costs ~11ms each and, worse, is a D-Bus client: it wakes
-- NetworkManager, which is *not* pinned to the LP cores, so each call dragged
-- the compute tile out of idle. `iw` talks netlink directly and `ip` is ~1ms;
-- both together are one fork and 1ms, and neither wakes another daemon.
local WIFI_IFACE = "wlp2s0"
local wifi_cache = {}
local last_wifi_fetch_time = 0

-- NetworkManager's own dBm->percent curve, so the number matches what the
-- applet shows: -30dBm and better is 100%, -90 and worse is 0%.
local function dbm_to_pct(dbm)
    local pct = math.floor((dbm + 90) * 100 / 60 + 0.5)
    if pct > 100 then return 100 elseif pct < 0 then return 0 end
    return pct
end

local function fetch_wifi_stats_lua()
    local now = os.time()
    if (now - last_wifi_fetch_time) < 10 and next(wifi_cache) ~= nil then
        return wifi_cache
    end

    local out = ""
    local p = io.popen(string.format(
        "ip -4 -o addr show %s 2>/dev/null; iw dev %s link 2>/dev/null", WIFI_IFACE, WIFI_IFACE))
    if p then
        out = p:read("*all") or ""
        p:close()
    end

    local ssid = out:match("SSID:%s*([^\n]+)")
    local dbm  = tonumber(out:match("signal:%s*(%-?%d+)%s*dBm"))
    wifi_cache = {
        ip     = out:match("inet%s+([%d%.]+)") or "N/A",
        ssid   = ssid and ssid:match("^%s*(.-)%s*$") or "Disconnected",
        signal = dbm and string.format("%d%%", dbm_to_pct(dbm)) or "N/A",
    }
    last_wifi_fetch_time = now
    return wifi_cache
end

function conky_wifi_stat(key)
    local stats = fetch_wifi_stats_lua()
    return stats[key] or "N/A"
end
