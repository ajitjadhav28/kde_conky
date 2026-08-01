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
    cairo_select_font_face(cr, "Sans", CAIRO_FONT_SLANT_NORMAL, CAIRO_FONT_WEIGHT_BOLD)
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

function conky_draw_gauges()
    if conky_window == nil then return end

    local cs = cairo_xlib_surface_create(conky_window.display, conky_window.drawable, conky_window.visual, conky_window.width, conky_window.height)
    local cr = cairo_create(cs)

    -- Read PSI 60s metrics from kernel sysfs
    local cpu_psi = get_psi_val("/proc/pressure/cpu")
    local mem_psi = get_psi_val("/proc/pressure/memory")
    local io_psi  = get_psi_val("/proc/pressure/io")

    -- Shifted y_pos 5px up to 685px
    local y_pos = 685
    local gauge_r = 25
    local gauge_thick = 6.5

    -- Render 3 isolated circular dial gauges perfectly centered in 350px panel (x=58, 175, 292)
    draw_arc_gauge(cr, 58,  y_pos, gauge_r, gauge_thick, cpu_psi, "CPU", string.format("%.1f%%", cpu_psi))
    draw_arc_gauge(cr, 175, y_pos, gauge_r, gauge_thick, mem_psi, "MEM", string.format("%.1f%%", mem_psi))
    draw_arc_gauge(cr, 292, y_pos, gauge_r, gauge_thick, io_psi,  "I/O", string.format("%.1f%%", io_psi))

    cairo_destroy(cr)
    cairo_surface_destroy(cs)
end
