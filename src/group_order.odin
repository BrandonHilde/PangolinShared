package pangolin

import "core:slice"

import oui "odinui:odinui"

// ---------------------------------------------------------------------------
// The order of tool groups and of the tools in them.
//
// Groups are dragged by their header to another place in the toolbar (group_drag_*). Each app moves its own
// `tool_groups` (they differ) and fixes the indices it keeps into them.
//
// Tools are kept next to their relatives: each app defines TOOL_KIND, a number per tool (selection tools share one,
// painting tools another, ...). The + menu lists tools kind by kind (tools_by_kind), and a tool added to a group
// goes in beside the group's tools of the same kind (tool_list_insert).
// ---------------------------------------------------------------------------

// Every tool, kind by kind, in the order of the Tool enum within a kind (temp memory).
tools_by_kind :: proc() -> []Tool {
	out := make([dynamic]Tool, 0, len(Tool), context.temp_allocator)
	for t in Tool do append(&out, t)
	slice.stable_sort_by(out[:], proc(a, b: Tool) -> bool {return TOOL_KIND[a] < TOOL_KIND[b]})
	return out[:]
}

// Adds `t` to a group's tools beside those of the same kind, in their usual order; a kind the group doesn't have
// yet goes at the end.
tool_list_insert :: proc(tools: ^[dynamic]Tool, t: Tool) {
	at := -1
	for x, i in tools {
		if TOOL_KIND[x] != TOOL_KIND[t] do continue
		if at < 0 do at = i // before the first of its kind, unless one of them comes before it
		if x < t do at = i + 1
	}
	if at < 0 {
		append(tools, t)
	} else {
		inject_at(tools, at, t)
	}
}

// The + menu's Tools column: the tools for which `show` is true, kind by kind with a line between kinds.
popup_tools_by_kind :: proc(show: proc(t: Tool, data: rawptr) -> bool, data: rawptr) {
	kind := -1
	for t in tools_by_kind() {
		if !show(t, data) do continue
		if kind >= 0 && TOOL_KIND[t] != kind do popup_sep()
		kind = TOOL_KIND[t]
		popup_item_icon(TOOL_NAMES[t], int(t), TOOL_ICONS[t], TOOL_HELP[t])
	}
}

// ---------------------------------------------------------------------------
// Dragging a group by its header
// ---------------------------------------------------------------------------

Group_Drag :: struct {
	from:  int, // the group pressed on, or -1
	y0:    i32,
	on:    bool, // it has moved far enough to be a drag rather than a click
	slot:  int, // where it would land: before group `slot` (the number of groups: after the last); -1 none
	rects: [dynamic]Rect, // the groups' boxes, from the last layout
}

group_drag := Group_Drag {
	from = -1,
	slot = -1,
}

// The class a group's element gets while one is dragged: dimmed if it is the one being dragged, a line above or
// below it where the drag would put it. `n` is the number of groups.
group_drag_class :: proc(gi, n: int) -> string {
	d := &group_drag
	if d.from < 0 || !d.on do return ""
	if gi == d.from do return "drag-from"
	if d.slot < 0 || d.slot == d.from || d.slot == d.from + 1 do return ""
	if d.slot == gi do return "drop-above"
	if d.slot == n && gi == n - 1 do return "drop-below"
	return ""
}

// Called for each group, in order, with its element, its header and the header's keycap (which keeps its clicks).
group_drag_track :: proc(gi: int, grp, hdr, keycap: ^oui.Node) {
	if gi == 0 do clear(&group_drag.rects)
	append(&group_drag.rects, oui_rect(grp))
	if hdr == nil || !hdr.hovered || (keycap != nil && keycap.hovered) || popup.open do return
	if ui.pressed[0] {
		group_drag.from, group_drag.y0, group_drag.on, group_drag.slot = gi, ui.my, false, -1
	}
}

// Called after the groups: follows the pointer, and gives the move when a group is dropped somewhere else
// (`to` is its index afterwards).
group_drag_update :: proc(n: int) -> (from, to: int, moved: bool) {
	d := &group_drag
	if d.from < 0 do return
	if d.from >= n || n != len(d.rects) {
		d.from, d.on, d.slot = -1, false, -1
		return
	}
	if !d.on && ui.down[0] && abs(ui.my - d.y0) > 4 do d.on = true
	if d.on {
		d.slot = n
		for r, i in d.rects {
			if ui.my < r.y + r.h / 2 {
				d.slot = i
				break
			}
		}
		ui.cursor = .RESIZE_ALL
	}
	if !ui.down[0] {
		if d.on && d.slot >= 0 && d.slot != d.from && d.slot != d.from + 1 {
			from, to, moved = d.from, d.slot > d.from ? d.slot - 1 : d.slot, true
		}
		d.from, d.on, d.slot = -1, false, -1
	}
	return
}

// Where index `i` into the groups is after the group at `from` moved to `to` (-1 stays -1).
group_index_moved :: proc(i, from, to: int) -> int {
	switch {
	case i < 0:
		return i
	case i == from:
		return to
	case from < to && i > from && i <= to:
		return i - 1
	case to < from && i >= to && i < from:
		return i + 1
	}
	return i
}
