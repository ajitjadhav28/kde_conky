require 'cairo'

function conky_draw_bg()
    if conky_window == nil then return end
    
    local cs = cairo_xlib_surface_create(conky_window.display, conky_window.drawable, conky_window.visual, conky_window.width, conky_window.height)
    local cr = cairo_create(cs)
    
    local w = conky_window.width
    local h = conky_window.height
    local r = 8 -- Rounded corners radius
    
    -- Dark blackish box color (R=0.07, G=0.09, B=0.15, Alpha=0.88)
    cairo_set_source_rgba(cr, 0.07, 0.09, 0.15, 0.88)
    
    -- Draw rounded box
    cairo_new_sub_path(cr)
    cairo_arc(cr, w - r, r, r, -math.pi/2, 0)
    cairo_arc(cr, w - r, h - r, r, 0, math.pi/2)
    cairo_arc(cr, r, h - r, r, math.pi/2, math.pi)
    cairo_arc(cr, r, r, r, math.pi, 3*math.pi/2)
    cairo_close_path(cr)
    cairo_fill(cr)
    
    cairo_destroy(cr)
    cairo_surface_destroy(cs)
end
