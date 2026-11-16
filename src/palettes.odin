package pangolin

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"

// ---------------------------------------------------------------------------
// Palettes the user saves (as GIMP .gpl files in the data folder's palettes/), and colors pasted as text.
//
// An app's Presets menu (swatches, palette) adds `palette_menu_items` after popup_begin, and hands what was picked
// to `palette_menu_pick`, which says what to do with its colors. `palette_menu_frame` runs every frame, for the
// list of saved palettes to delete. Saving asks for a name in the app's Palette_Save dialog, which draws
// `dlg_palette_save`.
// ---------------------------------------------------------------------------

PALETTE_MAX :: 256 // colors in one palette

User_Palette :: struct {
	name:   string,
	colors: []Color,
}

user_palettes: [dynamic]User_Palette
@(private = "file")
user_palettes_read: bool

palettes_dir :: proc() -> string {
	return fmt.tprintf("%spalettes/", gfx_data_dir())
}

// A palette's name as a file name: no characters a file system refuses, no dots or spaces at the ends.
palette_clean_name :: proc(s: string) -> string {
	sb := strings.builder_make(context.temp_allocator)
	for r in strings.trim_space(s) {
		switch r {
		case '/', '\\', ':', '*', '?', '"', '<', '>', '|':
		case:
			if r >= ' ' do strings.write_rune(&sb, r)
		}
	}
	return strings.trim(strings.to_string(sb), " .")
}

// A palette as a GIMP palette file (temp memory).
gpl_text :: proc(name: string, colors: []Color) -> string {
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, "GIMP Palette\nName: %s\nColumns: 8\n#\n", name)
	for c in colors do fmt.sbprintf(&sb, "%3d %3d %3d\t%s\n", c.r, c.g, c.b, css_color_hex({c.r, c.g, c.b, 255}))
	return strings.to_string(sb)
}

// The colors of a GIMP palette file (temp memory).
gpl_parse :: proc(text_in: string) -> []Color {
	out := make([dynamic]Color, context.temp_allocator)
	text := text_in
	for line in strings.split_lines_iterator(&text) {
		l := strings.trim_space(line)
		if len(l) == 0 || l[0] == '#' || strings.has_prefix(l, "GIMP") || strings.has_prefix(l, "Name") || strings.has_prefix(l, "Columns") do continue
		f := strings.fields(l, context.temp_allocator)
		if len(f) < 3 do continue
		r, rok := strconv.parse_int(f[0])
		g, gok := strconv.parse_int(f[1])
		b, bok := strconv.parse_int(f[2])
		if rok && gok && bok && len(out) < PALETTE_MAX do append(&out, Color{u8(clamp(r, 0, 255)), u8(clamp(g, 0, 255)), u8(clamp(b, 0, 255)), 255})
	}
	return out[:]
}

user_palettes_clear :: proc() {
	for p in user_palettes {
		delete(p.name)
		delete(p.colors)
	}
	clear(&user_palettes)
}

// Reads the saved palettes again, sorted by name.
user_palettes_refresh :: proc() {
	user_palettes_clear()
	user_palettes_read = true
	files, err := os.read_directory_by_path(palettes_dir(), -1, context.temp_allocator)
	if err != nil do return
	for f in files {
		if f.type == .Directory || strings.to_lower(path_ext(f.name), context.temp_allocator) != ".gpl" do continue
		data, ok := read_file(f.fullpath)
		if !ok do continue
		cols := gpl_parse(string(data))
		delete(data)
		if len(cols) == 0 do continue
		append(&user_palettes, User_Palette{strings.clone(strings.trim_suffix(f.name, path_ext(f.name))), slice.clone(cols)})
	}
	slice.sort_by(user_palettes[:], proc(a, b: User_Palette) -> bool {
		return strings.to_lower(a.name, context.temp_allocator) < strings.to_lower(b.name, context.temp_allocator)
	})
}

user_palettes_list :: proc() -> []User_Palette {
	if !user_palettes_read do user_palettes_refresh()
	return user_palettes[:]
}

user_palette_find :: proc(name: string) -> int {
	for p, i in user_palettes_list() do if strings.equal_fold(p.name, name) do return i
	return -1
}

user_palette_save :: proc(name: string, colors: []Color) -> bool {
	os.make_directory_all(palettes_dir())
	path := fmt.tprintf("%s%s.gpl", palettes_dir(), name)
	ok := write_file(path, transmute([]u8)gpl_text(name, colors))
	user_palettes_refresh()
	return ok
}

user_palette_delete :: proc(name: string) -> bool {
	i := user_palette_find(name)
	if i < 0 do return false
	err := os.remove(fmt.tprintf("%s%s.gpl", palettes_dir(), user_palettes[i].name))
	user_palettes_refresh()
	return err == nil
}

// Every color in the text on the clipboard: hex codes, rgb() / hsl(), color names (temp memory). Opaque.
clipboard_colors :: proc() -> []Color {
	cols := css_color_list(gfx_clipboard_get())
	for &c in cols do c.a = 255
	return cols[:min(len(cols), PALETTE_MAX)]
}

// The colors as text to paste elsewhere: one hex code per line.
colors_text :: proc(colors: []Color) -> string {
	sb := strings.builder_make(context.temp_allocator)
	for c, i in colors do fmt.sbprintf(&sb, "%s%s", i > 0 ? "\n" : "", css_color_hex({c.r, c.g, c.b, 255}))
	return strings.to_string(sb)
}

// ---------------------------------------------------------------------------
// The Presets menu's shared part
// ---------------------------------------------------------------------------

PAL_MENU_PASTE :: 5000
PAL_MENU_PASTE_REPLACE :: 5001
PAL_MENU_COPY :: 5002
PAL_MENU_SAVE :: 5003
PAL_MENU_DELETE :: 5004
PAL_MENU_SAVED :: 5100 // + index into user_palettes

Palette_Act :: enum {
	None,
	Add, // add the colors to the palette
	Replace, // the colors become the palette
}

// What the palette or swatches are called in this app's menus ("palette", "swatches").
@(private = "file")
pal_word: string

// Adds the shared items to a Presets menu just begun: pasting, copying and saving, then the saved palettes.
// `what` names the colors in the app ("swatches", "palette"); the built-in presets go after these.
palette_menu_items :: proc(what: string) {
	pal_word = what
	popup_item("Paste Colors", PAL_MENU_PASTE, tip = "Add the colors on the clipboard: copy a list of web colors (#264653, rgb(42, 157, 143), teal, ...) from a page, a palette site or a stylesheet.")
	popup_item("Replace with Pasted Colors", PAL_MENU_PASTE_REPLACE, tip = "Use the colors on the clipboard in place of these: hex codes, rgb() or hsl(), or color names.")
	popup_item("Copy Colors", PAL_MENU_COPY, tip = "Copy these colors as text, one hex code per line, to paste somewhere else.")
	popup_item("Save as Preset...", PAL_MENU_SAVE, tip = "Keep these colors as a preset of your own, to bring them back from this menu. Presets are kept as GIMP palettes in the palettes folder.")
	saved := user_palettes_list()
	if len(saved) > 0 do popup_item("Delete a Saved Preset...", PAL_MENU_DELETE, tip = "Pick one of your saved presets to remove it.")
	if len(saved) > 0 {
		popup_sep()
		for p, i in saved {
			popup_item_palette(p.name, PAL_MENU_SAVED + i, p.colors, "One of your saved presets: use its colors in place of these.")
		}
	}
	popup_sep()
}

// Whether `v` is one of the shared items.
palette_menu_owns :: proc(v: int) -> bool {
	return v >= PAL_MENU_PASTE && v < PAL_MENU_SAVED + 1000
}

// Acts on a shared item picked from the menu. `current` are the colors shown now. Returns what to do with `colors`.
palette_menu_pick :: proc(v: int, current: []Color) -> (act: Palette_Act, colors: []Color) {
	switch {
	case v == PAL_MENU_PASTE || v == PAL_MENU_PASTE_REPLACE:
		colors = clipboard_colors()
		if len(colors) == 0 {
			set_statusf("No colors found on the clipboard: copy hex codes (#ff8800), rgb(), hsl() or color names")
			return
		}
		set_statusf("Pasted %d color%s", len(colors), len(colors) == 1 ? "" : "s")
		return v == PAL_MENU_PASTE ? .Add : .Replace, colors
	case v == PAL_MENU_COPY:
		gfx_clipboard_set(colors_text(current))
		set_statusf("Copied %d color%s", len(current), len(current) == 1 ? "" : "s")
	case v == PAL_MENU_SAVE:
		palette_save_open(current)
	case v == PAL_MENU_DELETE:
		popup_begin(PAL_DELETE_ID, Rect{ui.mx, ui.my, 1, 1}, 160)
		for p, i in user_palettes_list() do popup_item_palette(fmt.tprintf("Delete %s", p.name), i, p.colors, "Remove this saved preset. Its file goes too.")
	case v >= PAL_MENU_SAVED:
		saved := user_palettes_list()
		if i := v - PAL_MENU_SAVED; i < len(saved) {
			return .Replace, saved[i].colors
		}
	}
	return
}

PAL_DELETE_ID :: 0x7a1e7_d31 | 1

// Runs every frame: the list of saved palettes opened by Delete a Saved Preset.
palette_menu_frame :: proc() {
	if ui.popup_result_id != PAL_DELETE_ID do return
	ui.popup_result_id = 0
	saved := user_palettes_list()
	if i := ui.popup_result_val; i >= 0 && i < len(saved) {
		name := strings.clone(saved[i].name, context.temp_allocator)
		if user_palette_delete(name) {
			set_statusf("Deleted the preset %s", name)
		} else {
			set_statusf("Could not delete the preset %s", name)
		}
	}
}

// ---------------------------------------------------------------------------
// Save as Preset: the name
// ---------------------------------------------------------------------------

@(private = "file")
pal_save_colors: [dynamic]Color
@(private = "file")
pal_save_focus: bool // the name field takes the keyboard when the window opens

palette_save_open :: proc(colors: []Color) {
	clear(&pal_save_colors)
	append(&pal_save_colors, ..colors)
	dialog_open(.Palette_Save)
	name := "My palette"
	for k := 2; user_palette_find(name) >= 0; k += 1 do name = fmt.tprintf("My palette %d", k)
	name_set(&dialog.name, name)
	pal_save_focus = true
}

dlg_palette_save :: proc() {
	c := dialog_frame("Save as Preset", 300, 112)
	NAME_TIP :: "The preset's name in the Presets menu. A preset with the same name is replaced."
	tip_text(c.x, c.y + 3, "Name", C_TEXT, {"Preset name", NAME_TIP})
	fr := Rect{c.x + 50, c.y, c.w - 50, 14}
	if pal_save_focus {
		// typing replaces the suggested name
		pal_save_focus = false
		ui.focus_id = make_id(fr, "text")
		ui.sel_all = true
		ui.caret = dialog.name.n
		caret_show()
	}
	text_field(fr, &dialog.name, {"Preset name", NAME_TIP})
	// the colors that will be saved
	cell: i32 = 12
	n := min(len(pal_save_colors), int((c.w) / cell) * 2)
	for col, i in pal_save_colors[:n] {
		x := c.x + i32(i) % (c.w / cell) * cell
		y := c.y + 22 + i32(i) / (c.w / cell) * cell
		draw_rrect(f32(x), f32(y), f32(cell - 2), f32(cell - 2), 2, col)
	}
	name := palette_clean_name(name_str(&dialog.name))
	exists := name != "" && user_palette_find(name) >= 0
	if exists do text(c.x, c.y + 52, fmt.tprintf("Replaces the preset %s.", name), C_TEXT_DIM)
	ok, cancel := dialog_buttons(c, "Save the preset (Enter).", exists ? "Replace" : "Save")
	if cancel do dialog_close()
	if ok && name != "" {
		if user_palette_save(name, pal_save_colors[:]) {
			set_statusf("Saved the preset %s (%d colors)", name, len(pal_save_colors))
		} else {
			set_statusf("Could not save the preset %s", name)
		}
		dialog_close()
	}
}
