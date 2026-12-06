package pangolin

import "base:runtime"
import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"

// MCP server: AI agents (Claude Code, Claude Desktop, any Model Context Protocol client) use the app as an API. The
// agent starts the app with --mcp and speaks JSON-RPC 2.0 to it over stdin and stdout, one message per line (the MCP
// stdio transport). With --mcp alone there's no window: the agent works on its own documents, and the user's settings
// are read but never written. With --mcp --show the usual window opens as well, so the user can watch the agent work
// and step in; requests then run between frames.
//
// The operations are the macro nodes (each app's macro_catalogue): every one already runs without a dialog, takes its
// settings as text and reports why it failed. run_operations runs a list of them as one macro, so it's one undo step
// and puts the document back if a step fails. The document tools (open, save, export, image, info, undo) and anything
// only one app has (painting strokes, setting pixels, drawing paths) call the app's side, in its own mcp_app.odin:
//
//   mcp_app_instructions :: proc() -> string                 // what the app is and how to use it, for the agent
//   mcp_app_tools   :: proc(out: ^[dynamic]Mcp_Tool)         // appends the tools only this app has
//   mcp_app_doc_info :: proc(sb: ^strings.Builder)           // the open document as a JSON object
//   mcp_app_pixels  :: proc(layer: int) -> (pix: []Color, w, h: int, msg: string)
//                                                            // the picture (layer -1) or one layer, as now shown; the caller frees pix
//   mcp_app_new     :: proc(w, h: int, bg: Color, args: json.Object) -> (ok: bool, msg: string)
//   mcp_app_open    :: proc(path: string) -> (ok: bool, msg: string)
//   mcp_app_save    :: proc(path: string) -> (ok: bool, msg: string)   // "": to the document's own file
//   mcp_app_export  :: proc(path: string, scale_pct: int) -> (ok: bool, msg: string)  // the format from the extension
//   mcp_app_docs    :: proc() -> (names: []string, active: int)        // the open documents (temp memory)
//   mcp_app_switch  :: proc(i: int) -> bool
//   mcp_app_close   :: proc(discard: bool) -> (ok: bool, msg: string)  // the active document
//   mcp_app_undo    :: proc(redo: bool) -> bool

MCP_PROTOCOL :: "2025-06-18" // answered when the client asks for one we don't know
MCP_PROTOCOLS := [?]string{"2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25"}
MCP_IMAGE_MAX :: 1024 // get_image's default longest side
MCP_IMAGE_SMALL :: 512 // a smaller picture is shown bigger, by whole steps, so single pixels can be seen
MCP_READ_MAX :: 4096 // read_pixels: most pixels in one call

mcp_on: bool // started with --mcp: requests come in on stdin

Mcp_Content :: struct {
	text:  string, // the text; base64 PNG for an image
	image: bool,
}

Mcp_Result :: struct {
	content: [dynamic]Mcp_Content,
	error:   bool,
}

Mcp_Tool :: struct {
	name:      string,
	title:     string,
	help:      string,
	schema:    string, // JSON Schema of the arguments (an object)
	read_only: bool, // doesn't change any document
	call:      proc(args: json.Object, r: ^Mcp_Result),
}

// ---------------------------------------------------------------------------
// Results and arguments
// ---------------------------------------------------------------------------

mcp_text :: proc(r: ^Mcp_Result, s: string) {
	append(&r.content, Mcp_Content{text = strings.clone(s, context.temp_allocator)})
}

mcp_textf :: proc(r: ^Mcp_Result, format: string, args: ..any) {
	append(&r.content, Mcp_Content{text = fmt.tprintf(format, ..args)})
}

mcp_fail :: proc(r: ^Mcp_Result, s: string) {
	mcp_text(r, s)
	r.error = true
}

mcp_failf :: proc(r: ^Mcp_Result, format: string, args: ..any) {
	mcp_textf(r, format, ..args)
	r.error = true
}

mcp_png :: proc(r: ^Mcp_Result, png: []u8) {
	append(&r.content, Mcp_Content{text = base64.encode(png, allocator = context.temp_allocator), image = true})
}

mcp_arg_num :: proc(args: json.Object, key: string) -> (f64, bool) {
	#partial switch v in args[key] {
	case json.Integer:
		return f64(v), true
	case json.Float:
		return v, true
	}
	return 0, false
}

mcp_arg_int :: proc(args: json.Object, key: string, def: int) -> int {
	n, ok := mcp_arg_num(args, key)
	return ok ? int(math.round(n)) : def
}

mcp_arg_str :: proc(args: json.Object, key: string) -> (string, bool) {
	s, ok := args[key].(json.String)
	return string(s), ok
}

mcp_arg_bool :: proc(args: json.Object, key: string, def: bool) -> bool {
	b, ok := args[key].(json.Boolean)
	return ok ? bool(b) : def
}

// A color from a JSON value: "#rrggbb", "#rrggbbaa", "rgb(...)", a CSS name, or [r, g, b] / [r, g, b, a] (0..255).
mcp_color :: proc(v: json.Value) -> (c: Color, ok: bool) {
	#partial switch x in v {
	case json.String:
		if strings.equal_fold(string(x), "transparent") do return {}, true
		return css_color_parse(string(x))
	case json.Array:
		if len(x) < 3 || len(x) > 4 do return
		ch := [4]int{0, 0, 0, 255}
		for e, i in x {
			n: f64
			#partial switch y in e {
			case json.Integer:
				n = f64(y)
			case json.Float:
				n = y
			case:
				return
			}
			ch[i] = clamp(int(math.round(n)), 0, 255)
		}
		return Color{u8(ch[0]), u8(ch[1]), u8(ch[2]), u8(ch[3])}, true
	}
	return
}

mcp_arg_color :: proc(args: json.Object, key: string, def: Color) -> (c: Color, ok: bool) {
	v, has := args[key]
	if !has do return def, true
	return mcp_color(v)
}

// Points from [[x, y], ...] or [x, y, x, y, ...] (temp memory).
mcp_points :: proc(v: json.Value) -> (pts: []Vec2, ok: bool) {
	arr, aok := v.(json.Array)
	if !aok do return
	out := make([dynamic]Vec2, context.temp_allocator)
	num :: proc(e: json.Value) -> (f32, bool) {
		#partial switch y in e {
		case json.Integer:
			return f32(y), true
		case json.Float:
			return f32(y), true
		}
		return 0, false
	}
	if len(arr) > 0 {
		if _, flat := num(arr[0]); flat {
			if len(arr) % 2 != 0 do return
			for i := 0; i < len(arr); i += 2 {
				x := num(arr[i]) or_return
				y := num(arr[i + 1]) or_return
				append(&out, Vec2{x, y})
			}
			return out[:], true
		}
	}
	for e in arr {
		p := e.(json.Array) or_return
		if len(p) < 2 do return
		x := num(p[0]) or_return
		y := num(p[1]) or_return
		append(&out, Vec2{x, y})
	}
	return out[:], true
}

// Writes `s` as a JSON string.
json_str :: proc(sb: ^strings.Builder, s: string) {
	strings.write_byte(sb, '"')
	for r in s {
		switch r {
		case '"':
			strings.write_string(sb, `\"`)
		case '\\':
			strings.write_string(sb, `\\`)
		case '\n':
			strings.write_string(sb, `\n`)
		case '\r':
			strings.write_string(sb, `\r`)
		case '\t':
			strings.write_string(sb, `\t`)
		case 0 ..< 0x20, 0x2028, 0x2029:
			fmt.sbprintf(sb, `\u%04x`, int(r))
		case:
			strings.write_rune(sb, r)
		}
	}
	strings.write_byte(sb, '"')
}

json_color :: proc(sb: ^strings.Builder, c: Color) {
	if c.a == 255 {
		fmt.sbprintf(sb, `"#%02x%02x%02x"`, c.r, c.g, c.b)
	} else {
		fmt.sbprintf(sb, `"#%02x%02x%02x%02x"`, c.r, c.g, c.b, c.a)
	}
}

// ---------------------------------------------------------------------------
// Transport: a thread reads lines from stdin, the main thread answers them
// ---------------------------------------------------------------------------

@(private = "file")
mq: struct {
	mutex: sync.Mutex,
	cond:  sync.Cond,
	lines: [dynamic]string, // heap memory, freed once handled
	eof:   bool,
}

@(private = "file")
mcp_reader :: proc() {
	buf := make([]u8, 1 << 16)
	line := make([dynamic]u8)
	push :: proc(line: ^[dynamic]u8) {
		s := strings.trim_space(string(line[:]))
		if s != "" {
			sync.mutex_lock(&mq.mutex)
			append(&mq.lines, strings.clone(s))
			sync.cond_signal(&mq.cond)
			sync.mutex_unlock(&mq.mutex)
		}
		clear(line)
	}
	for {
		n, err := os.read(os.stdin, buf)
		for b in buf[:max(n, 0)] {
			if b == '\n' {
				push(&line)
			} else {
				append(&line, b)
			}
		}
		if n <= 0 || err != nil do break
	}
	push(&line)
	sync.mutex_lock(&mq.mutex)
	mq.eof = true
	sync.cond_signal(&mq.cond)
	sync.mutex_unlock(&mq.mutex)
}

// Starts reading requests. The app then calls mcp_poll each frame, or mcp_serve with no window.
mcp_start :: proc() {
	mcp_on = true
	thread.create_and_start(mcp_reader, context, self_cleanup = true)
}

// Answers the requests that have come in (the window's main loop, each frame). False once stdin has closed.
mcp_poll :: proc() -> bool {
	if !mcp_on do return false
	sync.mutex_lock(&mq.mutex)
	lines := mq.lines
	mq.lines = {}
	eof := mq.eof
	sync.mutex_unlock(&mq.mutex)
	for l in lines {
		if out := mcp_answer(l); out != "" do mcp_send(out)
		delete(l)
	}
	delete(lines)
	return !eof
}

// Answers requests until stdin closes (no window).
mcp_serve :: proc() {
	for {
		sync.mutex_lock(&mq.mutex)
		for len(mq.lines) == 0 && !mq.eof do sync.cond_wait(&mq.cond, &mq.mutex)
		if len(mq.lines) == 0 {
			sync.mutex_unlock(&mq.mutex)
			return
		}
		l := pop_front(&mq.lines)
		sync.mutex_unlock(&mq.mutex)
		if out := mcp_answer(l); out != "" do mcp_send(out)
		delete(l)
		free_all(context.temp_allocator)
	}
}

@(private = "file")
mcp_send :: proc(s: string) {
	out := strings.concatenate({s, "\n"}, context.temp_allocator)
	os.write(os.stdout, transmute([]u8)out)
	os.flush(os.stdout)
}

@(private = "file")
mcp_id_text :: proc(id: json.Value) -> string {
	#partial switch v in id {
	case json.Integer:
		return fmt.tprintf("%d", v)
	case json.Float:
		return fmt.tprintf("%v", v)
	case json.String:
		sb := strings.builder_make(context.temp_allocator)
		json_str(&sb, string(v))
		return strings.to_string(sb)
	}
	return "null"
}

@(private = "file")
mcp_error_json :: proc(id: string, code: int, msg: string) -> string {
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, `{{"jsonrpc":"2.0","id":%s,"error":{{"code":%d,"message":`, id, code)
	json_str(&sb, msg)
	strings.write_string(&sb, "}}")
	return strings.to_string(sb)
}

@(private = "file")
mcp_result_json :: proc(id: string, result: string) -> string {
	return fmt.tprintf(`{{"jsonrpc":"2.0","id":%s,"result":%s}}`, id, result)
}

// The answer to one JSON-RPC message (or batch) as one line of JSON, or "" when there's nothing to answer (a
// notification). Used by stdio and by the local API's /mcp (temp memory).
mcp_answer :: proc(line: string) -> string {
	v, err := json.parse_string(line, parse_integers = true, allocator = context.temp_allocator)
	if err != nil do return mcp_error_json("null", -32700, "parse error")
	#partial switch msg in v {
	case json.Array:
		// a batch (2025-03-26): each request in turn, the answers in one array
		sb := strings.builder_make(context.temp_allocator)
		n := 0
		for m in msg {
			o, ok := m.(json.Object)
			out := ok ? mcp_message(o) : mcp_error_json("null", -32600, "invalid request")
			if out == "" do continue
			strings.write_byte(&sb, n == 0 ? '[' : ',')
			strings.write_string(&sb, out)
			n += 1
		}
		if n == 0 do return ""
		strings.write_byte(&sb, ']')
		return strings.to_string(sb)
	case json.Object:
		return mcp_message(msg)
	}
	return mcp_error_json("null", -32600, "invalid request")
}

@(private = "file")
mcp_message :: proc(msg: json.Object) -> string {
	method, _ := msg["method"].(json.String)
	idv, has_id := msg["id"]
	if !has_id || method == "" do return "" // a notification, or a response to us: nothing to answer
	id := mcp_id_text(idv)
	params, _ := msg["params"].(json.Object)
	switch method {
	case "initialize":
		want, _ := params["protocolVersion"].(json.String)
		ver := MCP_PROTOCOL
		for p in MCP_PROTOCOLS do if p == string(want) do ver = p
		sb := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&sb, `{{"protocolVersion":"%s","capabilities":{{"tools":{{"listChanged":false}}}},"serverInfo":{{"name":`, ver)
		json_str(&sb, fmt.tprintf("pangolin-%s", macro_app_id()))
		strings.write_string(&sb, `,"title":`)
		json_str(&sb, APP_NAME)
		strings.write_string(&sb, `,"version":`)
		json_str(&sb, APP_VERSION)
		strings.write_string(&sb, `},"instructions":`)
		json_str(&sb, mcp_instructions())
		strings.write_string(&sb, "}")
		return mcp_result_json(id, strings.to_string(sb))
	case "ping":
		return mcp_result_json(id, "{}")
	case "tools/list":
		return mcp_result_json(id, mcp_tools_json())
	case "tools/call":
		name, _ := params["name"].(json.String)
		args, _ := params["arguments"].(json.Object)
		r, found := mcp_call_tool(string(name), args)
		if !found do return mcp_error_json(id, -32602, fmt.tprintf("unknown tool: %s", name))
		return mcp_result_json(id, mcp_result_text(&r, true))
	case "resources/list":
		return mcp_result_json(id, `{"resources":[]}`)
	case "prompts/list":
		return mcp_result_json(id, `{"prompts":[]}`)
	}
	return mcp_error_json(id, -32601, fmt.tprintf("method not found: %s", method))
}

// Runs tool `name` (found: there is one by that name).
mcp_call_tool :: proc(name: string, args_in: json.Object) -> (r: Mcp_Result, found: bool) {
	t := mcp_tool_find(name)
	if t == nil do return
	args := args_in
	if args == nil do args = make(json.Object, context.temp_allocator)
	r.content = make([dynamic]Mcp_Content, context.temp_allocator)
	// an argument the tool doesn't have is a mistake, not something to skip: say so, with the ones it has
	if t.schema != "" && len(args) > 0 {
		sv, err := json.parse_string(t.schema, allocator = context.temp_allocator)
		so, _ := sv.(json.Object)
		props, pok := so["properties"].(json.Object)
		if err == nil && pok {
			for k in args {
				if k in props do continue
				sb := strings.builder_make(context.temp_allocator)
				fmt.sbprintf(&sb, "%s has no argument %q. Its arguments:", t.name, k)
				keys := make([dynamic]string, context.temp_allocator)
				for p in props do append(&keys, p)
				slice.sort(keys[:])
				for p in keys do fmt.sbprintf(&sb, " %s", p)
				mcp_fail(&r, strings.to_string(sb))
				return r, true
			}
		}
	}
	t.call(args, &r)
	if len(r.content) == 0 do mcp_text(&r, "Done.")
	mcp_history_note(t, args, &r)
	return r, true
}

// A tool's result as MCP's CallToolResult JSON. Without `images`, a picture is described instead of included, with
// where to fetch it (the local API's plain HTTP calls, read by agents through a shell).
mcp_result_text :: proc(r: ^Mcp_Result, images: bool) -> string {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"content":[`)
	for c, i in r.content {
		if i > 0 do strings.write_byte(&sb, ',')
		switch {
		case c.image && images:
			fmt.sbprintf(&sb, `{{"type":"image","mimeType":"image/png","data":"%s"}}`, c.text)
		case c.image:
			strings.write_string(&sb, `{"type":"text","text":"[a PNG picture: download it with GET /image.png, which takes the same arguments as get_image in its query]"}`)
		case:
			strings.write_string(&sb, `{"type":"text","text":`)
			json_str(&sb, c.text)
			strings.write_byte(&sb, '}')
		}
	}
	fmt.sbprintf(&sb, `],"isError":%v}}`, r.error)
	return strings.to_string(sb)
}

// ---------------------------------------------------------------------------
// Tools
// ---------------------------------------------------------------------------

@(private = "file")
tools: [dynamic]Mcp_Tool

mcp_tools :: proc() -> []Mcp_Tool {
	if len(tools) == 0 {
		mcp_shared_tools(&tools)
		mcp_app_tools(&tools)
	}
	return tools[:]
}

mcp_tool_find :: proc(name: string) -> ^Mcp_Tool {
	for &t in mcp_tools() do if t.name == name do return &t
	return nil
}

mcp_tools_json :: proc() -> string {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"tools":[`)
	for t, i in mcp_tools() {
		if i > 0 do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `{"name":`)
		json_str(&sb, t.name)
		strings.write_string(&sb, `,"title":`)
		json_str(&sb, t.title)
		strings.write_string(&sb, `,"description":`)
		json_str(&sb, t.help)
		strings.write_string(&sb, `,"inputSchema":`)
		// one message per line: a schema written over several lines in the source is joined up
		schema, _ := strings.remove_all(t.schema != "" ? t.schema : `{"type":"object","properties":{}}`, "\n", context.temp_allocator)
		strings.write_string(&sb, schema)
		fmt.sbprintf(&sb, `,"annotations":{{"readOnlyHint":%v,"destructiveHint":false,"openWorldHint":false}}}}`, t.read_only)
	}
	strings.write_string(&sb, "]}")
	return strings.to_string(sb)
}

mcp_instructions :: proc() -> string {
	return fmt.tprintf(
		`%s %s, used by an AI agent. %s

How to work:
- document_info shows the open document; get_image shows it as a picture. Look after each change you can't be sure of.
- list_operations lists what the app can do (each operation's id and settings); run_operations runs a list of them as one undo step, and if a step fails the document is left as it was. Settings take numbers, true/false, choice names and colors ("#ff8800", "rgb(...)", CSS names).
- Saved macros run with run_macro; list_macros lists them.
- Coordinates are document pixels, x to the right and y down from the top-left corner.
- Nothing is saved until you call save_document or export_image.`,
		APP_NAME, APP_VERSION, mcp_app_instructions())
}

@(private = "file")
mcp_shared_tools :: proc(out: ^[dynamic]Mcp_Tool) {
	// appended here: a slice literal lives on this proc's stack
	append(out, ..[]Mcp_Tool {
		{
			name = "document_info",
			title = "Document info",
			help = "The open document: its size, file, layers (and which are selected), frames, selection and colors, as JSON. Call it first, and after changes.",
			read_only = true,
			call = proc(args: json.Object, r: ^Mcp_Result) {
				sb := strings.builder_make(context.temp_allocator)
				mcp_app_doc_info(&sb)
				mcp_text(r, strings.to_string(sb))
			},
		},
		{
			name = "get_image",
			title = "See the document",
			help = "A PNG of the document as it looks now (the visible layers of the current frame), or of one layer. Large documents are scaled down to max_size; small ones (pixel art) are scaled up by whole steps so each pixel is visible.",
			schema = `{"type":"object","properties":{"max_size":{"type":"integer","minimum":16,"maximum":4096,"description":"Longest side of the picture, in pixels (default 1024)."},"layer":{"type":"integer","minimum":0,"description":"Only this layer (its index in document_info's layers list). Leave out for the whole picture."},"upscale":{"type":"boolean","description":"Scale small documents up so single pixels can be seen (default true)."}}}`,
			read_only = true,
			call = mcp_get_image,
		},
		{
			name = "read_pixels",
			title = "Read pixel colors",
			help = "Exact colors of a rectangle of the document (the visible picture, or one layer), as rows of hex codes #rrggbbaa. At most 4096 pixels per call.",
			schema = `{"type":"object","properties":{"x":{"type":"integer"},"y":{"type":"integer"},"width":{"type":"integer","minimum":1},"height":{"type":"integer","minimum":1},"layer":{"type":"integer","minimum":0,"description":"Only this layer. Leave out for the whole picture."}},"required":["x","y","width","height"]}`,
			read_only = true,
			call = mcp_read_pixels,
		},
		{
			name = "list_operations",
			title = "List operations",
			help = "What the app can do to the document: every operation's id, with its settings. With no arguments, a compact list of ids grouped by category; pass category or search to see each operation's settings (types, ranges, choices, defaults) in full.",
			schema = `{"type":"object","properties":{"category":{"type":"string","description":"Only this category, e.g. Select, Layer, Filter."},"search":{"type":"string","description":"Only operations whose id, name or description contains this."},"detail":{"type":"boolean","description":"Show every operation's settings in full even without a filter."}}}`,
			read_only = true,
			call = mcp_list_operations,
		},
		{
			name = "run_operations",
			title = "Run operations",
			help = "Runs operations from list_operations in order, as one undo step. If one fails, the document goes back to how it was before the first, and the error says which step and why. Settings left out take their defaults.",
			schema = `{"type":"object","properties":{"steps":{"type":"array","minItems":1,"items":{"type":"object","properties":{"op":{"type":"string","description":"An operation id, e.g. sel.Rect or fx.Gaussian_Blur."},"settings":{"type":"object","description":"Setting key to value: a number, true/false, a choice's name, a color string or text.","additionalProperties":true}},"required":["op"]}}},"required":["steps"]}`,
			call = mcp_run_operations,
		},
		{
			name = "list_macros",
			title = "List macros",
			help = "The user's saved macros (node graphs of operations), with when each runs and its steps.",
			read_only = true,
			call = mcp_list_macros,
		},
		{
			name = "run_macro",
			title = "Run a macro",
			help = "Runs a saved macro by name, or a macro given as .pmacro text, as one undo step.",
			schema = `{"type":"object","properties":{"name":{"type":"string","description":"A saved macro's name (list_macros)."},"text":{"type":"string","description":"A whole .pmacro file, instead of a name."}}}`,
			call = mcp_run_macro,
		},
		{
			name = "new_document",
			title = "New document",
			help = "Opens a new, empty document and makes it the active one.",
			schema = mcp_new_schema(),
			call = proc(args: json.Object, r: ^Mcp_Result) {
				w, h := mcp_arg_int(args, "width", 0), mcp_arg_int(args, "height", 0)
				if w < 1 || h < 1 || w > 16000 || h > 16000 {
					mcp_fail(r, "width and height must be 1..16000")
					return
				}
				bg, ok := mcp_arg_color(args, "background", {255, 255, 255, 255})
				if !ok {
					mcp_fail(r, "background is not a color")
					return
				}
				if ok, msg := mcp_app_new(w, h, bg, args); !ok {
					mcp_fail(r, msg)
					return
				}
				mcp_doc_summary(r)
			},
		},
		{
			name = "open_document",
			title = "Open a file",
			help = "Opens a file (the app's own format or an image) as a new active document. Use an absolute path.",
			schema = `{"type":"object","properties":{"path":{"type":"string"}},"required":["path"]}`,
			call = proc(args: json.Object, r: ^Mcp_Result) {
				p, _ := mcp_arg_str(args, "path")
				if p == "" {
					mcp_fail(r, "path is required")
					return
				}
				if ok, msg := mcp_app_open(p); !ok {
					mcp_fail(r, msg)
					return
				}
				mcp_doc_summary(r)
			},
		},
		{
			name = "save_document",
			title = "Save",
			help = "Saves the active document in the app's own format, with all its layers. Without a path it goes to the document's own file; with one, the document then belongs to that file.",
			schema = `{"type":"object","properties":{"path":{"type":"string","description":"Absolute path. Leave out to save to the document's own file."}}}`,
			call = proc(args: json.Object, r: ^Mcp_Result) {
				p, _ := mcp_arg_str(args, "path")
				ok, msg := mcp_app_save(p)
				if !ok do r.error = true
				mcp_text(r, msg)
			},
		},
		{
			name = "export_image",
			title = "Export",
			help = "Writes a flat copy of the active document to a file, in the format its extension names (png, jpg, webp, gif, ...). The document itself is unchanged.",
			schema = `{"type":"object","properties":{"path":{"type":"string","description":"Absolute path; the extension picks the format."},"scale":{"type":"integer","minimum":1,"maximum":10000,"description":"Size as a percentage of the document (default 100)."}},"required":["path"]}`,
			call = proc(args: json.Object, r: ^Mcp_Result) {
				p, _ := mcp_arg_str(args, "path")
				if p == "" {
					mcp_fail(r, "path is required")
					return
				}
				ok, msg := mcp_app_export(p, mcp_arg_int(args, "scale", 100))
				if !ok do r.error = true
				mcp_text(r, msg)
			},
		},
		{
			name = "list_documents",
			title = "List open documents",
			help = "The open documents, and which one is active (the one every other tool works on).",
			read_only = true,
			call = proc(args: json.Object, r: ^Mcp_Result) {
				names, active := mcp_app_docs()
				sb := strings.builder_make(context.temp_allocator)
				for n, i in names do fmt.sbprintf(&sb, "%s%d: %s\n", i == active ? "* " : "  ", i, n)
				mcp_text(r, strings.to_string(sb))
			},
		},
		{
			name = "switch_document",
			title = "Switch document",
			help = "Makes another open document the active one, by its index in list_documents.",
			schema = `{"type":"object","properties":{"index":{"type":"integer","minimum":0}},"required":["index"]}`,
			call = proc(args: json.Object, r: ^Mcp_Result) {
				if !mcp_app_switch(mcp_arg_int(args, "index", -1)) {
					mcp_fail(r, "no document has that index: see list_documents")
					return
				}
				mcp_doc_summary(r)
			},
		},
		{
			name = "close_document",
			title = "Close document",
			help = "Closes the active document. One with unsaved changes needs discard: true. Closing the last one leaves a new empty document.",
			schema = `{"type":"object","properties":{"discard":{"type":"boolean","description":"Close it even with unsaved changes, losing them."}}}`,
			call = proc(args: json.Object, r: ^Mcp_Result) {
				ok, msg := mcp_app_close(mcp_arg_bool(args, "discard", false))
				if !ok {
					mcp_fail(r, msg)
					return
				}
				mcp_doc_summary(r)
			},
		},
		{
			name = "undo",
			title = "Undo",
			help = "Undoes the last change (a whole run_operations call or drawing call is one change). With to, undoes back to that point: an undo_steps number from history.",
			schema = `{"type":"object","properties":{"steps":{"type":"integer","minimum":1,"description":"How many changes to undo (default 1)."},"to":{"type":"integer","minimum":0,"description":"Undo until the document's undo_steps is this: the number history shows for the change to go back to just after."}}}`,
			call = proc(args: json.Object, r: ^Mcp_Result) {mcp_undo(args, r, false)},
		},
		{
			name = "redo",
			title = "Redo",
			help = "Redoes what undo took back. With to, redoes up to that point: an undo_steps number from history.",
			schema = `{"type":"object","properties":{"steps":{"type":"integer","minimum":1,"description":"How many changes to redo (default 1)."},"to":{"type":"integer","minimum":0,"description":"Redo until the document's undo_steps is this."}}}`,
			call = proc(args: json.Object, r: ^Mcp_Result) {mcp_undo(args, r, true)},
		},
		{
			name = "history",
			title = "History",
			help = "The changes you made this session, oldest first, each with the document's undo_steps just after it, and which are now undone. undo with to goes back to just after one of them.",
			read_only = true,
			call = mcp_history,
		},
	})
}

@(private = "file")
mcp_new_schema :: proc() -> string {
	return `{"type":"object","properties":{"width":{"type":"integer","minimum":1,"maximum":16000},"height":{"type":"integer","minimum":1,"maximum":16000},"background":{"description":"Background color, or \"transparent\" (default white).","type":["string","array"]}},"required":["width","height"]}`
}

// A short line about the active document after a change: name, size, the active layer, selection and undo count.
// document_info has the rest.
mcp_doc_summary :: proc(r: ^Mcp_Result) {
	sb := strings.builder_make(context.temp_allocator)
	mcp_app_doc_info(&sb)
	full := strings.to_string(sb)
	v, err := json.parse_string(full, parse_integers = true, allocator = context.temp_allocator)
	o, ok := v.(json.Object)
	if err != nil || !ok {
		mcp_text(r, full)
		return
	}
	num :: proc(v: json.Value) -> string {
		#partial switch x in v {
		case json.Integer:
			return fmt.tprintf("%d", x)
		case json.Float:
			return macro_num_text(x)
		}
		return "?"
	}
	out := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&out, "Now: %q%s %sx%s", o["name"].(json.String) or_else "", (o["modified"].(json.Boolean) or_else false) ? " (unsaved)" : "", num(o["width"]), num(o["height"]))
	if layers, lok := o["layers"].(json.Array); lok {
		ai := int(o["active_layer"].(json.Integer) or_else -1)
		if ai >= 0 && ai < len(layers) {
			l, _ := layers[ai].(json.Object)
			fmt.sbprintf(&out, ", active layer %d %q of %d", ai, l["name"].(json.String) or_else "", len(layers))
		} else {
			fmt.sbprintf(&out, ", %d layers", len(layers))
		}
	} else if objs, ook := o["objects"].(json.Array); ook {
		fmt.sbprintf(&out, ", %d object%s", len(objs), len(objs) == 1 ? "" : "s")
	}
	if frames, fok := o["frames"].(json.Integer); fok && frames > 1 {
		fmt.sbprintf(&out, ", frame %d of %d", int(o["active_frame"].(json.Integer) or_else 0) + 1, frames)
	}
	#partial switch sel in o["selection"] {
	case json.Object:
		fmt.sbprintf(&out, ", selection x=%s y=%s %sx%s", num(sel["x"]), num(sel["y"]), num(sel["width"]), num(sel["height"]))
	case json.Array:
		fmt.sbprintf(&out, ", %d selected", len(sel))
	case json.Null:
		strings.write_string(&out, ", nothing selected")
	}
	fmt.sbprintf(&out, ", undo_steps %s.", num(o["undo_steps"]))
	mcp_text(r, strings.to_string(out))
}

// Why an operation can't run while a window is open in the app, naming it (`kind` is the app's Dialog_Kind).
mcp_window_open :: proc(kind: any) -> string {
	name, _ := strings.replace_all(fmt.tprintf("%v", kind), "_", " ", context.temp_allocator)
	switch name {
	case "Prefs":
		name = "Preferences"
	case "Fx":
		name = "effect"
	}
	return fmt.tprintf("the %s window is open in the app: it has to be closed first", name)
}

@(private = "file")
mcp_undo :: proc(args: json.Object, r: ^Mcp_Result, redo: bool) {
	n := max(mcp_arg_int(args, "steps", 1), 1)
	if to, has := mcp_arg_num(args, "to"); has {
		_, now := mcp_doc_state()
		n = redo ? int(to) - now : now - int(to)
		if n <= 0 {
			mcp_failf(r, "undo_steps is %d already: %s", now, redo ? "redo goes up from there, to a larger number" : "undo goes down from there, to a smaller number")
			return
		}
	}
	done := 0
	for done < n && mcp_app_undo(redo) do done += 1
	if done == 0 {
		mcp_fail(r, redo ? "nothing to redo" : "nothing to undo")
		return
	}
	mcp_textf(r, "%s %d change%s%s.", redo ? "Redid" : "Undid", done, done == 1 ? "" : "s", done < n ? fmt.tprintf(" (there were no more to %s)", redo ? "redo" : "undo") : "")
	mcp_doc_summary(r)
}

// The active document's name and undo_steps, from document_info.
mcp_doc_state :: proc() -> (name: string, undo: int) {
	sb := strings.builder_make(context.temp_allocator)
	mcp_app_doc_info(&sb)
	v, err := json.parse_string(strings.to_string(sb), parse_integers = true, allocator = context.temp_allocator)
	o, ok := v.(json.Object)
	if err != nil || !ok do return
	name = string(o["name"].(json.String) or_else "")
	undo = int(o["undo_steps"].(json.Integer) or_else 0)
	return
}

// The changes the agent made: what each was, and the document's undo_steps just after it.
Mcp_Step :: struct {
	doc:   string,
	undo:  int,
	label: string,
}

@(private = "file")
history: [dynamic]Mcp_Step

MCP_HISTORY_MAX :: 300

// Notes a change the agent made with tool `t` (mcp_call_tool calls it).
@(private = "file")
mcp_history_note :: proc(t: ^Mcp_Tool, args: json.Object, r: ^Mcp_Result) {
	if t.read_only || r.error || t.name == "undo" || t.name == "redo" do return
	label := t.name
	if len(r.content) > 0 && !r.content[0].image {
		line := r.content[0].text
		if i := strings.index_byte(line, '\n'); i >= 0 do line = line[:i]
		if len(line) > 120 do line = fmt.tprintf("%s...", line[:117])
		label = fmt.tprintf("%s: %s", t.name, line)
	}
	doc, undo := mcp_doc_state()
	if len(history) >= MCP_HISTORY_MAX {
		delete(history[0].doc)
		delete(history[0].label)
		ordered_remove(&history, 0)
	}
	append(&history, Mcp_Step{strings.clone(doc), undo, strings.clone(label)})
}

@(private = "file")
mcp_history :: proc(args: json.Object, r: ^Mcp_Result) {
	doc, now := mcp_doc_state()
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, "%q is active, at undo_steps %d.\n", doc, now)
	if len(history) == 0 {
		strings.write_string(&sb, "You haven't changed anything yet.")
		mcp_text(r, strings.to_string(sb))
		return
	}
	strings.write_string(&sb, "Your changes, oldest first: undo_steps just after each, the document, what it was.\n")
	for st in history {
		undone := st.doc == doc && st.undo > now
		n := fmt.tprintf("%d", st.undo)
		fmt.sbprintf(&sb, "%s%s  %s  %s%s\n", strings.repeat(" ", max(5 - len(n), 0), context.temp_allocator), n, st.doc, st.label, undone ? "  (undone)" : "")
	}
	strings.write_string(&sb, "undo {\"to\": N} goes back to just after the change marked N. Edits the user makes in the app are undo steps too, and saving can rename the document.")
	mcp_text(r, strings.to_string(sb))
}

// ---------------------------------------------------------------------------
// Seeing the document
// ---------------------------------------------------------------------------

// The picture scaled to fit `max_side` (area average) or, when small and `up`, scaled up by a whole number with hard
// pixel edges (temp memory, or `pix` itself when it fits as it is).
mcp_fit :: proc(pix: []Color, w, h, max_side: int, up: bool) -> (out: []Color, ow, oh: int, k: f32) {
	side := max(w, h)
	if side > max_side {
		k = f32(max_side) / f32(side)
		ow, oh = max(int(f32(w) * k), 1), max(int(f32(h) * k), 1)
		out = make([]Color, ow * oh, context.temp_allocator)
		for y in 0 ..< oh {
			y0, y1 := y * h / oh, max((y + 1) * h / oh, y * h / oh + 1)
			for x in 0 ..< ow {
				x0, x1 := x * w / ow, max((x + 1) * w / ow, x * w / ow + 1)
				// premultiplied, so transparent pixels don't darken the edges
				acc: [4]u64
				for sy in y0 ..< y1 do for sx in x0 ..< x1 {
					c := pix[sy * w + sx]
					a := u64(c.a)
					acc += {u64(c.r) * a, u64(c.g) * a, u64(c.b) * a, a}
				}
				n := u64((y1 - y0) * (x1 - x0))
				if acc[3] > 0 {
					out[y * ow + x] = {u8(acc[0] / acc[3]), u8(acc[1] / acc[3]), u8(acc[2] / acc[3]), u8(acc[3] / n)}
				}
			}
		}
		return
	}
	f := up ? min(MCP_IMAGE_SMALL / side, max_side / side) : 1
	if f <= 1 do return pix, w, h, 1
	ow, oh = w * f, h * f
	out = make([]Color, ow * oh, context.temp_allocator)
	for y in 0 ..< oh do for x in 0 ..< ow do out[y * ow + x] = pix[(y / f) * w + x / f]
	return out, ow, oh, f32(f)
}

@(private = "file")
mcp_get_image :: proc(args: json.Object, r: ^Mcp_Result) {
	layer := mcp_arg_int(args, "layer", -1)
	pix, w, h, msg := mcp_app_pixels(layer)
	if pix == nil {
		mcp_fail(r, msg != "" ? msg : "there is nothing to show")
		return
	}
	defer delete(pix)
	out, ow, oh, k := mcp_fit(pix, w, h, clamp(mcp_arg_int(args, "max_size", MCP_IMAGE_MAX), 16, 4096), mcp_arg_bool(args, "upscale", true))
	png := encode_png(out, ow, oh) // temp memory
	if png == nil {
		mcp_fail(r, "could not encode the picture")
		return
	}
	mcp_png(r, png)
	if k == 1 {
		mcp_textf(r, "%dx%d%s", w, h, layer >= 0 ? fmt.tprintf(", layer %d", layer) : "")
	} else {
		mcp_textf(r, "%dx%d shown at %dx%d (%.3gx)%s", w, h, ow, oh, k, layer >= 0 ? fmt.tprintf(", layer %d", layer) : "")
	}
}

@(private = "file")
mcp_read_pixels :: proc(args: json.Object, r: ^Mcp_Result) {
	x0, y0 := mcp_arg_int(args, "x", 0), mcp_arg_int(args, "y", 0)
	rw, rh := mcp_arg_int(args, "width", 0), mcp_arg_int(args, "height", 0)
	if rw < 1 || rh < 1 || rw * rh > MCP_READ_MAX {
		mcp_failf(r, "width x height must be 1..%d pixels", MCP_READ_MAX)
		return
	}
	pix, w, h, msg := mcp_app_pixels(mcp_arg_int(args, "layer", -1))
	if pix == nil {
		mcp_fail(r, msg != "" ? msg : "there is nothing to read")
		return
	}
	defer delete(pix)
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, "x=%d..%d, y=%d..%d (rows top to bottom); outside the %dx%d canvas: -\n", x0, x0 + rw - 1, y0, y0 + rh - 1, w, h)
	for y in y0 ..< y0 + rh {
		for x in x0 ..< x0 + rw {
			if x > x0 do strings.write_byte(&sb, ' ')
			if x < 0 || y < 0 || x >= w || y >= h {
				strings.write_byte(&sb, '-')
				continue
			}
			c := pix[y * w + x]
			fmt.sbprintf(&sb, "%02x%02x%02x%02x", c.r, c.g, c.b, c.a)
		}
		strings.write_byte(&sb, '\n')
	}
	mcp_text(r, strings.to_string(sb))
}

// ---------------------------------------------------------------------------
// Operations and macros
// ---------------------------------------------------------------------------

@(private = "file")
type_name :: proc(t: Macro_Type) -> string {
	switch t {
	case .Number:
		return "number"
	case .Bool:
		return "bool"
	case .Color:
		return "color"
	case .Choice:
		return "choice"
	case .Text:
		return "text"
	case .Curve:
		return "curve"
	}
	return ""
}

@(private = "file")
write_setting :: proc(sb: ^strings.Builder, s: ^Macro_Setting) {
	fmt.sbprintf(sb, "    %s: %s", s.key, type_name(s.type))
	switch s.type {
	case .Number:
		if s.hi > s.lo do fmt.sbprintf(sb, " %s..%s", macro_num_text(s.lo), macro_num_text(s.hi))
		if s.div > 0 do fmt.sbprintf(sb, " (shown as value/%s)", macro_num_text(s.div))
		if s.suffix != "" do fmt.sbprintf(sb, " [%s]", strings.trim_space(s.suffix))
	case .Choice:
		strings.write_string(sb, " one of ")
		for c, i in s.choices {
			if i > 0 do strings.write_string(sb, " | ")
			strings.write_string(sb, c)
		}
	case .Curve:
		strings.write_string(sb, ` "x,y x,y ..." points, 0..255`)
	case .Bool, .Color, .Text:
	}
	fmt.sbprintf(sb, ", default %s", s.type == .Text ? fmt.tprintf("%q", s.def.text) : macro_value_text(s, s.def))
	if s.only != "" do fmt.sbprintf(sb, ", only when %s", s.only)
	if s.help != "" do fmt.sbprintf(sb, " — %s", s.help)
	strings.write_byte(sb, '\n')
}

@(private = "file")
mcp_list_operations :: proc(args: json.Object, r: ^Mcp_Result) {
	cat, _ := mcp_arg_str(args, "category")
	search, _ := mcp_arg_str(args, "search")
	detail := mcp_arg_bool(args, "detail", false) || cat != "" || search != ""
	low := strings.to_lower(search, context.temp_allocator)
	defs := macro_catalogue()
	// in the catalogue's order, grouped by category in the order they first appear
	cats := make([dynamic]string, context.temp_allocator)
	for &d in defs {
		if d.kind != .Action do continue
		if !slice.contains(cats[:], d.category) do append(&cats, d.category)
	}
	sb := strings.builder_make(context.temp_allocator)
	n := 0
	for c in cats {
		if cat != "" && !strings.equal_fold(c, cat) do continue
		head := false
		for &d in defs {
			if d.kind != .Action || d.category != c do continue
			if low != "" {
				hay := strings.to_lower(strings.join({d.id, d.name, d.help}, " ", context.temp_allocator), context.temp_allocator)
				if !strings.contains(hay, low) do continue
			}
			if !head {
				fmt.sbprintf(&sb, "## %s\n", c)
				head = true
			}
			n += 1
			if !detail {
				fmt.sbprintf(&sb, "%s", d.id)
				if len(d.settings) > 0 {
					strings.write_byte(&sb, '(')
					for s, i in d.settings {
						if i > 0 do strings.write_string(&sb, ", ")
						strings.write_string(&sb, s.key)
					}
					strings.write_byte(&sb, ')')
				}
				fmt.sbprintf(&sb, " — %s\n", d.name)
				continue
			}
			fmt.sbprintf(&sb, "%s — %s: %s\n", d.id, d.name, d.help)
			for &s in d.settings do write_setting(&sb, &s)
		}
	}
	if n == 0 {
		strings.write_string(&sb, "No operation matches. Categories: ")
		for c, i in cats {
			if i > 0 do strings.write_string(&sb, ", ")
			strings.write_string(&sb, c)
		}
		r.error = true
	} else if !detail {
		strings.write_string(&sb, "\nPass category or search to see the settings of each operation.\n")
	}
	mcp_text(r, strings.to_string(sb))
}

// A setting's value from JSON, as the text a macro node stores.
@(private = "file")
setting_text :: proc(s: ^Macro_Setting, v: json.Value) -> (text: string, ok: bool) {
	#partial switch x in v {
	case json.String:
		text = string(x)
	case json.Integer:
		text = macro_num_text(f64(x))
	case json.Float:
		text = macro_num_text(x)
	case json.Boolean:
		text = x ? "1" : "0"
	case json.Array:
		if s.type == .Color {
			c := mcp_color(v) or_return
			text = macro_value_text(s, {col = c})
		} else if s.type == .Curve {
			pts := mcp_points(v) or_return
			text = macro_curve_text(pts)
		} else {
			return
		}
	case:
		return
	}
	_, ok = macro_value_parse(s, text)
	return
}

@(private = "file")
mcp_run_operations :: proc(args: json.Object, r: ^Mcp_Result) {
	steps, ok := args["steps"].(json.Array)
	if !ok || len(steps) == 0 {
		mcp_fail(r, "steps must be a list of {op, settings}")
		return
	}
	m := macro_new("MCP")
	defer macro_free(m)
	prev := macro_start(m)
	for st, i in steps {
		o, ook := st.(json.Object)
		op, _ := o["op"].(json.String)
		if !ook || op == "" {
			mcp_failf(r, "step %d: needs an op", i + 1)
			return
		}
		def := macro_def_find(string(op))
		if def == nil || def.kind != .Action {
			sb := strings.builder_make(context.temp_allocator)
			fmt.sbprintf(&sb, "step %d: there is no operation %q.", i + 1, op)
			// the ids sharing the most words with it, to save a round trip
			_, _, tail := strings.partition(string(op), ".")
			words := strings.fields(strings.to_lower(tail != "" ? tail : string(op), context.temp_allocator), context.temp_allocator)
			if len(words) == 1 do words = strings.split(words[0], "_", context.temp_allocator)
			best := 0
			defs := macro_catalogue()
			score := make([]int, len(defs), context.temp_allocator)
			for &d, i in defs {
				if d.kind != .Action do continue
				hay := strings.to_lower(strings.concatenate({d.id, " ", d.name}, context.temp_allocator), context.temp_allocator)
				for w in words do if len(w) >= 3 && strings.contains(hay, w) do score[i] += 1
				best = max(best, score[i])
			}
			k := 0
			for &d, i in defs {
				if best == 0 || score[i] < best || k >= 8 do continue
				fmt.sbprintf(&sb, "%s %s", k == 0 ? " Did you mean:" : ",", d.id)
				k += 1
			}
			if k == 0 do strings.write_string(&sb, " See list_operations.")
			mcp_fail(r, strings.to_string(sb))
			return
		}
		n := macro_add_node(m, def.id, f32(i + 1) * 220, 0)
		nid := n.id
		if settings, sok := o["settings"].(json.Object); sok {
			for key, v in settings {
				s: ^Macro_Setting
				for &x in def.settings do if x.key == key do s = &x
				if s == nil {
					sb := strings.builder_make(context.temp_allocator)
					fmt.sbprintf(&sb, "step %d (%s): no setting %q. Its settings:", i + 1, def.id, key)
					if len(def.settings) == 0 do strings.write_string(&sb, " none")
					for x in def.settings do fmt.sbprintf(&sb, " %s", x.key)
					mcp_fail(r, strings.to_string(sb))
					return
				}
				text, tok := setting_text(s, v)
				if !tok {
					sb := strings.builder_make(context.temp_allocator)
					fmt.sbprintf(&sb, "step %d (%s): %s doesn't fit setting %s:\n", i + 1, def.id, json_value_text(v), key)
					write_setting(&sb, s)
					mcp_fail(r, strings.to_string(sb))
					return
				}
				macro_set_arg(m, macro_node(m, nid), key, text)
			}
		}
		macro_link(m, prev, nid)
		prev = nid
	}
	rok, msg, at := macro_run(m)
	if !rok {
		step := 0
		for n, i in m.nodes do if n.id == at do step = i // the Start node is nodes[0]
		if step > 0 {
			mcp_failf(r, "Step %d failed: %s. The document is as it was before this call.", step, msg)
		} else {
			mcp_failf(r, "Nothing was run: %s", msg)
		}
		return
	}
	ids := make([dynamic]string, context.temp_allocator)
	for n in m.nodes[1:] do append(&ids, n.kind)
	mcp_textf(r, "Ran %d step%s: %s.", len(steps), len(steps) == 1 ? "" : "s", strings.join(ids[:], ", ", context.temp_allocator))
	mcp_doc_summary(r)
}

@(private = "file")
json_value_text :: proc(v: json.Value) -> string {
	#partial switch x in v {
	case json.String:
		return fmt.tprintf("%q", x)
	case json.Integer:
		return fmt.tprintf("%d", x)
	case json.Float:
		return fmt.tprintf("%v", x)
	case json.Boolean:
		return fmt.tprintf("%v", x)
	case json.Null:
		return "null"
	}
	return "that value"
}

@(private = "file")
mcp_list_macros :: proc(args: json.Object, r: ^Mcp_Result) {
	macros_refresh()
	if len(macro_lib) == 0 {
		mcp_textf(r, "No saved macros (they're .pmacro files in %s).", macro_dir())
		return
	}
	sb := strings.builder_make(context.temp_allocator)
	for m in macro_lib {
		fmt.sbprintf(&sb, "%s (%s): ", m.name, macro_trigger_text(m))
		chain, ok, msg := macro_chain(m)
		if !ok {
			fmt.sbprintf(&sb, "can't run: %s\n", msg)
			continue
		}
		if len(chain) == 0 do strings.write_string(&sb, "no steps")
		for n, i in chain {
			if i > 0 do strings.write_string(&sb, " → ")
			strings.write_string(&sb, n.kind)
		}
		strings.write_byte(&sb, '\n')
	}
	mcp_text(r, strings.to_string(sb))
}

@(private = "file")
mcp_run_macro :: proc(args: json.Object, r: ^Mcp_Result) {
	name, _ := mcp_arg_str(args, "name")
	text, _ := mcp_arg_str(args, "text")
	m: ^Macro
	own := false
	switch {
	case text != "":
		ok: bool
		m, ok = macro_from_text(text)
		if !ok || m == nil {
			mcp_fail(r, "that isn't a macro file")
			return
		}
		own = true
	case name != "":
		macros_refresh()
		m = macro_find(name)
		if m == nil {
			mcp_failf(r, "there's no macro called %q: see list_macros", name)
			return
		}
	case:
		mcp_fail(r, "give a macro's name or text")
		return
	}
	defer if own do macro_free(m)
	ok, msg, _ := macro_run(m)
	if !ok {
		mcp_failf(r, "%s stopped: %s. The document is as it was.", m.name, msg)
		return
	}
	mcp_textf(r, "Ran %s.", m.name)
	mcp_doc_summary(r)
}

_ :: runtime
