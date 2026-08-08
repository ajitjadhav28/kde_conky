require 'cairo'
require 'cairo_xlib'
local home = os.getenv("HOME") or "/tmp"
dofile(home .. '/.config/conky/scripts/sys_stats.lua')

local function hex2rgb(hex)
    hex = hex:gsub("#","")
    return tonumber("0x"..hex:sub(1,2))/255, tonumber("0x"..hex:sub(3,4))/255, tonumber("0x"..hex:sub(5,6))/255
end

local function get_psi_val(filepath)
    local f = io.open(filepath, "r")
    if not f then return 0.0 end
    local content = f:read("*all")
    f:close()

    local val = content:match("avg60=([%d%.]+)")
    return tonumber(val) or 0.0
end

local function draw_arc_gauge(cr, cx, cy, radius, thickness, percent, label, value_str)
    local sa = 135 * (math.pi / 180)
    local ea = 405 * (math.pi / 180)

    -- Visual baseline minimum arc (at least 2.5% so gauge is visible even at 0.0%)
    local vis_percent = math.max(percent, 2.5)
    local cur_a = sa + (math.min(vis_percent, 100.0) / 100.0) * (ea - sa)

    local color_hex = "#4ade80" -- Green (<5%)
    if percent > 20.0 then
        color_hex = "#f87171" -- Red (>20%)
    elseif percent >= 5.0 then
        color_hex = "#fbbf24" -- Yellow (5-20%)
    end
    local r, g, b = hex2rgb(color_hex)

    -- 1. Draw Background Track Ring (Crisp Light White Translucent Outline)
    cairo_new_sub_path(cr)
    cairo_set_line_width(cr, thickness)
    cairo_set_source_rgba(cr, 1.0, 1.0, 1.0, 0.3)
    cairo_arc(cr, cx, cy, radius, sa, ea)
    cairo_stroke(cr)

    -- 2. Draw Active Progress Arc
    cairo_new_sub_path(cr)
    cairo_set_line_width(cr, thickness)
    cairo_set_source_rgba(cr, r, g, b, 0.95)
    cairo_arc(cr, cx, cy, radius, sa, cur_a)
    cairo_stroke(cr)

    -- 3. Draw Centered Label Text
    cairo_select_font_face(cr, "FiraCode Nerd Font Mono", CAIRO_FONT_SLANT_NORMAL, CAIRO_FONT_WEIGHT_BOLD)
    cairo_set_font_size(cr, 10)
    cairo_set_source_rgba(cr, 0.22, 0.74, 0.97, 1.0) -- Cyan
    local ext = cairo_text_extents_t:create()
    cairo_text_extents(cr, label, ext)
    cairo_move_to(cr, cx - (ext.width / 2 + ext.x_bearing), cy - 4)
    cairo_show_text(cr, label)

    -- 4. Draw Centered Percentage Value Text
    cairo_set_font_size(cr, 9)
    cairo_set_source_rgba(cr, r, g, b, 1.0)
    cairo_text_extents(cr, value_str, ext)
    cairo_move_to(cr, cx - (ext.width / 2 + ext.x_bearing), cy + 11)
    cairo_show_text(cr, value_str)
end

local function draw_memory_stacked_bar(cr, x, y, w, h)
    local app_pct   = tonumber(conky_mem_seg("pct_app")) or 0.0
    local zram_pct  = tonumber(conky_mem_seg("pct_zram")) or 0.0
    local cache_pct = tonumber(conky_mem_seg("pct_cache")) or 0.0

    -- 1. Draw Background Track (Dark Translucent #1e293b)
    cairo_new_sub_path(cr)
    cairo_set_source_rgba(cr, 0.12, 0.16, 0.23, 0.6)
    cairo_rectangle(cr, x, y, w, h)
    cairo_fill(cr)

    local cur_x = x

    -- 2. Draw Application RAM Segment (Cyan Accent #38bdf8)
    local app_w = (math.min(app_pct, 100.0) / 100.0) * w
    if app_w > 0 then
        cairo_new_sub_path(cr)
        cairo_set_source_rgba(cr, 0.22, 0.74, 0.97, 0.95)
        cairo_rectangle(cr, cur_x, y, app_w, h)
        cairo_fill(cr)
        cur_x = cur_x + app_w
    end

    -- 3. Draw ZRAM Physical Segment (Yellow Accent #fbbf24)
    local zram_w = (math.min(zram_pct, 100.0 - app_pct) / 100.0) * w
    if zram_w > 0 then
        cairo_new_sub_path(cr)
        cairo_set_source_rgba(cr, 0.98, 0.75, 0.14, 0.95)
        cairo_rectangle(cr, cur_x, y, zram_w, h)
        cairo_fill(cr)
        cur_x = cur_x + zram_w
    end

    -- 4. Draw Cache & Buffers Segment (Light Slate Gray #94a3b8)
    local cache_w = (math.min(cache_pct, 100.0 - app_pct - zram_pct) / 100.0) * w
    if cache_w > 0 then
        cairo_new_sub_path(cr)
        cairo_set_source_rgba(cr, 0.58, 0.64, 0.72, 0.75)
        cairo_rectangle(cr, cur_x, y, cache_w, h)
        cairo_fill(cr)
    end

    -- 5. Draw Outer Border Ring Outline
    cairo_new_sub_path(cr)
    cairo_set_line_width(cr, 1.0)
    cairo_set_source_rgba(cr, 1.0, 1.0, 1.0, 0.25)
    cairo_rectangle(cr, x, y, w, h)
    cairo_stroke(cr)
end

local function get_dynamic_layout_offsets()
    local home = os.getenv("HOME") or "/tmp"
    local f = io.open(home .. "/.config/conky/conky.conf", "r")
    if not f then return 258, 660 end
    local content = f:read("*all")
    f:close()

    local line_count_before_mem = 16
    local line_count_before_psi = 33
    local in_text = false
    local count = 0

    for line in (content .. "\n"):gmatch("(.-)\r?\n") do
        local l_str = line:match("^%s*(.-)%s*$")
        if l_str:find("conky.text%s*=%s*%[%[") then
            in_text = true
            count = 0
        elseif in_text then
            if l_str == "]]" then break end
            count = count + 1
            if l_str:find("MEMORY") and (l_str:find("16GB") or l_str:find("BREAKDOWN")) then
                line_count_before_mem = count
            elseif l_str:find("SYSTEM PRESSURES") then
                line_count_before_psi = count
            end
        end
    end

    -- Reference baseline for FiraCode Nerd Font Mono:size=9.5 (16 lines before MEMORY -> y=256, 30 lines before PSI -> y=660)
    local base_mem_lines = 16
    local base_psi_lines = 30
    local line_h = 17.5

    local y_mem = 280 + (line_count_before_mem - base_mem_lines) * line_h
    local y_psi = 550 + (line_count_before_psi - base_psi_lines) * line_h

    return y_mem, y_psi
end

function conky_draw_gauges()
    if conky_window == nil then return end

    local cs = cairo_xlib_surface_create(conky_window.display, conky_window.drawable, conky_window.visual, conky_window.width, conky_window.height)
    local cr = cairo_create(cs)

    local y_mem, y_psi = get_dynamic_layout_offsets()

    -- Render 3-color stacked memory utilization bar
    draw_memory_stacked_bar(cr, 14, y_mem, 350, 7)

    -- Read PSI 60s metrics from kernel sysfs
    local cpu_psi = get_psi_val("/proc/pressure/cpu")
    local mem_psi = get_psi_val("/proc/pressure/memory")
    local io_psi  = get_psi_val("/proc/pressure/io")

    local y_pos = y_psi
    local gauge_r = 22
    local gauge_thick = 5.5

    -- Render 3 isolated circular dial gauges perfectly centered in 350px panel (x=58, 175, 292)
    draw_arc_gauge(cr, 58,  y_pos, gauge_r, gauge_thick, cpu_psi, "CPU", string.format("%.1f%%", cpu_psi))
    draw_arc_gauge(cr, 175, y_pos, gauge_r, gauge_thick, mem_psi, "MEM", string.format("%.1f%%", mem_psi))
    draw_arc_gauge(cr, 292, y_pos, gauge_r, gauge_thick, io_psi,  "I/O", string.format("%.1f%%", io_psi))

    cairo_destroy(cr)
    cairo_surface_destroy(cs)
end
