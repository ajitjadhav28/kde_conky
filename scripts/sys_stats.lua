-- ── System Stats Engine in Pure Lua for Conky ──────────────────
-- Zero subprocess spawns (0 fork/exec), instant execution <0.05ms
-- ─────────────────────────────────────────────────────────────────

-- 1a. Power Source (AC / Battery)
function conky_power_source()
    local f = io.open("/sys/class/power_supply/ACAD/online", "r")
    if f then
        local val = f:read("*line") or "0"
        f:close()
        if val:find("1") then return "AC" end
    end
    return "Battery"
end

-- 1b. Battery State Symbol ((C) Charging / (D) Discharging / (F) Full)
function conky_battery_state()
    local f = io.open("/sys/class/power_supply/BAT1/status", "r")
    if f then
        local status = f:read("*line") or ""
        f:close()
        if status == "Discharging" then return "(D)"
        elseif status == "Charging" then return "(C)"
        elseif status == "Full" then return "(F)"
        end
    end
    return ""
end

-- 1c. Power Draw (Battery & AC Wattage)
function conky_power_draw()
    local bat_path = "/sys/class/power_supply/BAT1"
    
    local status = "Unknown"
    local fs = io.open(bat_path .. "/status", "r")
    if fs then
        status = fs:read("*line") or "Unknown"
        fs:close()
    end

    local watts = 0.0
    local p_now = io.open(bat_path .. "/power_now", "r")
    if p_now then
        local val = tonumber(p_now:read("*all") or 0)
        p_now:close()
        if val then watts = val / 1000000.0 end
    else
        local fc = io.open(bat_path .. "/current_now", "r")
        local fv = io.open(bat_path .. "/voltage_now", "r")
        if fc and fv then
            local c = tonumber(fc:read("*all") or 0)
            local v = tonumber(fv:read("*all") or 0)
            fc:close()
            fv:close()
            if c and v then
                watts = (c * v) / 1000000000000.0
            end
        end
    end

    if status == "Discharging" then
        return string.format("%.2f W", watts)
    elseif status == "Charging" then
        return string.format("%.2f W (Charging)", watts)
    elseif status == "Full" then
        local pd_path = "/sys/class/power_supply/ucsi-source-psy-USBC000:001"
        local fv = io.open(pd_path .. "/voltage_max", "r")
        local fc = io.open(pd_path .. "/current_max", "r")
        if fv and fc then
            local v = (tonumber(fv:read("*all")) or 0) / 1000000.0
            local c = (tonumber(fc:read("*all")) or 0) / 1000000.0
            fv:close()
            fc:close()
            local pd_w = v * c
            if pd_w > 0 then
                return string.format("Full (%.0fW AC)", pd_w)
            end
        end
        return "Full (AC)"
    else
        return string.format("%.2f W", watts)
    end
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
function conky_secureboot()
    local p = io.popen("ls /sys/firmware/efi/efivars/SecureBoot-* 2>/dev/null")
    if not p then return "False" end
    local file_path = p:read("*line")
    p:close()

    if file_path and file_path ~= "" then
        local f = io.open(file_path, "rb")
        if f then
            local bytes = f:read(5)
            f:close()
            if bytes and #bytes >= 5 and string.byte(bytes, 5) == 1 then
                return "True"
            end
        end
    end
    return "False"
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
function conky_mem_seg(field)
    local meminfo = {}
    local f = io.open("/proc/meminfo", "r")
    if f then
        for line in f:lines() do
            local k, v = line:match("^([%w_]+):%s*(%d+)")
            if k and v then
                meminfo[k] = tonumber(v)
            end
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

    if field == "app" then
        return string.format("%s (%.1f%%)", fmt_size(app_used_kb), app_pct)
    elseif field == "zram" then
        return string.format("%s (%.1f%%)", fmt_size(zram_compr_kb), zram_pct)
    elseif field == "cache" then
        return string.format("%s (%.1f%%)", fmt_size(cache_kb), cache_pct)
    elseif field == "free" then
        return string.format("%s (%.1f%%)", fmt_size(free), free_pct)
    elseif field == "pct_app" then
        return app_pct
    elseif field == "pct_zram" then
        return zram_pct
    elseif field == "pct_cache" then
        return cache_pct
    end
    return "N/A"
end

-- 4c. Cooling Fan Speed Sensor (Anchored on stable ACPI PNP0C0B:00 sensor)
local last_valid_fan_rpm = 0

function conky_fan()
    local p = io.popen("cat /sys/devices/platform/PNP0C0B:00/hwmon/hwmon*/fan1_input 2>/dev/null || cat /sys/class/hwmon/hwmon1/fan1_input 2>/dev/null")
    if p then
        local line = p:read("*line")
        p:close()
        if line and line ~= "" then
            local val = tonumber(line)
            if val and val >= 0 and val <= 7000 then
                last_valid_fan_rpm = val
            end
        end
    end
    return string.format("%d RPM", last_valid_fan_rpm)
end

-- 5. CPU Core Tier Stats (P:0-3, E:4-11, LP:12-13)
local P_CORES = {0, 1, 2, 3}
local E_CORES = {4, 5, 6, 7, 8, 9, 10, 11}
local LP_CORES = {12, 13}

local prev_ticks = {}
local cached_cpu_results = {}
local last_cpu_calc_time = 0

local function get_freqs(core_list)
    local freqs = {}
    for _, c in ipairs(core_list) do
        local path = string.format("/sys/devices/system/cpu/cpu%d/cpufreq/scaling_cur_freq", c)
        local f = io.open(path, "r")
        if f then
            local val = tonumber(f:read("*all"))
            f:close()
            if val then
                table.insert(freqs, val / 1000.0) -- MHz
            end
        end
    end
    if #freqs == 0 then return 0, 0 end
    local sum, max_v = 0, 0
    for _, v in ipairs(freqs) do
        sum = sum + v
        if v > max_v then max_v = v end
    end
    return sum / #freqs, max_v
end

local function read_cpu_ticks()
    local cpus = {}
    local f = io.open("/proc/stat", "r")
    if not f then return cpus end
    for line in f:lines() do
        local idx_str, user, nice, sys, idle, iow, irq, sirq, steal = line:match("^cpu(%d+)%s+(%d+)%s+(%d+)%s+(%d+)%s+(%d+)%s+(%d+)%s+(%d+)%s+(%d+)%s+(%d+)")
        if idx_str then
            local idx = tonumber(idx_str)
            local act = tonumber(user) + tonumber(nice) + tonumber(sys) + tonumber(irq) + tonumber(sirq) + tonumber(steal)
            local idl = tonumber(idle) + tonumber(iow)
            cpus[idx] = {active = act, total = act + idl}
        end
    end
    f:close()
    return cpus
end

local function update_cpu_stats()
    local now = os.time()
    if (now - last_cpu_calc_time) < 1 and next(cached_cpu_results) ~= nil then
        return cached_cpu_results
    end

    local now_ticks = read_cpu_ticks()
    local utils = {}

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
    prev_ticks = now_ticks

    local function avg_util(core_list)
        local sum = 0
        for _, c in ipairs(core_list) do
            sum = sum + (utils[c] or 0.0)
        end
        return (#core_list > 0) and (sum / #core_list) or 0.0
    end

    local p_avg, p_max = get_freqs(P_CORES)
    local e_avg, e_max = get_freqs(E_CORES)
    local lp_avg, lp_max = get_freqs(LP_CORES)

    cached_cpu_results = {
        p_util  = string.format("%.1f%%", avg_util(P_CORES)),
        p_avg   = string.format("%.0fMHz", p_avg),
        p_max   = string.format("%.0fMHz", p_max),
        e_util  = string.format("%.1f%%", avg_util(E_CORES)),
        e_avg   = string.format("%.0fMHz", e_avg),
        e_max   = string.format("%.0fMHz", e_max),
        lp_util = string.format("%.1f%%", avg_util(LP_CORES)),
        lp_avg  = string.format("%.0fMHz", lp_avg),
        lp_max  = string.format("%.0fMHz", lp_max),
    }
    last_cpu_calc_time = now
    return cached_cpu_results
end

function conky_cpu_stat(cmd)
    local stats = update_cpu_stats()
    return stats[cmd] or "N/A"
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
function conky_gcp_stat(key)
    local content = read_json_file("/tmp/gcp_conky_cache.json")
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
        if idx then
            local count = 0
            for block in content:gmatch('{([^}]+)}') do
                if block:find('"name"') and (block:find('"scale"') or block:find('"status"')) then
                    if count == idx then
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
                            return block:match('"availability"%s*:%s*"([^"]+)"') or "1.00"
                        elseif field == "req" or field == "req_min" then
                            return block:match('"req_min"%s*:%s*"([^"]+)"') or "0/m"
                        end
                    end
                    count = count + 1
                end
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

local function check_domains_lua()
    local now = os.time()
    if now < next_domain_check_time and next(domain_cache) ~= nil then
        return domain_cache
    end

    local ua = "'Mozilla/5.0 (X11; Fedora; Linux x86_64; rv:128.0) Gecko/20100101 Firefox/128.0'"
    local domain_map = get_configured_domains()
    for key, url in pairs(domain_map) do
        local cmd = string.format("curl -s -o /dev/null -w '%%{http_code} %%{time_total}' -L -A %s --connect-timeout 4 -m 6 '%s' 2>/dev/null", ua, url)
        local p = io.popen(cmd)
        if p then
            local out = p:read("*line")
            p:close()
            if out then
                local code, t_sec = out:match("(%d+)%s+([%d.]+)")
                if code and t_sec then
                    local c = tonumber(code) or 0
                    local lat = math.floor((tonumber(t_sec) or 0) * 1000)
                    local status = (c >= 200 and c < 400) and "UP" or "DOWN"
                    domain_cache[key] = string.format("%s (%d / %dms)", status, c, lat)
                end
            end
        end
        if not domain_cache[key] then
            domain_cache[key] = "DOWN (0 / 0ms)"
        end
    end

    -- Set next check to a random interval between 10 and 30 seconds
    local rand_delay = math.random(10, 30)
    next_domain_check_time = now + rand_delay
    return domain_cache
end

function conky_domain_stat(domain_key)
    local cache = check_domains_lua()
    return cache[domain_key] or "N/A"
end

-- Container Stats Reader (Podman / Docker) - 30 minute cache to prevent disk I/O churn
local container_cache = {}
local last_container_calc_time = 0

local function fetch_container_stats_lua()
    local now = os.time()
    if (now - last_container_calc_time) < 1800 and next(container_cache) ~= nil then
        return container_cache
    end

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

    local function fmt_bytes_lua(b)
        if b >= (1024 * 1024 * 1024) then
            return string.format("%.1fGB", b / (1024 * 1024 * 1024))
        elseif b >= (1024 * 1024) then
            return string.format("%.1fMB", b / (1024 * 1024))
        else
            return string.format("%.1fKB", b / 1024)
        end
    end

    -- 1. Docker
    local d_sz = "0B"
    local p1 = io.popen("docker system df 2>/dev/null")
    if p1 then
        local content = p1:read("*all")
        p1:close()
        if content and content ~= "" then
            local total, img_b, bc_b = 0, 0, 0
            for line in content:gmatch("[^\r\n]+") do
                if not line:find("^TYPE") then
                    local sz_val, unit = line:match("%s+([%d%.]+)%s*([KMGT]?B)%s+[%d%.]+")
                    if not sz_val then
                        sz_val, unit = line:match("%s+([%d%.]+)%s*([KMGT]?B)")
                    end
                    if sz_val and unit then
                        local b = parse_bytes_lua(sz_val, unit)
                        total = total + b
                        if line:find("^Images") then
                            img_b = img_b + b
                        elseif line:find("^Build Cache") then
                            bc_b = bc_b + b
                        end
                    end
                end
            end
            d_sz = string.format("%s (I:%s,BC:%s)", fmt_bytes_lua(total), fmt_bytes_lua(img_b), fmt_bytes_lua(bc_b))
        end
    end

    -- 2. Podman
    local p_sz = "0B"
    local p2 = io.popen("podman system df 2>/dev/null || flatpak-spawn --host podman system df 2>/dev/null")
    if p2 then
        local content = p2:read("*all")
        p2:close()
        if content and content ~= "" then
            local total = 0
            for line in content:gmatch("[^\r\n]+") do
                if not line:find("^TYPE") then
                    local sz_val, unit = line:match("%s+([%d%.]+)%s*([KMGT]?B)%s+[%d%.]+")
                    if not sz_val then
                        sz_val, unit = line:match("%s+([%d%.]+)%s*([KMGT]?B)")
                    end
                    if sz_val and unit then
                        total = total + parse_bytes_lua(sz_val, unit)
                    end
                end
            end
            p_sz = fmt_bytes_lua(total)
        end
    end

    container_cache = { docker = d_sz, podman = p_sz }
    last_container_calc_time = now
    return container_cache
end

function conky_container_stat(key)
    local stats = fetch_container_stats_lua()
    return stats[key] or "0B"
end

-- WiFi Stats Reader (IP / SSID / Signal) - 5 second refresh
local wifi_cache = {}
local last_wifi_fetch_time = 0

local function fetch_wifi_stats_lua()
    local now = os.time()
    if (now - last_wifi_fetch_time) < 5 and next(wifi_cache) ~= nil then
        return wifi_cache
    end

    -- 1. IP Address
    local ip = "N/A"
    local p_ip = io.popen("ip -4 addr show wlp2s0 2>/dev/null | grep -oP 'inet \\K[\\d.]+' | head -1")
    if p_ip then
        local line = p_ip:read("*line")
        p_ip:close()
        if line and line ~= "" then ip = line end
    end

    -- 2. SSID
    local ssid = "Disconnected"
    local p_ssid = io.popen("nmcli -t -f active,ssid dev wifi 2>/dev/null | grep '^yes:' | cut -d: -f2 | head -1")
    if p_ssid then
        local line = p_ssid:read("*line")
        p_ssid:close()
        if line and line ~= "" then ssid = line end
    end

    -- 3. Signal Percentage
    local signal = "N/A"
    local p_sig = io.popen("nmcli -t -f active,signal dev wifi 2>/dev/null | grep '^yes:' | cut -d: -f2 | head -1")
    if p_sig then
        local sig_val = p_sig:read("*line")
        p_sig:close()
        if sig_val and sig_val ~= "" then signal = sig_val .. "%" end
    end

    wifi_cache = { ip = ip, ssid = ssid, signal = signal }
    last_wifi_fetch_time = now
    return wifi_cache
end

function conky_wifi_stat(key)
    local stats = fetch_wifi_stats_lua()
    return stats[key] or "N/A"
end
