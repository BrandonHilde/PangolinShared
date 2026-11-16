package pangolin

import "core:math"
import "core:os"
import stbtt "vendor:stb/truetype"

// ---------------------------------------------------------------------------
// A font's name written in that font, for the font lists (Paints, Scales). Each name is drawn once into a texture
// and kept. A font that isn't loaded yet is read just for this and let go again, a few a frame, so scrolling a long
// list of system fonts neither stalls nor fills the memory with them.
// ---------------------------------------------------------------------------

@(private = "file")
Font_Preview :: struct {
	tex:    Texture,
	w, h:   int, // in screen pixels
	px:     int, // the height it was drawn at
	failed: bool, // the font can't be read, or has no letters for its name: the interface font shows it
}

@(private = "file")
font_previews: map[string]Font_Preview
@(private = "file")
preview_frame: f64 // ui.time of the frame preview_made counts
@(private = "file")
preview_made: int // previews made this frame

FONT_PREVIEW_PER_FRAME :: 3

// Draws `label` in the font `key` (its file at `path`, or its `data` if it is bundled or loaded already) at the left
// of `r`, about `size` logical pixels tall. Until the preview is ready, or when the font can't show the name, the
// name is drawn in the interface font. `info` is the font when it is loaded already (else nil).
font_name_draw :: proc(r: Rect, key, label, path: string, data: []u8, info: ^stbtt.fontinfo, size: f32, col: Color) {
	px := max(int(math.round(size * ui.scale)), 6)
	p, have := font_previews[key]
	if !have || (p.px != px && !p.failed) {
		if ui.time != preview_frame {
			preview_frame = ui.time
			preview_made = 0
		}
		if preview_made < FONT_PREVIEW_PER_FRAME {
			preview_made += 1
			if have do tex_destroy(&p.tex)
			p = font_preview_make(label, path, data, info, px)
			if have {
				font_previews[key] = p
			} else {
				font_previews[clone_key(key)] = p
			}
			have = true
		}
	}
	if !have || p.failed || p.w == 0 {
		text(r.x, r.y + (r.h - FONT_CAP) / 2, label, have ? col : with_alpha(col, 140))
		return
	}
	w, h := f32(p.w) / ui.scale, f32(p.h) / ui.scale
	y := f32(r.y) + (f32(r.h) - h) / 2
	clip_begin(r)
	draw_tex(p.tex, {0, 0, f32(p.w), f32(p.h)}, {f32(r.x), math.round(y * ui.scale) / ui.scale, w, h}, col)
	clip_end()
}

@(private = "file")
clone_key :: proc(s: string) -> string {
	b := make([]u8, len(s))
	copy(b, s)
	return string(b)
}

// The name drawn in white on transparent, `px` screen pixels tall.
@(private = "file")
font_preview_make :: proc(label, path: string, data_in: []u8, info_in: ^stbtt.fontinfo, px: int) -> (p: Font_Preview) {
	p.px = px
	p.failed = true
	info: stbtt.fontinfo
	fi := info_in
	data := data_in
	owned: []u8
	defer delete(owned)
	if fi == nil {
		if data == nil {
			d, err := os.read_entire_file_from_path(path, context.allocator)
			if err != nil do return
			owned, data = d, d
		}
		if len(data) < 12 do return
		off := stbtt.GetFontOffsetForIndex(raw_data(data), 0)
		if off < 0 || !stbtt.InitFont(&info, raw_data(data), off) do return
		fi = &info
	}
	// a font without the letters of its own name (symbols, another script) shows it in the interface font
	for r in label {
		if r != ' ' && stbtt.FindGlyphIndex(fi, r) == 0 do return
	}
	scale := stbtt.ScaleForPixelHeight(fi, f32(px))
	asc, desc, gap: i32
	stbtt.GetFontVMetrics(fi, &asc, &desc, &gap)
	base := int(math.round(f32(asc) * scale))
	// the width: advances and kerning, as the text is laid out
	MAX_W :: 1600
	x: f32 = 0
	prev: rune = 0
	for r in label {
		if prev != 0 do x += f32(stbtt.GetCodepointKernAdvance(fi, prev, r)) * scale
		adv, lsb: i32
		stbtt.GetCodepointHMetrics(fi, r, &adv, &lsb)
		x += f32(adv) * scale
		prev = r
	}
	w := min(int(math.ceil(x)) + 2, MAX_W)
	h := px + 2
	if w <= 2 do return
	alpha := make([]u8, w * h, context.temp_allocator)
	x = 1
	prev = 0
	for r in label {
		if prev != 0 do x += f32(stbtt.GetCodepointKernAdvance(fi, prev, r)) * scale
		adv, lsb: i32
		stbtt.GetCodepointHMetrics(fi, r, &adv, &lsb)
		ix0, iy0, ix1, iy1: i32
		stbtt.GetCodepointBitmapBoxSubpixel(fi, r, scale, scale, x - math.floor(x), 0, &ix0, &iy0, &ix1, &iy1)
		gw, gh := int(ix1 - ix0), int(iy1 - iy0)
		gx, gy := int(math.floor(x)) + int(ix0), base + int(iy0) + 1
		if gw > 0 && gh > 0 {
			g := make([]u8, gw * gh, context.temp_allocator)
			stbtt.MakeCodepointBitmapSubpixel(fi, raw_data(g), i32(gw), i32(gh), i32(gw), scale, scale, x - math.floor(x), 0, r)
			for yy in 0 ..< gh {
				ty := gy + yy
				if ty < 0 || ty >= h do continue
				for xx in 0 ..< gw {
					tx := gx + xx
					if tx < 0 || tx >= w do continue
					v := g[yy * gw + xx]
					if v > alpha[ty * w + tx] do alpha[ty * w + tx] = v
				}
			}
		}
		x += f32(adv) * scale
		prev = r
		if int(x) >= w do break
	}
	pix := make([]Color, w * h, context.temp_allocator)
	for v, i in alpha do pix[i] = {255, 255, 255, v}
	p.tex = tex_from_pixels(pix, w, h, .Linear)
	p.w, p.h = w, h
	p.failed = false
	return
}
