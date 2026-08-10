require 'cairo'
require 'cairo_xlib'
local home = os.getenv("HOME") or "/tmp"
dofile(home .. '/.config/conky/scripts/sys_stats.lua')

-- ── Geometry ──────────────────────────────────────────────────
-- These must track conky.conf. When the font size changes, re-derive them:
--
--   python3 -c "from PIL import ImageFont as F; \
--     f=lambda p: F.truetype('<FiraCodeNerdFontMono-Regular.ttf>', round(p*96/72)); \
--     print(f(10).getlength('M')/f(9).getlength('M'), f(10).getmetrics())"
--
-- Measured for this font at 96 DPI: 9pt and 10pt both render a 16px line box
-- (the em rounds 12px -> 13px but ascent+descent stays 16), while the advance
-- width grows 1.0825x. So bumping the body font from 9 to 10 is almost purely
-- a horizontal rescale -- LINE_H is unchanged and the vertical anchors move
-- only by the 1px each that the size-11 -> size-12 section headings add.
local PANEL_W = 390  -- must equal maximum_width in conky.conf
local MARGIN  = 14   -- must equal border_inner_margin
local LINE_H  = 16.0 -- rendered line pitch; re-measure if the font changes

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

local function draw_arc_gauge(cr, cx, cy, radius, thickness, percent, label)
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

    cairo_select_font_face(cr, "FiraCode Nerd Font Mono", CAIRO_FONT_SLANT_NORMAL, CAIRO_FONT_WEIGHT_BOLD)
    local ext = cairo_text_extents_t:create()

    -- 3. Percentage, centred inside the ring.
    --
    -- Note cairo font sizes are in *pixels*, not points: this was 9px against
    -- the panel's 13px body text, which is why it read as unusable. With the
    -- label moved out the only remaining constraint is width -- the usable
    -- inner diameter is 2 * 19.25 = 38.5px, and 4 bold characters at 15px
    -- measure 36.9px, so cap the text at four characters and it always fits.
    -- One decimal below 10 keeps PSI's small but meaningful values legible;
    -- above that the decimal is noise and "100%" would otherwise overflow.
    local value_str
    if percent < 10.0 then
        value_str = string.format("%.1f%%", percent)
    else
        value_str = string.format("%.0f%%", percent)
    end
    cairo_set_font_size(cr, 12)
    cairo_set_source_rgba(cr, r, g, b, 1.0)
    cairo_text_extents(cr, value_str, ext)
    -- Centre on the cap height rather than the baseline, or it sits low.
    cairo_move_to(cr, cx - (ext.width / 2 + ext.x_bearing), cy + 5)
    cairo_show_text(cr, value_str)

    -- 4. Label in the ring's open bottom sector.
    --
    -- The arc spans 135deg..405deg, so its two ends sit at cy + 0.707*radius
    -- and the gap faces straight down. Dropping the label just past those ends
    -- puts it inside the opening rather than colliding with the stroke.
    cairo_set_font_size(cr, 12)
    cairo_set_source_rgba(cr, 0.22, 0.74, 0.97, 1.0) -- Cyan
    cairo_text_extents(cr, label, ext)
    cairo_move_to(cr, cx - (ext.width / 2 + ext.x_bearing), cy + 26)
    cairo_show_text(cr, label)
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

-- Layout offsets are derived from where the section headings sit in
-- conky.conf. That file cannot change without restarting conky, so this is
-- resolved once at first draw and memoized -- it previously re-read and
-- line-by-line re-parsed the whole config on every frame, inside the draw hook.
local cached_y_mem, cached_y_psi, cached_y_cpu

local function compute_layout_offsets()
    local home = os.getenv("HOME") or "/tmp"
    local f = io.open(home .. "/.config/conky/conky.conf", "r")
    if not f then return 258, 660 end
    local content = f:read("*all")
    f:close()

    local line_count_before_mem = 17
    local line_count_before_psi = 33
    local line_count_before_compute = 8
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
            if l_str:find("COMPUTE") then
                line_count_before_compute = count
            elseif l_str:find("MEMORY") and (l_str:find("16GB") or l_str:find("BREAKDOWN")) then
                line_count_before_mem = count
            elseif l_str:find("SYSTEM PRESSURES") then
                line_count_before_psi = count
            end
        end
    end

    -- Calibration. line_h was 17.5, but the rendered line pitch for
    -- FiraCode Nerd Font Mono:size=9 is 16.0px -- measured off a screenshot by
    -- differencing the baselines of consecutive rows. The 1.5px error per line
    -- went unnoticed while the layout was near its reference size and only
    -- showed up once the COMPUTE section grew: by 39 lines the PSI gauges had
    -- drifted ~14px down and were crowding the NETWORK header.
    --
    -- The bases are chosen so the original layout (16 / 33 lines) still yields
    -- its previously correct offsets of 280 and 602.5, i.e. this is a pure
    -- correction of the slope, not a re-guess of the whole calibration.
    local base_mem_lines = 16
    local base_psi_lines = 30
    -- Index of the COMPUTE heading line itself, matching how the loop above
    -- records it (the other two bases follow the same convention).
    local base_compute_lines = 8
    local line_h = LINE_H

    -- Pixel padding that the line-count model cannot see. The offsets below are
    -- derived from how many *lines* precede each anchor, so an inline
    -- ${voffset} shifts the rendered text without shifting the computed y --
    -- everything after it would silently drift by that many pixels. Currently
    -- just the 4px gap above ACCELERATORS, which sits above both anchors.
    local PAD_ABOVE_ANCHORS = 4

    local y_mem = 282 + (line_count_before_mem - base_mem_lines) * line_h + PAD_ABOVE_ANCHORS
    local y_psi = 559.5 + (line_count_before_psi - base_psi_lines) * line_h + PAD_ABOVE_ANCHORS
    -- The stacked CPU bar sits three lines below the COMPUTE heading
    -- (heading, ${hr}, the CPU summary row, then the reserved bar line).
    -- Its own anchor because the section headings render at size 11 and so do
    -- not share the body line pitch the other two offsets are calibrated on.
    local y_cpu = 169 + (line_count_before_compute - base_compute_lines) * line_h

    return y_mem, y_psi, y_cpu
end

-- Tier palette, shared with the text rows in conky.conf. Keep these in sync
-- with color6 / color4 / color2 there.
local TIER_COLORS = {
    p  = "#fb923c", -- orange
    e  = "#fbbf24", -- yellow
    lp = "#4ade80", -- green
}

-- Overall compute bar, stacked by core tier.
--
-- Segment width is each tier's share of *total machine capacity*, not its own
-- utilisation: a tier contributes (its util% x its core count) / 14. So four
-- P-cores pegged with everything else idle fills 4/14 of the bar, entirely
-- orange -- which is both the honest aggregate figure and an immediate visual
-- explanation of why the single-number CPU percentage looks low on a hybrid
-- part. The filled length always equals the overall CPU percentage.
local TIER_WEIGHT = { p = 4, e = 8, lp = 2 }
local TOTAL_CORES = 14

local function draw_cpu_stacked_bar(cr, x, y, w, h)
    -- Background track, matching the memory bar's treatment.
    cairo_new_sub_path(cr)
    cairo_set_source_rgba(cr, 0.12, 0.16, 0.23, 0.6)
    cairo_rectangle(cr, x, y, w, h)
    cairo_fill(cr)

    local cur_x = x
    for _, tier in ipairs({ "p", "e", "lp" }) do
        local util = tonumber(conky_cpu_tier_pct(tier)) or 0.0
        local share = (util * TIER_WEIGHT[tier]) / TOTAL_CORES / 100.0
        local seg_w = share * w
        -- Clamp to whatever space is left so rounding can't overrun the track.
        if seg_w > (x + w) - cur_x then seg_w = (x + w) - cur_x end
        if seg_w > 0 then
            local r, g, b = hex2rgb(TIER_COLORS[tier])
            cairo_new_sub_path(cr)
            cairo_set_source_rgba(cr, r, g, b, 0.95)
            cairo_rectangle(cr, cur_x, y, seg_w, h)
            cairo_fill(cr)
            cur_x = cur_x + seg_w
        end
    end

    cairo_new_sub_path(cr)
    cairo_set_line_width(cr, 1.0)
    cairo_set_source_rgba(cr, 1.0, 1.0, 1.0, 0.25)
    cairo_rectangle(cr, x, y, w, h)
    cairo_stroke(cr)
end

local function get_dynamic_layout_offsets()
    if not cached_y_mem then
        cached_y_mem, cached_y_psi, cached_y_cpu = compute_layout_offsets()
    end
    return cached_y_mem, cached_y_psi, cached_y_cpu
end

function conky_draw_gauges()
    if conky_window == nil then return end

    local cs = cairo_xlib_surface_create(conky_window.display, conky_window.drawable, conky_window.visual, conky_window.width, conky_window.height)
    local cr = cairo_create(cs)

    local y_mem, y_psi, y_cpu = get_dynamic_layout_offsets()

    -- Render the tier-stacked overall compute bar
    draw_cpu_stacked_bar(cr, MARGIN, y_cpu, PANEL_W, 8)

    -- Render 3-color stacked memory utilization bar
    draw_memory_stacked_bar(cr, MARGIN, y_mem + 45, PANEL_W, 8)

    -- Read PSI 60s metrics from kernel sysfs
    local cpu_psi = get_psi_val("/proc/pressure/cpu")
    local mem_psi = get_psi_val("/proc/pressure/memory")
    local io_psi  = get_psi_val("/proc/pressure/io")

    local y_pos = y_psi + 85
    -- Ring thickness matches the 8px bars. cairo strokes an arc centred on the
    -- radius, so thickening in place would eat into the middle and crowd the
    -- label; bumping the radius by half the added thickness instead pins the
    -- inner edge at 19.25 and grows the ring outward only.
    local gauge_thick = 8
    local gauge_r = 19.25 + gauge_thick / 2

    -- Thirds of the panel width: centres at 1/6, 3/6, 5/6 so the outer two sit
    -- as far from the edges as they do from each other. At PANEL_W=390 this
    -- gives 65 / 195 / 325, the 350px layout's 58/175/292 scaled up.
    local g1, g2, g3 = PANEL_W / 6, PANEL_W / 2, PANEL_W * 5 / 6
    draw_arc_gauge(cr, g1, y_pos, gauge_r, gauge_thick, cpu_psi, "CPU")
    draw_arc_gauge(cr, g2, y_pos, gauge_r, gauge_thick, mem_psi, "MEM")
    draw_arc_gauge(cr, g3, y_pos, gauge_r, gauge_thick, io_psi,  "I/O")

    cairo_destroy(cr)
    cairo_surface_destroy(cs)
end
