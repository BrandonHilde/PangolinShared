package pangolin

import "core:math"
import "core:strconv"
import "core:strings"

// ---------------------------------------------------------------------------
// Colors as people write them (web / HTML colors), and a small color picker.
//
//   css_color_parse(s)       one color: #rgb, #rgba, #rrggbb, #rrggbbaa, rrggbb, 0xrrggbb, rgb(), rgba(),
//                            hsl(), hsla(), or a CSS color name (red, cornflowerblue, ...)
//   css_color_list(text)     every color in a pasted text, in order (temp memory)
//   color_pick_panel(r, &c)  saturation / value square, hue strip and alpha strip
//
// Each app has rgb_to_hsv / hsv_to_rgb (hue in degrees, saturation and value 0..1).
// ---------------------------------------------------------------------------

@(private = "file")
hex_digit :: proc(ch: u8) -> (v: u8, ok: bool) {
	switch ch {
	case '0' ..= '9':
		return ch - '0', true
	case 'a' ..= 'f':
		return ch - 'a' + 10, true
	case 'A' ..= 'F':
		return ch - 'A' + 10, true
	}
	return 0, false
}

// "f80", "f80c", "ff8800", "ff8800cc" without the #.
@(private = "file")
hex_color :: proc(h: string) -> (c: Color, ok: bool) {
	d: [8]u8
	if len(h) != 3 && len(h) != 4 && len(h) != 6 && len(h) != 8 do return
	for i in 0 ..< len(h) do d[i] = hex_digit(h[i]) or_return
	switch len(h) {
	case 3, 4:
		c = {d[0] * 17, d[1] * 17, d[2] * 17, 255}
		if len(h) == 4 do c.a = d[3] * 17
	case:
		c = {d[0] << 4 | d[1], d[2] << 4 | d[3], d[4] << 4 | d[5], 255}
		if len(h) == 8 do c.a = d[6] << 4 | d[7]
	}
	return c, true
}

// One argument of rgb() / hsl(): a number, or a percentage of `full`.
@(private = "file")
css_arg :: proc(s: string, full: f64) -> (v: f64, ok: bool) {
	t := strings.trim_space(s)
	if strings.has_suffix(t, "%") {
		p := strconv.parse_f64(t[:len(t) - 1]) or_return
		return p / 100 * full, true
	}
	t = strings.trim_suffix(t, "deg")
	return strconv.parse_f64(t)
}

@(private = "file")
hsl_to_rgb :: proc(h, s, l: f64) -> (r, g, b: f64) {
	hh := math.mod(math.mod(h, 360) + 360, 360) / 360
	if s == 0 do return l, l, l
	q := l < 0.5 ? l * (1 + s) : l + s - l * s
	p := 2 * l - q
	ch :: proc(p, q, t_in: f64) -> f64 {
		t := t_in
		if t < 0 do t += 1
		if t > 1 do t -= 1
		switch {
		case t < 1.0 / 6:
			return p + (q - p) * 6 * t
		case t < 0.5:
			return q
		case t < 2.0 / 3:
			return p + (q - p) * (2.0 / 3 - t) * 6
		}
		return p
	}
	return ch(p, q, hh + 1.0 / 3), ch(p, q, hh), ch(p, q, hh - 1.0 / 3)
}

// rgb(255, 0, 0), rgba(255 0 0 / 50%), hsl(120deg 50% 40%), ...: `name` and what is inside the brackets.
@(private = "file")
css_func :: proc(name, inner: string) -> (c: Color, ok: bool) {
	// commas, spaces and the slash before alpha all separate the arguments
	args := make([dynamic]string, context.temp_allocator)
	for part in strings.fields(inner, context.temp_allocator) {
		for p in strings.split(part, ",", context.temp_allocator) {
			for q in strings.split(p, "/", context.temp_allocator) do if q != "" do append(&args, q)
		}
	}
	if len(args) != 3 && len(args) != 4 do return
	a: f64 = 1
	if len(args) == 4 do a = css_arg(args[3], 1) or_return
	to8 :: proc(v: f64) -> u8 {return u8(clamp(math.round(v), 0, 255))}
	switch strings.to_lower(name, context.temp_allocator) {
	case "rgb", "rgba":
		r := css_arg(args[0], 255) or_return
		g := css_arg(args[1], 255) or_return
		b := css_arg(args[2], 255) or_return
		return {to8(r), to8(g), to8(b), to8(a * 255)}, true
	case "hsl", "hsla":
		h := css_arg(args[0], 360) or_return
		s := css_arg(args[1], 1) or_return
		l := css_arg(args[2], 1) or_return
		// "hsl(120, 50, 40)" without the % signs
		if s > 1 do s /= 100
		if l > 1 do l /= 100
		r, g, b := hsl_to_rgb(h, clamp(s, 0, 1), clamp(l, 0, 1))
		return {to8(r * 255), to8(g * 255), to8(b * 255), to8(a * 255)}, true
	}
	return
}

// One color as written on the web: a hex code (with or without #, or as 0x...), rgb() / rgba() / hsl() / hsla(),
// or one of the CSS color names. Capitals and spaces around it don't matter.
css_color_parse :: proc(s: string) -> (c: Color, ok: bool) {
	t := strings.trim_space(s)
	t = strings.trim(t, "\"'`;,")
	if t == "" do return
	if open := strings.index_byte(t, '('); open > 0 && strings.has_suffix(t, ")") {
		return css_func(strings.trim_space(t[:open]), t[open + 1:len(t) - 1])
	}
	if t[0] == '#' do return hex_color(t[1:])
	if len(t) > 2 && (strings.has_prefix(t, "0x") || strings.has_prefix(t, "0X")) do return hex_color(t[2:])
	if c, ok = css_named_color(t); ok do return
	// a bare hex code: only the long forms, so a word like "bad" isn't taken for a color
	if len(t) == 6 || len(t) == 8 do return hex_color(t)
	return
}

css_named_color :: proc(name: string) -> (c: Color, ok: bool) {
	low := strings.to_lower(name, context.temp_allocator)
	if low == "transparent" do return {0, 0, 0, 0}, true
	for n in CSS_COLOR_NAMES {
		if n.name == low {
			v := n.rgb
			return {u8(v >> 16), u8(v >> 8), u8(v), 255}, true
		}
	}
	return
}

// Every color in `text`, in the order written: a list pasted from a web page, a stylesheet, a palette site
// ("#264653, #2a9d8f, #e9c46a"), JSON, or one per line. Words that aren't colors are skipped. Temp memory.
css_color_list :: proc(text: string) -> []Color {
	out := make([dynamic]Color, context.temp_allocator)
	is_word :: proc(ch: u8) -> bool {
		return (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '_' || ch == '-'
	}
	i := 0
	for i < len(text) {
		ch := text[i]
		switch {
		case ch == '#':
			j := i + 1
			for j < len(text) && is_word(text[j]) do j += 1
			if c, ok := hex_color(text[i + 1:j]); ok do append(&out, c)
			i = max(j, i + 1)
		case is_word(ch):
			j := i
			for j < len(text) && is_word(text[j]) do j += 1
			word := text[i:j]
			k := j
			for k < len(text) && (text[k] == ' ' || text[k] == '\t') do k += 1
			if k < len(text) && text[k] == '(' {
				// rgb(...), hsl(...)
				close := strings.index_byte(text[k:], ')')
				if close > 0 {
					if c, ok := css_func(word, text[k + 1:k + close]); ok {
						append(&out, c)
						i = k + close + 1
						continue
					}
				}
			}
			// a CSS custom property or a hyphenated word ("--accent", "dark-red") isn't a name; its parts are not either
			if c, ok := css_color_parse(word); ok && !strings.contains(word, "-") do append(&out, c)
			i = j
		case:
			i += 1
		}
	}
	return out[:]
}

// The color as #rrggbb, or #rrggbbaa when it isn't opaque (temp memory).
css_color_hex :: proc(c: Color) -> string {
	b := strings.builder_make(context.temp_allocator)
	H := "0123456789abcdef"
	strings.write_byte(&b, '#')
	n := c.a == 255 ? 3 : 4
	v := [4]u8{c.r, c.g, c.b, c.a}
	for k in 0 ..< n {
		strings.write_byte(&b, H[v[k] >> 4])
		strings.write_byte(&b, H[v[k] & 15])
	}
	return strings.to_string(b)
}

// ---------------------------------------------------------------------------
// The picker: a saturation / value square, a hue strip and an alpha strip. The hue is kept in `hue` so it survives
// gray and black, where the color alone has none.
// ---------------------------------------------------------------------------

Color_Pick :: struct {
	hue:  f32,
	last: Color, // the color `hue` was worked out for: another one (typed, say) brings its own hue
	set:  bool,
}

COLOR_PICK_STRIP :: 12

// Draws the picker in `r` and lets the user drag in it. `with_alpha` adds the alpha strip. Returns true when `c` changed.
color_pick_panel :: proc(r: Rect, c: ^Color, st: ^Color_Pick, with_alpha := true) -> (changed: bool) {
	h, s, v := rgb_to_hsv(c^)
	if !st.set || st.last != c^ {
		// gray has no hue of its own: it keeps the one it had
		if !st.set || s > 0.001 && v > 0.001 do st.hue = h
		st.set = true
	}
	strips := with_alpha ? 2 : 1
	sv := Rect{r.x, r.y, r.w - i32(strips) * (COLOR_PICK_STRIP + 6), r.h}
	hue := Rect{sv.x + sv.w + 6, r.y, COLOR_PICK_STRIP, r.h}
	alpha := Rect{hue.x + hue.w + 6, r.y, COLOR_PICK_STRIP, r.h}

	drag :: proc(r: Rect, key: string) -> (on: bool, fx, fy: f32) {
		id := make_id(r, key)
		if ui_hover(r) && ui.pressed[0] do ui.active_id = id
		if ui.active_id == id && ui.down[0] {
			fx = clamp(f32(ui.mx - r.x) / f32(max(r.w - 1, 1)), 0, 1)
			fy = clamp(f32(ui.my - r.y) / f32(max(r.h - 1, 1)), 0, 1)
			on = true
		}
		return
	}
	a := c.a
	if on, fx, fy := drag(sv, "cp-sv"); on {
		s, v = fx, 1 - fy
		changed = true
	}
	if on, _, fy := drag(hue, "cp-hue"); on {
		st.hue = fy * 359.9
		changed = true
	}
	if with_alpha {
		if on, _, fy := drag(alpha, "cp-alpha"); on {
			a = u8(math.round((1 - fy) * 255))
			changed = true
		}
	}
	if changed do c^ = hsv_to_rgb(st.hue, s, v, a)
	st.last = c^

	// the square
	draw_gradient(f32(sv.x), f32(sv.y), f32(sv.w), f32(sv.h), WHITE, hsv_to_rgb(st.hue, 1, 1), false)
	draw_gradient(f32(sv.x), f32(sv.y), f32(sv.w), f32(sv.h), Color{0, 0, 0, 0}, Color{0, 0, 0, 255})
	outline_rect(sv, C_RING_HI)
	if ui_hover(sv) do tooltip_hover(make_id(sv, "cp-sv-tip"), {"Saturation and brightness", "Drag: left to right from gray to full color, top to bottom from bright to dark."})
	cx := f32(sv.x) + s * f32(sv.w - 1)
	cy := f32(sv.y) + (1 - v) * f32(sv.h - 1)
	clip_begin(sv)
	draw_circle_outline(cx + 0.5, cy + 0.5, 4, BLACK)
	draw_circle_outline(cx + 0.5, cy + 0.5, 5, WHITE)
	clip_end()

	// the hue strip, top to bottom
	for i in 0 ..< 6 {
		y0 := hue.y + i32(i) * hue.h / 6
		y1 := hue.y + i32(i + 1) * hue.h / 6
		draw_gradient(f32(hue.x), f32(y0), f32(hue.w), f32(y1 - y0 + 1), hsv_to_rgb(f32(i) * 60, 1, 1), hsv_to_rgb(f32(i + 1) * 60, 1, 1))
	}
	outline_rect(hue, C_RING_HI)
	if ui_hover(hue) do tooltip_hover(make_id(hue, "cp-hue-tip"), {"Hue", "Drag up or down to choose the hue."})
	hy := f32(hue.y) + st.hue / 360 * f32(hue.h - 1)
	draw_rrect(f32(hue.x - 2), hy - 2, f32(hue.w + 4), 5, 2, WHITE)
	draw_rrect_outline(f32(hue.x - 2), hy - 2, f32(hue.w + 4), 5, 2, Color{0, 0, 0, 160})

	if with_alpha {
		// a checkerboard behind the color fading out downwards
		cell :: 4
		clip_begin(alpha)
		for y := alpha.y; y < alpha.y + alpha.h; y += cell {
			for x := alpha.x; x < alpha.x + alpha.w; x += cell {
				odd := ((x - alpha.x) / cell + (y - alpha.y) / cell) % 2 == 1
				fill_rect({x, y, cell, cell}, odd ? Color{70, 72, 80, 255} : Color{52, 54, 60, 255})
			}
		}
		clip_end()
		opaque := c^
		opaque.a = 255
		clear_c := opaque
		clear_c.a = 0
		draw_gradient(f32(alpha.x), f32(alpha.y), f32(alpha.w), f32(alpha.h), opaque, clear_c)
		outline_rect(alpha, C_RING_HI)
		if ui_hover(alpha) do tooltip_hover(make_id(alpha, "cp-alpha-tip"), {"Opacity", "Drag up or down: solid at the top, see-through at the bottom."})
		ay := f32(alpha.y) + (1 - f32(c.a) / 255) * f32(alpha.h - 1)
		draw_rrect(f32(alpha.x - 2), ay - 2, f32(alpha.w + 4), 5, 2, WHITE)
		draw_rrect_outline(f32(alpha.x - 2), ay - 2, f32(alpha.w + 4), 5, 2, Color{0, 0, 0, 160})
	}
	return
}

// ---------------------------------------------------------------------------
// The CSS color names (CSS Color Module Level 4), as 0xRRGGBB.
// ---------------------------------------------------------------------------

Css_Color_Name :: struct {
	name: string,
	rgb:  u32,
}

CSS_COLOR_NAMES := [?]Css_Color_Name {
	{"aliceblue", 0xf0f8ff}, {"antiquewhite", 0xfaebd7}, {"aqua", 0x00ffff}, {"aquamarine", 0x7fffd4},
	{"azure", 0xf0ffff}, {"beige", 0xf5f5dc}, {"bisque", 0xffe4c4}, {"black", 0x000000},
	{"blanchedalmond", 0xffebcd}, {"blue", 0x0000ff}, {"blueviolet", 0x8a2be2}, {"brown", 0xa52a2a},
	{"burlywood", 0xdeb887}, {"cadetblue", 0x5f9ea0}, {"chartreuse", 0x7fff00}, {"chocolate", 0xd2691e},
	{"coral", 0xff7f50}, {"cornflowerblue", 0x6495ed}, {"cornsilk", 0xfff8dc}, {"crimson", 0xdc143c},
	{"cyan", 0x00ffff}, {"darkblue", 0x00008b}, {"darkcyan", 0x008b8b}, {"darkgoldenrod", 0xb8860b},
	{"darkgray", 0xa9a9a9}, {"darkgreen", 0x006400}, {"darkgrey", 0xa9a9a9}, {"darkkhaki", 0xbdb76b},
	{"darkmagenta", 0x8b008b}, {"darkolivegreen", 0x556b2f}, {"darkorange", 0xff8c00}, {"darkorchid", 0x9932cc},
	{"darkred", 0x8b0000}, {"darksalmon", 0xe9967a}, {"darkseagreen", 0x8fbc8f}, {"darkslateblue", 0x483d8b},
	{"darkslategray", 0x2f4f4f}, {"darkslategrey", 0x2f4f4f}, {"darkturquoise", 0x00ced1}, {"darkviolet", 0x9400d3},
	{"deeppink", 0xff1493}, {"deepskyblue", 0x00bfff}, {"dimgray", 0x696969}, {"dimgrey", 0x696969},
	{"dodgerblue", 0x1e90ff}, {"firebrick", 0xb22222}, {"floralwhite", 0xfffaf0}, {"forestgreen", 0x228b22},
	{"fuchsia", 0xff00ff}, {"gainsboro", 0xdcdcdc}, {"ghostwhite", 0xf8f8ff}, {"gold", 0xffd700},
	{"goldenrod", 0xdaa520}, {"gray", 0x808080}, {"green", 0x008000}, {"greenyellow", 0xadff2f},
	{"grey", 0x808080}, {"honeydew", 0xf0fff0}, {"hotpink", 0xff69b4}, {"indianred", 0xcd5c5c},
	{"indigo", 0x4b0082}, {"ivory", 0xfffff0}, {"khaki", 0xf0e68c}, {"lavender", 0xe6e6fa},
	{"lavenderblush", 0xfff0f5}, {"lawngreen", 0x7cfc00}, {"lemonchiffon", 0xfffacd}, {"lightblue", 0xadd8e6},
	{"lightcoral", 0xf08080}, {"lightcyan", 0xe0ffff}, {"lightgoldenrodyellow", 0xfafad2}, {"lightgray", 0xd3d3d3},
	{"lightgreen", 0x90ee90}, {"lightgrey", 0xd3d3d3}, {"lightpink", 0xffb6c1}, {"lightsalmon", 0xffa07a},
	{"lightseagreen", 0x20b2aa}, {"lightskyblue", 0x87cefa}, {"lightslategray", 0x778899}, {"lightslategrey", 0x778899},
	{"lightsteelblue", 0xb0c4de}, {"lightyellow", 0xffffe0}, {"lime", 0x00ff00}, {"limegreen", 0x32cd32},
	{"linen", 0xfaf0e6}, {"magenta", 0xff00ff}, {"maroon", 0x800000}, {"mediumaquamarine", 0x66cdaa},
	{"mediumblue", 0x0000cd}, {"mediumorchid", 0xba55d3}, {"mediumpurple", 0x9370db}, {"mediumseagreen", 0x3cb371},
	{"mediumslateblue", 0x7b68ee}, {"mediumspringgreen", 0x00fa9a}, {"mediumturquoise", 0x48d1cc}, {"mediumvioletred", 0xc71585},
	{"midnightblue", 0x191970}, {"mintcream", 0xf5fffa}, {"mistyrose", 0xffe4e1}, {"moccasin", 0xffe4b5},
	{"navajowhite", 0xffdead}, {"navy", 0x000080}, {"oldlace", 0xfdf5e6}, {"olive", 0x808000},
	{"olivedrab", 0x6b8e23}, {"orange", 0xffa500}, {"orangered", 0xff4500}, {"orchid", 0xda70d6},
	{"palegoldenrod", 0xeee8aa}, {"palegreen", 0x98fb98}, {"paleturquoise", 0xafeeee}, {"palevioletred", 0xdb7093},
	{"papayawhip", 0xffefd5}, {"peachpuff", 0xffdab9}, {"peru", 0xcd853f}, {"pink", 0xffc0cb},
	{"plum", 0xdda0dd}, {"powderblue", 0xb0e0e6}, {"purple", 0x800080}, {"rebeccapurple", 0x663399},
	{"red", 0xff0000}, {"rosybrown", 0xbc8f8f}, {"royalblue", 0x4169e1}, {"saddlebrown", 0x8b4513},
	{"salmon", 0xfa8072}, {"sandybrown", 0xf4a460}, {"seagreen", 0x2e8b57}, {"seashell", 0xfff5ee},
	{"sienna", 0xa0522d}, {"silver", 0xc0c0c0}, {"skyblue", 0x87ceeb}, {"slateblue", 0x6a5acd},
	{"slategray", 0x708090}, {"slategrey", 0x708090}, {"snow", 0xfffafa}, {"springgreen", 0x00ff7f},
	{"steelblue", 0x4682b4}, {"tan", 0xd2b48c}, {"teal", 0x008080}, {"thistle", 0xd8bfd8},
	{"tomato", 0xff6347}, {"turquoise", 0x40e0d0}, {"violet", 0xee82ee}, {"wheat", 0xf5deb3},
	{"white", 0xffffff}, {"whitesmoke", 0xf5f5f5}, {"yellow", 0xffff00}, {"yellowgreen", 0x9acd32},
}
