implement Agent;

#
# Agent — Minimal FreeHand-style Limbo coding agent for Inferno OS / llmfs.
#
# Principles (inspired by Microsoft Research's FreeHand):
#   1. Single tool: `shell` (Inferno sh) over the 9P namespace.
#   2. Ultra-minimal descriptive runtime prompt (no rigid workflows).
#   3. Self-managed context: live turns live as files in /n/llm/<conn>/messages/
#      and a JSON snapshot is written to transcript.json after every turn.
#   4. Live meter appended to each tool result (turns, context %, cost, elapsed).
#
# Usage: agent [-q] [-t transcript.json] [llmconn]
#

include "sys.m";
	sys: Sys;
include "draw.m";
include "bufio.m";
	bufio: Bufio;
	Iobuf: import bufio;
include "string.m";
	str: String;
include "json.m";
	json: JSON;
	JValue: import json;
include "sh.m";
	sh: Sh;

Agent: module
{
	init: fn(ctxt: ref Draw->Context, argv: list of string);
};

ToolCall: adt
{
	id:   string;
	name: string;
	args: ref JValue;
};

llmconn: string = "0";
model_name: string = "";
max_context: int = 1024*64;
price_prompt: real = 0.0;
price_completion: real = 0.0;
quietmode: int = 0;
transcript_path: string = "transcript.json";

start_ms: int = 0;
turn_count: int = 0;
cum_cost: real = 0.0;

logf(s: string)
{
	if(quietmode)
		sys->fprint(sys->fildes(2), "%s", s);
	else
		sys->print("%s", s);
}

init(ctxt: ref Draw->Context, argv: list of string)
{
	sys = load Sys Sys->PATH;
	bufio = load Bufio Bufio->PATH;
	str = load String String->PATH;
	json = load JSON JSON->PATH;
	json->init(bufio);
	sh = load Sh Sh->PATH;

	start_ms = sys->millisec();

	if(argv != nil)
		argv = tl argv;
	while(argv != nil && len hd argv > 1 && (hd argv)[0] == '-') {
		opt := hd argv;
		argv = tl argv;
		if(opt == "-q")
			quietmode = 1;
		else if(opt == "-t" && argv != nil) {
			transcript_path = hd argv;
			argv = tl argv;
		}
	}
	if(argv != nil) {
		llmconn = hd argv;
	} else {
		llmconn = acquire_conn();
		if(llmconn == nil)
			return;
		logf("Acquired active session connection from clone.\n");
	}

	logf(sys->sprint("Starting Agent on /n/llm/%s (transcript: %s)\n", llmconn, transcript_path));

	fetch_info();

	sys_prompt := build_system_prompt();
	tools_md := load_or(list of {"/lib/llm/tools.md", "./tools.md"}, default_tools_md());

	send_ctl("reset");
	if(!setup_session(sys_prompt, tools_md)) {
		logf("Error: failed to set up session.\n");
		return;
	}

	agent_loop(ctxt, sys_prompt, tools_md);
}

trimws(s: string): string
{
	while(len s > 0 && (s[0] == ' ' || s[0] == '\t' || s[0] == '\n' || s[0] == '\r'))
		s = s[1:];
	while(len s > 0 && (s[len s - 1] == ' ' || s[len s - 1] == '\t' || s[len s - 1] == '\n' || s[len s - 1] == '\r'))
		s = s[:len s - 1];
	return s;
}

acquire_conn(): string
{
	cfd := sys->open("/n/llm/clone", Sys->OREAD);
	if(cfd == nil) {
		logf(sys->sprint("Error: Could not open /n/llm/clone: %r\n"));
		return nil;
	}
	buf := array[32] of byte;
	n := sys->read(cfd, buf, len buf);
	if(n <= 0) {
		logf("Error reading /n/llm/clone\n");
		return nil;
	}
	return trimws(string buf[0:n]);
}

fetch_info()
{
	fd := sys->open("/n/llm/info", Sys->OREAD);
	if(fd == nil)
		return;
	buf := array[2048] of byte;
	n := sys->read(fd, buf, len buf);
	if(n <= 0)
		return;
	content := string buf[0:n];
	(nil, lines) := sys->tokenize(content, "\n");
	for(; lines != nil; lines = tl lines) {
		line := hd lines;
		(k, vr) := str->splitstrl(line, ":");
		if(vr == nil || len vr <= 1)
			continue;
		v := trimws(vr[1:]);
		case k {
		"model" =>
			model_name = v;
		"context_length" =>
			max_context = int v;
			logf(sys->sprint("Loaded model %s (context_length: %d)\n", model_name, max_context));
		"pricing_prompt" =>
			price_prompt = real v;
		"pricing_completion" =>
			price_completion = real v;
		}
	}
}

load_or(paths: list of string, fallback: string): string
{
	for(; paths != nil; paths = tl paths) {
		(s, err) := read_all(hd paths);
		if(err == nil && s != nil && len s > 0)
			return s;
	}
	return fallback;
}

build_system_prompt(): string
{
	base := load_or(list of {"/lib/llm/system.md", "./system.md"}, default_system_prompt());
	runtime := sys->sprint(
		"\n\nRuntime:\n" +
		"- Live editable context: /n/llm/%s/messages/ (turn dirs 0, 1, ... with role, content, tool_calls). You can inspect or prune turns with `rm /n/llm/%s/messages/<n>` or `echo 'trim keep N' > /n/llm/%s/ctl`.\n" +
		"- Session transcript snapshot: %s (updated after every turn).\n" +
		"- Meter: each tool result ends with `[meter: turns=N ctx=~T/M (P%%) cost=~$C elapsed=Es]`.",
		llmconn, llmconn, llmconn, transcript_path
	);
	return base + runtime;
}

setup_session(sys_prompt, tools_md: string): int
{
	if(!write_file(sys->sprint("/n/llm/%s/system", llmconn), sys_prompt)) {
		logf(sys->sprint("Error writing system prompt: %r\n"));
		return 0;
	}
	if(!write_file(sys->sprint("/n/llm/%s/tools", llmconn), tools_md)) {
		logf(sys->sprint("Error writing tools: %r\n"));
		return 0;
	}
	return 1;
}

# --- Meter & Transcript Snapshot ----------------------------------------

estimate_context_tokens(): int
{
	base := sys->sprint("/n/llm/%s", llmconn);
	chars := 0;
	(sp, nil) := read_all(base + "/system");
	if(sp != nil)
		chars += len sp;

	mdir := base + "/messages";
	fd := sys->open(mdir, Sys->OREAD);
	if(fd == nil)
		return chars / 4;
	for(;;) {
		(n, a) := sys->dirread(fd);
		if(n <= 0)
			break;
		for(i := 0; i < len a; i++) {
			nm := a[i].name;
			if(nm == "clone")
				continue;
			(c, nil) := read_all(mdir + "/" + nm + "/content");
			if(c != nil)
				chars += len c + 24;
			(tc, nil) := read_all(mdir + "/" + nm + "/tool_calls");
			if(tc != nil)
				chars += len tc;
		}
	}
	return chars / 4;
}

format_meter(ctx_toks: int): string
{
	elapsed_s := real (sys->millisec() - start_ms) / 1000.0;
	pct := 0;
	if(max_context > 0)
		pct = (ctx_toks * 100) / max_context;
	return sys->sprint("[meter: turns=%d ctx=~%d/%d (%d%%) cost=~$%.5f elapsed=%.1fs]",
		turn_count, ctx_toks, max_context, pct, cum_cost, elapsed_s);
}

write_transcript_json()
{
	mdir := sys->sprint("/n/llm/%s/messages", llmconn);
	fd := sys->open(mdir, Sys->OREAD);
	if(fd == nil)
		return;

	maxidx := -1;
	present := array[64] of { * => 0 };
	for(;;) {
		(n, a) := sys->dirread(fd);
		if(n <= 0)
			break;
		for(i := 0; i < len a; i++) {
			nm := a[i].name;
			if(nm == "clone")
				continue;
			idx := int nm;
			if(idx >= 0 && string idx == nm) {
				if(idx >= len present) {
					np := array[idx + 64] of { * => 0 };
					np[0:] = present;
					present = np;
				}
				present[idx] = 1;
				if(idx > maxidx)
					maxidx = idx;
			}
		}
	}

	items: list of ref JValue;
	for(i := 0; i <= maxidx; i++) {
		if(!present[i])
			continue;
		role := read_field(i, "role");
		content := read_field(i, "content");
		tc := read_field(i, "tool_calls");
		tcid := read_field(i, "tool_call_id");
		fields: list of (string, ref JValue);
		fields = ("turn", json->jvint(i)) :: fields;
		fields = ("role", json->jvstring(role)) :: fields;
		fields = ("content", json->jvstring(content)) :: fields;
		if(tc != "")
			fields = ("tool_calls", json->jvstring(tc)) :: fields;
		if(tcid != "")
			fields = ("tool_call_id", json->jvstring(tcid)) :: fields;
		items = json->jvobject(fields) :: items;
	}

	# reverse to chronological order
	rev: list of ref JValue;
	for(; items != nil; items = tl items)
		rev = hd items :: rev;
	arr := array[len rev] of ref JValue;
	k := 0;
	for(; rev != nil; rev = tl rev)
		arr[k++] = hd rev;

	doc := json->jvobject(
		("model", json->jvstring(model_name)) ::
		("llmconn", json->jvstring(llmconn)) ::
		("turns", json->jvarray(arr)) :: nil
	);
	write_file(transcript_path, doc.text() + "\n");
}

# --- Main Loop ----------------------------------------------------------

agent_loop(ctxt: ref Draw->Context, sys_prompt, tools_md: string)
{
	stdin := bufio->fopen(sys->fildes(0), Sys->OREAD);

	for(;;) {
		if(!quietmode)
			sys->print("\n> ");
		input := stdin.gets('\n');
		if(input == nil)
			break;
		if(len input > 0 && input[len input - 1] == '\n')
			input = input[0:len input - 1];
		if(input == "exit" || input == "quit")
			break;
		if(len input == 0)
			continue;

		if(input[0] == '!') {
			err := sh->system(ctxt, input[1:]);
			if(err != nil)
				logf(sys->sprint("! %s\n", err));
			continue;
		}

		if(input == "/reset") {
			send_ctl("reset");
			setup_session(sys_prompt, tools_md);
			logf("[reset]\n");
			continue;
		}

		ut := alloc_turn();
		if(ut < 0) {
			logf("Error: could not allocate turn\n");
			continue;
		}
		write_field(ut, "role", "user");
		write_field(ut, "content", input);
		turn_count++;
		write_transcript_json();

		for(;;) {
			prompt_toks := estimate_context_tokens();
			asst := next_free_turn();
			if(!send_ctl("send")) {
				logf(sys->sprint("Error: ctl send failed: %r\n"));
				break;
			}
			finish := read_field(asst, "finish_reason");
			content := read_field(asst, "content");
			tc_text := "";
			if(finish == "tool_calls")
				tc_text = read_field(asst, "tool_calls");

			comp_toks := (len content + len tc_text) / 4;
			cum_cost += real prompt_toks * price_prompt + real comp_toks * price_completion;
			turn_count++;
			ctx_now := estimate_context_tokens();
			write_transcript_json();

			if(finish == "tool_calls") {
				(calls, perr) := parse_tool_calls(tc_text);
				if(perr != nil) {
					logf(sys->sprint("[tool_calls parse error: %s]\n", perr));
					break;
				}
				for(cl := calls; cl != nil; cl = tl cl) {
					call := hd cl;
					cmd := get_string_arg(call.args, "command");
					timeout := get_int_arg(call.args, "timeout", 0);
					logf(sys->sprint("[shell] %s\n", cmd));
					res := "";
					if(call.name == "shell" && cmd != nil)
						res = tool_shell(ctxt, cmd, timeout);
					else
						res = sys->sprint("Error: only `shell` tool is available (got %q)", call.name);
					meter := format_meter(estimate_context_tokens());
					logf(sys->sprint("%s\n", meter));

					tt := alloc_turn();
					if(tt < 0) {
						logf("Error: could not allocate tool turn\n");
						break;
					}
					write_field(tt, "role", "tool");
					write_field(tt, "tool_call_id", call.id);
					write_field(tt, "content", res + "\n" + meter);
					turn_count++;
					write_transcript_json();
				}
				continue;
			}

			if(quietmode)
				sys->print("%s\n<<<AGENT_END>>>\n", content);
			else
				sys->print("%s\n%s\n", content, format_meter(ctx_now));
			break;
		}
	}
}

# --- llmfs I/O Helpers --------------------------------------------------

next_free_turn(): int
{
	mdir := sys->sprint("/n/llm/%s/messages", llmconn);
	fd := sys->open(mdir, Sys->OREAD);
	if(fd == nil)
		return 0;
	used := array[64] of { * => 0 };
	for(;;) {
		(n, a) := sys->dirread(fd);
		if(n <= 0)
			break;
		for(i := 0; i < len a; i++) {
			nm := a[i].name;
			if(nm == "clone")
				continue;
			idx := int nm;
			if(idx >= 0 && string idx == nm) {
				if(idx >= len used) {
					nu := array[idx + 64] of { * => 0 };
					nu[0:] = used;
					used = nu;
				}
				used[idx] = 1;
			}
		}
	}
	for(i := 0; i < len used; i++)
		if(!used[i])
			return i;
	return len used;
}

alloc_turn(): int
{
	cfd := sys->open(sys->sprint("/n/llm/%s/messages/clone", llmconn), Sys->OREAD);
	if(cfd == nil)
		return -1;
	buf := array[16] of byte;
	n := sys->read(cfd, buf, len buf);
	if(n <= 0)
		return -1;
	return int trimws(string buf[0:n]);
}

write_field(turn: int, field, value: string): int
{
	return write_file(sys->sprint("/n/llm/%s/messages/%d/%s", llmconn, turn, field), value);
}

read_field(turn: int, field: string): string
{
	(s, nil) := read_all(sys->sprint("/n/llm/%s/messages/%d/%s", llmconn, turn, field));
	if(s == nil)
		return "";
	return s;
}

send_ctl(cmd: string): int
{
	fd := sys->open(sys->sprint("/n/llm/%s/ctl", llmconn), Sys->OWRITE);
	if(fd == nil)
		return 0;
	buf := array of byte cmd;
	return sys->write(fd, buf, len buf) == len buf;
}

write_file(path, content: string): int
{
	fd := sys->open(path, Sys->OWRITE | Sys->OTRUNC);
	if(fd == nil)
		fd = sys->open(path, Sys->OWRITE);
	if(fd == nil)
		fd = sys->create(path, Sys->OWRITE, 8r666);
	if(fd == nil)
		return 0;
	buf := array of byte content;
	off := 0;
	while(off < len buf) {
		chunk := len buf - off;
		if(chunk > 4096)
			chunk = 4096;
		n := sys->write(fd, buf[off:off+chunk], chunk);
		if(n <= 0)
			return 0;
		off += n;
	}
	return 1;
}

read_all(path: string): (string, string)
{
	fd := sys->open(path, Sys->OREAD);
	if(fd == nil)
		return (nil, sys->sprint("open %s: %r", path));
	out := "";
	chunk := array[8192] of byte;
	for(;;) {
		n := sys->read(fd, chunk, len chunk);
		if(n < 0)
			return (nil, sys->sprint("read %s: %r", path));
		if(n == 0)
			break;
		out += string chunk[0:n];
	}
	return (out, nil);
}

# --- Tool Call Parsing & Single Tool (`shell`) --------------------------

parse_tool_calls(s: string): (list of ref ToolCall, string)
{
	if(s == "")
		return (nil, "empty tool_calls");
	rb := bufio->aopen(array of byte s);
	if(rb == nil)
		return (nil, "bufio aopen failed");
	(jv, jerr) := json->readjson(rb);
	if(jerr != nil)
		return (nil, jerr);
	if(jv == nil || !jv.isarray())
		return (nil, "tool_calls not an array");
	out: list of ref ToolCall;
	pick av := jv {
	Array =>
		for(i := 0; i < len av.a; i++) {
			el := av.a[i];
			if(el == nil)
				continue;
			id := get_string_arg(el, "id");
			fn_obj := el.get("function");
			if(fn_obj == nil)
				continue;
			name := get_string_arg(fn_obj, "name");
			args_text := get_string_arg(fn_obj, "arguments");
			args: ref JValue;
			if(args_text != nil && args_text != "") {
				ab := bufio->aopen(array of byte args_text);
				if(ab != nil) {
					(av2, aerr) := json->readjson(ab);
					if(aerr == nil)
						args = av2;
				}
			}
			if(args == nil)
				args = json->jvobject(nil);
			out = ref ToolCall(id, name, args) :: out;
		}
	}
	rev: list of ref ToolCall;
	for(; out != nil; out = tl out)
		rev = hd out :: rev;
	return (rev, nil);
}

get_string_arg(args: ref JValue, name: string): string
{
	if(args == nil)
		return nil;
	v := args.get(name);
	if(v != nil && v.isstring()) {
		pick sval := v {
		String =>	return sval.s;
		}
	}
	return nil;
}

get_int_arg(args: ref JValue, name: string, dflt: int): int
{
	if(args == nil)
		return dflt;
	v := args.get(name);
	if(v == nil)
		return dflt;
	if(v.isint()) {
		pick iv := v {
		Int =>	return int iv.value;
		}
	}
	if(v.isstring()) {
		pick sv := v {
		String =>
			(i, rest) := str->toint(sv.s, 10);
			if(len rest < len sv.s)
				return i;
		}
	}
	return dflt;
}

tool_shell(ctxt: ref Draw->Context, cmd: string, timeout: int): string
{
	tmp := "/tmp/agent_sh_" + string sys->millisec();
	full := "{ " + cmd + " } > " + tmp + " >[2=1]";

	res: string;
	if(timeout <= 0) {
		res = sh->system(ctxt, full);
	} else {
		done := chan[1] of string;
		timer := chan[1] of int;
		spawn run_shell(ctxt, full, done);
		spawn timer_fn(timeout * 1000, timer);
		alt {
		r := <-done =>
			res = r;
		<-timer =>
			sys->remove(tmp);
			return sys->sprint("Error: command timed out after %ds", timeout);
		}
	}

	(output, rerr) := read_all(tmp);
	sys->remove(tmp);
	if(rerr != nil || output == nil)
		output = "";

	if(res != nil)
		return "Exit Status: " + res + "\n" + output;
	if(len output == 0)
		return "(no output)";
	return output;
}

run_shell(ctxt: ref Draw->Context, cmd: string, done: chan of string)
{
	done <-= sh->system(ctxt, cmd);
}

timer_fn(ms: int, c: chan of int)
{
	sys->sleep(ms);
	c <-= 1;
}

default_system_prompt(): string
{
	return
		"You are a coding agent running inside a minimal Inferno OS framework: one loop sends this conversation to you, executes the `shell` commands you call, and appends their stdout and stderr. Nothing else is decided for you.\n\n" +
		"Tool: `shell` (Inferno sh). Everything in Inferno is a file in the 9P namespace (/mnt/registry, /n/*, /lib, /man). Use single quotes '...' (not double quotes) in Inferno sh for strings containing `=` or `#`.";
}

default_tools_md(): string
{
	return
		"# shell\n" +
		"Execute an Inferno sh command in the current 9P namespace and return combined stdout and stderr. " +
		"Use single quotes '...' for strings containing '=' or '#'.\n" +
		"```json\n" +
		"{\"type\":\"object\"," +
		"\"properties\":{" +
		"\"command\":{\"type\":\"string\",\"description\":\"Inferno sh command to execute\"}," +
		"\"timeout\":{\"type\":\"integer\",\"description\":\"Optional timeout in seconds; 0 = no timeout\"}" +
		"},\"required\":[\"command\"]}\n" +
		"```\n";
}
