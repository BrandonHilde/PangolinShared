package pangolin

import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

// Local API: with "Local API access" on in Preferences, the open app answers AI agents over HTTP on this computer
// (127.0.0.1 only), on the document in front, so the user sees every change and can undo it. It offers the same tools
// as the MCP server (mcp.odin) in two ways:
//
//   GET  /               instructions for an agent: what the app is, how to call it, every tool and its arguments
//   GET  /tools          the tools as JSON (MCP's tools/list)
//   POST /tools/<name>   runs a tool; the body is its arguments as JSON. Answers MCP's CallToolResult as JSON
//   GET  /image.png      the document as a PNG (get_image's arguments in the query)
//   POST /mcp            the Model Context Protocol over Streamable HTTP, for MCP clients given the URL
//
// So an agent with a shell needs nothing set up: it's told the address and reads GET / first. A thread accepts the
// connections and reads each request; the app's main loop answers it between frames (api_poll), as with --mcp --show.
// Web pages can't use it: requests must name 127.0.0.1 or localhost in Host (no DNS rebinding) and carry no Origin
// or Sec-Fetch-Site of another site (no cross-site requests from a browser).

API_PORTS := [?]struct {
	app:  string,
	port: int,
} {{"pixels", 7840}, {"paints", 7841}, {"scales", 7842}}
API_BODY_MAX :: 64 << 20 // largest request body
API_TIMEOUT :: 5 * time.Second // a client that stops sending in the middle of a request is dropped

api_on: bool // the preference: listen while the app runs
api_port: int // 0: the app's own default (api_default_port)
api_error: string // why it isn't listening, for Preferences ("" when it is, or is off)

Api_Req :: struct {
	method, path, query: string, // heap memory, the thread's
	body:                string,
	status:              int, // the answer, filled in by the main thread
	ctype:               string, // a constant
	resp:                []u8, // heap memory, freed by the thread once sent
	done:                sync.Sema,
}

@(private = "file")
aq: struct {
	mutex:  sync.Mutex,
	reqs:   [dynamic]^Api_Req,
	stop:   bool, // atomic: the thread ends
	sock:   net.TCP_Socket,
	thread: ^thread.Thread,
	port:   int, // the port listened on
}

api_default_port :: proc() -> int {
	for p in API_PORTS do if p.app == macro_app_id() do return p.port
	return 7849
}

api_port_now :: proc() -> int {
	return api_port > 0 ? api_port : api_default_port()
}

api_listening :: proc() -> bool {
	return aq.thread != nil
}

api_url :: proc() -> string {
	return fmt.tprintf("http://127.0.0.1:%d", aq.thread != nil ? aq.port : api_port_now())
}

// Starts or stops listening to match api_on and the port. Called after the preferences load and when they change.
api_apply :: proc() {
	want := api_on
	if aq.thread != nil && (!want || aq.port != api_port_now()) do api_stop()
	if !want {
		api_error = ""
		return
	}
	if aq.thread != nil do return
	port := api_port_now()
	sock, err := net.listen_tcp({address = net.IP4_Loopback, port = port}, 16)
	if err != nil {
		set_api_error(fmt.tprintf("Port %d is taken by another program: pick another.", port))
		return
	}
	if net.set_blocking(sock, false) != nil {
		net.close(sock)
		set_api_error("Could not start listening.")
		return
	}
	set_api_error("")
	aq.sock, aq.port = sock, port
	sync.atomic_store(&aq.stop, false)
	aq.thread = thread.create_and_start(api_thread)
}

@(private = "file")
set_api_error :: proc(s: string) {
	if api_error != "" do delete(api_error)
	api_error = s != "" ? strings.clone(s) : ""
}

api_stop :: proc() {
	if aq.thread == nil do return
	sync.atomic_store(&aq.stop, true)
	// a request already read waits for its answer: tell it the API is off, until the thread has ended
	for !thread.is_done(aq.thread) {
		sync.mutex_lock(&aq.mutex)
		reqs := aq.reqs
		aq.reqs = {}
		sync.mutex_unlock(&aq.mutex)
		for r in reqs do answer(r, 503, "text/plain; charset=utf-8", "The local API was just turned off in the app.")
		delete(reqs)
		time.sleep(time.Millisecond)
	}
	thread.destroy(aq.thread)
	aq.thread = nil
}

@(private = "file")
answer :: proc(r: ^Api_Req, status: int, ctype: string, body: string) {
	r.status, r.ctype = status, ctype
	r.resp = transmute([]u8)strings.clone(body, context.allocator)
	sync.sema_post(&r.done)
}

// ---------------------------------------------------------------------------
// The thread: accepts connections and reads requests
// ---------------------------------------------------------------------------

@(private = "file")
api_thread :: proc() {
	for !sync.atomic_load(&aq.stop) {
		client, _, err := net.accept_tcp(aq.sock)
		if err != nil {
			time.sleep(15 * time.Millisecond)
			continue
		}
		serve_client(client)
		net.close(client)
	}
	net.close(aq.sock)
}

@(private = "file")
STATUS_TEXT :: proc(s: int) -> string {
	switch s {
	case 200:
		return "OK"
	case 202:
		return "Accepted"
	case 400:
		return "Bad Request"
	case 403:
		return "Forbidden"
	case 404:
		return "Not Found"
	case 405:
		return "Method Not Allowed"
	case 413:
		return "Content Too Large"
	case 503:
		return "Service Unavailable"
	}
	return "Error"
}

@(private = "file")
send_response :: proc(client: net.TCP_Socket, status: int, ctype: string, body: []u8, extra := "") {
	head := fmt.aprintf("HTTP/1.1 %d %s\r\nContent-Type: %s\r\nContent-Length: %d\r\nCache-Control: no-store\r\nConnection: close\r\n%s\r\n", status, STATUS_TEXT(status), ctype, len(body), extra)
	defer delete(head)
	net.send_tcp(client, transmute([]u8)head)
	if len(body) > 0 do net.send_tcp(client, body)
}

@(private = "file")
send_text :: proc(client: net.TCP_Socket, status: int, msg: string, extra := "") {
	send_response(client, status, "text/plain; charset=utf-8", transmute([]u8)msg, extra)
}

@(private = "file")
serve_client :: proc(client: net.TCP_Socket) {
	net.set_blocking(client, true)
	net.set_option(client, .Receive_Timeout, API_TIMEOUT)
	net.set_option(client, .Send_Timeout, API_TIMEOUT)
	buf := make([dynamic]u8)
	defer delete(buf)
	chunk: [16384]u8
	head_end := -1
	for head_end < 0 {
		n, err := net.recv_tcp(client, chunk[:])
		if err != nil || n <= 0 do return
		append(&buf, ..chunk[:n])
		head_end = strings.index(string(buf[:]), "\r\n\r\n")
		if head_end < 0 && len(buf) > 65536 {
			send_text(client, 400, "The request's headers are too long.")
			return
		}
	}
	head := string(buf[:head_end])
	lines := strings.split(head, "\r\n")
	defer delete(lines)
	parts := strings.fields(lines[0])
	defer delete(parts)
	if len(parts) < 2 {
		send_text(client, 400, "Not an HTTP request.")
		return
	}
	// copies: these are used after the body is read, and reading it can move buf, which head and its parts point into
	method, target := strings.clone(parts[0]), strings.clone(parts[1])
	defer delete(method)
	defer delete(target)
	host, origin, fetch_site, transfer := "", "", "", ""
	length := 0
	for l in lines[1:] {
		k, _, v := strings.partition(l, ":")
		v = strings.trim_space(v)
		switch strings.to_lower(strings.trim_space(k), context.temp_allocator) {
		case "host":
			host = v
		case "origin":
			origin = v
		case "sec-fetch-site":
			fetch_site = v
		case "content-length":
			length, _ = strconv.parse_int(v)
		case "transfer-encoding":
			transfer = v
		}
	}
	free_all(context.temp_allocator)

	// only this computer, and not a web page
	local := false
	for name in ([?]string{"127.0.0.1", "localhost"}) {
		if host == name || host == fmt.tprintf("%s:%d", name, aq.port) do local = true
		if origin == fmt.tprintf("http://%s:%d", name, aq.port) do origin = ""
	}
	free_all(context.temp_allocator)
	if !local {
		send_text(client, 403, "Only http://127.0.0.1 or http://localhost may be used for the local API.")
		return
	}
	if (origin != "" && origin != "null") || fetch_site == "cross-site" || fetch_site == "same-site" {
		send_text(client, 403, "Web pages can't use the local API.")
		return
	}
	if transfer != "" {
		send_text(client, 400, "Send the body with a Content-Length, not chunked.")
		return
	}
	if length < 0 || length > API_BODY_MAX {
		send_text(client, 413, "The body is too large.")
		return
	}
	body_start := head_end + 4
	for len(buf) - body_start < length {
		n, err := net.recv_tcp(client, chunk[:])
		if err != nil || n <= 0 do return
		append(&buf, ..chunk[:n])
	}
	path, _, query := strings.partition(target, "?")
	if method == "OPTIONS" {
		send_text(client, 403, "Web pages can't use the local API.")
		return
	}
	if method != "GET" && method != "POST" {
		send_text(client, 405, "Use GET or POST.", "Allow: GET, POST\r\n")
		return
	}

	r := new(Api_Req)
	defer free(r)
	r.method, r.path, r.query = method, path, query
	r.body = string(buf[body_start:body_start + length])
	sync.mutex_lock(&aq.mutex)
	append(&aq.reqs, r)
	sync.mutex_unlock(&aq.mutex)
	sync.sema_wait(&r.done) // the main thread answers it
	extra := r.status == 405 ? "Allow: POST\r\n" : ""
	send_response(client, r.status, r.ctype, r.resp, extra)
	delete(r.resp)
}

// ---------------------------------------------------------------------------
// The main thread: answers the requests
// ---------------------------------------------------------------------------

// Answers the requests that have come in. The app's main loop calls it each frame.
api_poll :: proc() {
	if aq.thread == nil do return
	sync.mutex_lock(&aq.mutex)
	reqs := aq.reqs
	aq.reqs = {}
	sync.mutex_unlock(&aq.mutex)
	for r in reqs do api_handle(r)
	delete(reqs)
}

@(private = "file")
JSON_TYPE :: "application/json"

@(private = "file")
api_handle :: proc(r: ^Api_Req) {
	switch {
	case r.path == "/" || r.path == "/help":
		if r.method != "GET" {
			answer(r, 405, "text/plain; charset=utf-8", "GET / for the instructions.")
			return
		}
		answer(r, 200, "text/markdown; charset=utf-8", api_help())
	case r.path == "/tools" && r.method == "GET":
		answer(r, 200, JSON_TYPE, mcp_tools_json())
	case strings.has_prefix(r.path, "/tools/"):
		if r.method != "POST" {
			answer(r, 405, "text/plain; charset=utf-8", "Call a tool with POST; the body is its arguments as JSON ({} for none).")
			return
		}
		name := r.path[len("/tools/"):]
		args: json.Object
		if strings.trim_space(r.body) != "" {
			v, err := json.parse_string(r.body, parse_integers = true, allocator = context.temp_allocator)
			o, ok := v.(json.Object)
			if err != nil || !ok {
				answer(r, 400, JSON_TYPE, `{"content":[{"type":"text","text":"The body must be the tool's arguments as a JSON object."}],"isError":true}`)
				return
			}
			args = o
		}
		res, found := mcp_call_tool(name, args)
		if !found {
			answer(r, 404, JSON_TYPE, fmt.tprintf(`{{"content":[{{"type":"text","text":"There is no tool %s. GET / lists them."}}],"isError":true}}`, name))
			return
		}
		api_status(name, &res)
		answer(r, 200, JSON_TYPE, mcp_result_text(&res, false))
	case r.path == "/image.png" && r.method == "GET":
		args := make(json.Object, context.temp_allocator)
		for kv in strings.split(r.query, "&", context.temp_allocator) {
			k, _, v := strings.partition(kv, "=")
			if k == "" do continue
			if n, ok := strconv.parse_int(v); ok {
				args[k] = json.Integer(n)
			} else if v == "true" || v == "false" {
				args[k] = json.Boolean(v == "true")
			}
		}
		res, _ := mcp_call_tool("get_image", args)
		for c in res.content {
			if !c.image do continue
			png, err := base64.decode(c.text, allocator = context.temp_allocator)
			if err == nil {
				r.status, r.ctype = 200, "image/png"
				r.resp = make([]u8, len(png))
				copy(r.resp, png)
				sync.sema_post(&r.done)
				return
			}
		}
		msg := len(res.content) > 0 ? res.content[0].text : "no picture"
		answer(r, 400, "text/plain; charset=utf-8", msg)
	case r.path == "/mcp":
		if r.method != "POST" {
			answer(r, 405, "text/plain; charset=utf-8", "This MCP endpoint takes POST only (no server-sent event stream).")
			return
		}
		out := mcp_answer(r.body)
		if out == "" {
			answer(r, 202, JSON_TYPE, "")
			return
		}
		// what a tools/call changed, for the status bar
		if v, err := json.parse_string(r.body, parse_integers = true, allocator = context.temp_allocator); err == nil {
			if o, ok := v.(json.Object); ok && (o["method"].(json.String) or_else "") == "tools/call" {
				params, _ := o["params"].(json.Object)
				name, _ := params["name"].(json.String)
				api_status(string(name), nil)
			}
		}
		answer(r, 200, JSON_TYPE, out)
	case:
		answer(r, 404, "text/plain; charset=utf-8", "Not here. GET / explains how to use the local API.")
	}
}

// Says in the status bar what an agent just did, so the user knows where a change came from.
@(private = "file")
api_status :: proc(name: string, res: ^Mcp_Result) {
	t := mcp_tool_find(name)
	if t == nil || t.read_only do return
	if res != nil && res.error {
		set_statusf("AI agent: %s didn't work", t.title)
	} else {
		set_statusf("AI agent: %s", t.title)
	}
}

// The instructions an agent reads first (temp memory).
api_help :: proc() -> string {
	url := api_url()
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, "# %s: local API\n\n", APP_NAME)
	strings.write_string(&sb, mcp_instructions())
	fmt.sbprintf(&sb, `

This is the app the user has open on their screen: you work on the document in front of them, they see each change,
and each call that changes it is one step they can undo (Edit > Undo). Don't save over or close their files unless they
ask you to.

## Calling it

- GET  %[0]s/ : this page.
- POST %[0]s/tools/<name> : runs a tool. The body is its arguments as a JSON object ({{}} or nothing for none). The answer is
  JSON: {{"content":[{{"type":"text","text":"..."}}],"isError":false}}.
- GET  %[0]s/image.png : the document as a PNG; the query takes get_image's arguments (?max_size=800&layer=2&upscale=false).
  Save it to a file and look at it to see your work.
- GET  %[0]s/tools : the tools as JSON, with their JSON Schemas.
- POST %[0]s/mcp : the same tools over the Model Context Protocol (Streamable HTTP), for MCP clients.

For example, with curl:

    curl -s -X POST %[0]s/tools/document_info
    curl -s %[0]s/tools/list_operations -d '{{"search":"blur"}}'
    curl -s -o /tmp/picture.png '%[0]s/image.png?max_size=800'

## Tools
`, url)
	for t in mcp_tools() {
		fmt.sbprintf(&sb, "\n### %s (%s)%s\n%s\n", t.name, t.title, t.read_only ? ", read only" : "", t.help)
		if t.schema != "" {
			schema, _ := strings.remove_all(t.schema, "\n", context.temp_allocator)
			fmt.sbprintf(&sb, "Arguments: %s\n", schema)
		}
	}
	return strings.to_string(sb)
}

// What to tell an agent so it can start: the address and where to begin. Copied from Preferences.
api_agent_prompt :: proc() -> string {
	return fmt.tprintf(
		"%s is open on my computer with its local API at %s. Start with `curl -s %s/`, which explains how to use it.",
		APP_NAME,
		api_url(),
		api_url(),
	)
}

// ---------------------------------------------------------------------------
// Preferences
// ---------------------------------------------------------------------------

api_prefs_write :: proc(sb: ^strings.Builder) {
	fmt.sbprintf(sb, "local_api=%d\n", api_on ? 1 : 0)
	if api_port > 0 do fmt.sbprintf(sb, "local_api_port=%d\n", api_port)
}

// Reads one preferences line; true if it was the local API's.
api_prefs_read :: proc(key, val: string) -> bool {
	switch key {
	case "local_api":
		api_on = val == "1"
	case "local_api_port":
		if n, ok := strconv.parse_int(val); ok && n >= 1024 && n <= 65535 do api_port = n
	case:
		return false
	}
	return true
}

API_PREFS_H :: 52 // height of api_prefs_ui's rows

API_TIP :: "Lets AI agents such as Claude use this app, while it's open, from programs on this computer: it answers on a local address that only this computer can reach, and web pages can't use. The agent works on the document in front of you, and you can undo each change. Off by default."

// The Preferences rows for the local API, at (x, y), `w` wide. Changes take effect at once.
api_prefs_ui :: proc(x, y, w: i32) {
	if checkbox(x, y, "Local API access for AI agents", &api_on, {"Local API access", API_TIP}) do api_apply()
	y2 := y + 18
	if !api_on {
		text(x + 16, y2 + 2, "Off: no program can use this app.", C_TEXT_DIM)
		return
	}
	tip_text(x + 16, y2 + 3, "Port", C_TEXT_DIM, {"Port", fmt.tprintf("The local address's port, 1024 to 65535. Change it only if another program uses %d. Each Pangolin app has its own.", api_default_port())})
	port := api_port_now()
	if field_int(Rect{x + 46, y2, 54, 14}, &port, 1024, 65535, {"Port", "The local address's port."}) {
		api_port = port == api_default_port() ? 0 : port
		api_apply()
	}
	if button(Rect{x + w - 112, y2, 112, 14}, "Copy for agent", {"Copy for agent", "Copies a sentence to paste to your AI agent: the address and where to start. The agent reads the instructions from the app itself."}) {
		gfx_clipboard_set(api_agent_prompt())
		set_status("Copied: paste it to your AI agent")
	}
	y3 := y2 + 18
	if api_error != "" {
		text(x + 16, y3 + 2, api_error, C_ACCENT)
	} else if api_listening() {
		text(x + 16, y3 + 2, fmt.tprintf("Agents can connect at %s", api_url()), C_TEXT_DIM)
	}
}
