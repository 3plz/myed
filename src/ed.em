--Module Editor;

struct Document { text: buf.Buffer; lines: i64; dot: i64; version: i64; };
struct EditorState {
    current: Document; previous: Document; undoable: bool;
    sequence: i64; saved: i64; warned: bool; silent: bool; verbose: bool;
    suffix: u8; file: buf.Buffer; patternText: buf.Buffer; shellCmd: buf.Buffer;
    hasShellCmd: bool; message: str; reader: lineedit.Reader;
};
struct Parser { p: *u8; };
struct Range { first: i64; last: i64; explicit: bool; };
struct SigAction { sa_handler: usize; sa_flags: usize; sa_restorer: usize; sa_mask: u64; };

-[Add] {out: *buf.Buffer, data: *void, n: usize} -> void
if (n != 0 && !buf.Append(out, data, n)) { sys.Exit(12); }

-[SetText] {out: *buf.Buffer, text: str} -> void
buf.Clear(out);
Add(out, text, str.Len(text));

-[Say] {text: str} -> void
if (fs.WriteAll(1, text, str.Len(text)) < 0) { sys.Exit(1); }

-[Fail] {ed: *EditorState, why: str} -> int
ed->message = why;
return -1;

-[Count] {s: *u8, n: usize} -> i64
var total: i64 = 0;
for (var i: usize = 0; i < n; i++) { if (s[i] == 10) { total++; } }
return total;

// Byte offset immediately after the specified number of complete lines.
-[Offset] {doc: *Document, number: i64} -> usize
if (number == doc->lines) { return doc->text.len; }
var i: usize = 0;
while (number > 0) {
    if (doc->text.data[i] == 10) { number--; }
    i++;
}
return i;

-[EndLine] {s: *u8, start: usize} -> usize
while (s[start] != 10) { start++; }
return start;

// Construct the new buffer before exchanging it with the undo snapshot.
-[Edit] {ed: *EditorState, start: usize, end: usize, insert: *buf.Buffer, dot: i64} -> void
var doc = &ed->current;
var fresh: Document;
Add(&fresh.text, doc->text.data, start);
Add(&fresh.text, insert->data, insert->len);
Add(&fresh.text, doc->text.data + end, doc->text.len - end);
fresh.lines = doc->lines - Count(doc->text.data + start, end - start) + Count(insert->data, insert->len);
fresh.dot = dot;
if (dot > fresh.lines) { fresh.dot = fresh.lines; }
ed->sequence++;
fresh.version = ed->sequence;
buf.Free(&ed->previous.text);
ed->previous = ed->current;
ed->current = fresh;
ed->undoable = true;

-[Spaces] {cmd: *Parser} -> void
while (*cmd->p == 32 || *cmd->p == 9) { cmd->p++; }

-[Digit] {c: u8} -> bool
return c >= '0' && c <= '9';

-[Number] {cmd: *Parser} -> i64
var n: i64 = 0;
while (Digit(*cmd->p)) {
    var digit = *cmd->p - '0';
    if (n > (9223372036854775807LL - digit) / 10) { return -1; }
    n = n * 10 + digit;
    cmd->p++;
}
return n;

// Unescape the delimiter while preserving regex and replacement escapes.
-[Field] {cmd: *Parser, delim: u8, out: *buf.Buffer} -> bool
while (*cmd->p != 0 && *cmd->p != delim) {
    if (*cmd->p == 92 && cmd->p[1] != 0) {
        if (cmd->p[1] != delim) { Add(out, cmd->p, 1); }
        cmd->p++;
    }
    Add(out, cmd->p, 1);
    cmd->p++;
}
if (*cmd->p == 0) { return false; }
cmd->p++;
return true;

-[Pattern] {ed: *EditorState, token: *buf.Buffer} -> bool
if (token->len != 0) {
    var dummy: i64;
    if (pattern.Spans(token->data, null, 0, &dummy) < 0) { return false; }
    SetText(&ed->patternText, token->data as str);
}
return ed->patternText.len != 0;

-[Matches] {ed: *EditorState, line: *u8, n: usize} -> bool
var ends = Alloc(i64, n + 1);
if (ends == null) { sys.Exit(12); }
defer ends >> null;
if (pattern.Spans(ed->patternText.data, line, n, ends) < 0) { sys.Exit(12); }
for (var i: usize = 0; i <= n; i++) { if (ends[i] >= 0) { return true; } }
return false;

-[Search] {ed: *EditorState, dot: i64, forward: bool} -> i64
var doc = &ed->current;
var before: i64 = -1;
var after: i64 = -1;
var start: usize = 0;
for (var row: i64 = 1; row <= doc->lines; row++) {
    var end = EndLine(doc->text.data, start);
    if (Matches(ed, doc->text.data + start, end - start)) {
        if (forward) {
            if (row > dot) { return row; }
            if (before < 0) { before = row; }
        } else {
            if (row < dot) { before = row; }
            after = row;
        }
    }
    start = end + 1;
}
if (before >= 0) { return before; }
return after;

// -2 indicates an omitted address, -1 an invalid address.
-[Address] {ed: *EditorState, cmd: *Parser, dot: i64} -> i64
Spaces(cmd);
var c = *cmd->p;
var n: i64 = dot;
if (Digit(c)) { n = Number(cmd); }
else if (c == '.' || c == '$') {
    cmd->p++;
    if (c == '$') { n = ed->current.lines; }
} else if (c == '/' || c == '?') {
    cmd->p++;
    var token: buf.Buffer;
    defer buf.Free(&token);
    Field(cmd, c, &token);
    if (!Pattern(ed, &token)) { return -1; }
    n = Search(ed, dot, c == '/');
} else if (c != '+' && c != '-') { return -2; }
while (n >= 0) {
    Spaces(cmd);
    c = *cmd->p;
    if (c != '+' && c != '-') { break; }
    cmd->p++;
    var delta: i64 = 1;
    if (Digit(*cmd->p)) { delta = Number(cmd); }
    if (delta < 0 || n > ed->current.lines) { return -1; }
    if (c == '-') { n -= delta; } else { n += delta; }
}
if (n < 0 || n > ed->current.lines) { return -1; }
return n;

-[Addresses] {ed: *EditorState, cmd: *Parser, r: *Range} -> bool
var dot = ed->current.dot;
var a = Address(ed, cmd, dot);
if (a == -1) { return false; }
r->explicit = a >= 0;
if (a == -2) { a = dot; }
r->first = a;
r->last = a;
var c = *cmd->p;
if (c == ',' || c == ';' || c == '%') {
    cmd->p++;
    if (!r->explicit && c != ';') { r->first = 1; }
    if (c == ';') { dot = a; }
    r->explicit = true;
    var b: i64 = -2;
    if (c != '%') { b = Address(ed, cmd, dot); }
    if (b == -2) { b = ed->current.lines; }
    if (b < r->first) { return false; }
    r->last = b;
}
return true;

-[PrintLine] {s: *u8, n: usize, row: i64, style: u8} -> void
if (style == 'n') {
    var digits: [32]u8;
    var size = fmt.Int(&digits[0], row);
    fs.WriteAll(1, &digits[0], size);
    Say("\t");
}
if (style == 'l') {
    var out: buf.Buffer;
    defer buf.Free(&out);
    for (var i: usize = 0; i < n; i++) {
        var c = s[i];
        if (c == 9) { Add(&out, "\\t", 2); }
        else if (c == 13) { Add(&out, "\\r", 2); }
        else if (c == 92) { Add(&out, "\\\\", 2); }
        else if (c < 32 || c == 127) {
            var oct: [4]u8 = {92, 48, 48, 48};
            oct[1] += c / 64;
            oct[2] += (c / 8) % 8;
            oct[3] += c % 8;
            Add(&out, &oct[0], 4);
        } else { Add(&out, s + i, 1); }
    }
    if (fs.WriteAll(1, out.data, out.len) < 0) { sys.Exit(1); }
    Say("$\n");
    return;
}
if (fs.WriteAll(1, s, n) < 0) { sys.Exit(1); }
Say("\n");

-[PrintRange] {ed: *EditorState, r: *Range, style: u8} -> void
var doc = &ed->current;
var start = Offset(doc, r->first - 1);
for (var row = r->first; row <= r->last; row++) {
    var end = EndLine(doc->text.data, start);
    PrintLine(doc->text.data + start, end - start, row, style);
    start = end + 1;
}
doc->dot = r->last;

-[Input] {ed: *EditorState, out: *buf.Buffer} -> bool
var line: buf.Buffer;
defer buf.Free(&line);
while (true) {
    var status = lineedit.ReadLine(&ed->reader, &line, false, false);
    if (status < 0) { return false; }
    if (status == 0 || (line.len == 1 && line.data[0] == '.')) { break; }
    Add(out, line.data, line.len);
    Add(out, "\n", 1);
}
return true;

-[FileCommand] {ed: *EditorState, cmd: *Parser, r: *Range, op: u8} -> int
var doc = &ed->current;
if (*cmd->p != 0 && *cmd->p != 32 && *cmd->p != 9) { return Fail(ed, "Expected filename"); }
Spaces(cmd);
var path = cmd->p as str;
if (*cmd->p == 0) { path = ed->file.data as str; }
if (path == null) { return Fail(ed, "No current filename"); }
if (op == 'f') {
    if (*cmd->p != 0) { SetText(&ed->file, path); }
    io.Print(path);
    return 0;
}
if (op == 'w' || op == 'W') {
    var start: usize = 0;
    var end = doc->text.len;
    if (r->explicit) {
        if (r->first < 1) { return Fail(ed, "Invalid address"); }
        start = Offset(doc, r->first - 1);
        end = Offset(doc, r->last);
    }
    var flags: int = 577;
    if (op == 'W') { flags = 1089; }
    var fd = fs.Open(path, flags, 438);
    if (fd < 0) { return Fail(ed, "Cannot open output file"); }
    var written = fs.WriteAll(fd, doc->text.data + start, end - start);
    var closed = fs.Close(fd);
    if (written < 0 || closed < 0) { return Fail(ed, "Write failed"); }
    if (ed->file.len == 0) { SetText(&ed->file, path); }
    if (op == 'w' && start == 0 && end == doc->text.len) { ed->saved = doc->version; }
    if (!ed->silent) { io.Print(written); }
    return 0;
}
if (op == 'e' && doc->version != ed->saved && !ed->warned) {
    ed->warned = true;
    return Fail(ed, "Buffer modified");
}
var result = fs.ReadFile(path);
if (result.err != 0) { return Fail(ed, "Cannot read file"); }
var data = result.value;
defer mem.Free(data.data);
var block: buf.Buffer;
defer buf.Free(&block);
Add(&block, data.data, data.len);
if (data.len > 0 && data[data.len - 1] != 10) { Add(&block, "\n", 1); }
var rows = Count(block.data, block.len);
if (op == 'r') {
    var row = doc->lines;
    if (r->explicit) { row = r->last; }
    if (rows > 0) {
        var offset = Offset(doc, row);
        Edit(ed, offset, offset, &block, row + rows);
    }
} else {
    Edit(ed, 0, doc->text.len, &block, rows);
    buf.Free(&ed->previous.text);
    ed->undoable = false;
    ed->saved = doc->version;
}
if (*cmd->p != 0 && (op != 'r' || ed->file.len == 0)) { SetText(&ed->file, path); }
if (!ed->silent) { io.Print(data.len); }
return 0;

// Expand !! and % in !command, then execute via bash -c (with sh fallback).
-[ShellCommand] {ed: *EditorState, cmd: *Parser} -> int
var expanded: buf.Buffer;
defer buf.Free(&expanded);
var changed: bool = false;
if (*cmd->p == '!') {
    if (!ed->hasShellCmd) { return Fail(ed, "No previous command"); }
    Add(&expanded, ed->shellCmd.data, ed->shellCmd.len);
    cmd->p++;
    changed = true;
}
while (*cmd->p != 0) {
    if (*cmd->p == 92 && cmd->p[1] == '%') {
        Add(&expanded, "%", 1);
        cmd->p += 2;
    } else if (*cmd->p == 92 && cmd->p[1] != 0) {
        Add(&expanded, cmd->p, 2);
        cmd->p += 2;
    } else if (*cmd->p == '%') {
        if (ed->file.len == 0) { return Fail(ed, "No current filename"); }
        Add(&expanded, ed->file.data, ed->file.len);
        cmd->p++;
        changed = true;
    } else {
        Add(&expanded, cmd->p, 1);
        cmd->p++;
    }
}
if (!buf.Reserve(&expanded, expanded.len)) { sys.Exit(12); }
var text = expanded.data as str;
if (changed) { io.Print(text); }
SetText(&ed->shellCmd, text);
ed->hasShellCmd = true;

var args = os.StartupArgs() as *str;
var emptyEnv: [1]str;
emptyEnv[0] = null;
var envp: *str = &emptyEnv[0];
if (args != null) { envp = args + (os.ArgCount() + 1); }

// Ignore SIGINT/SIGQUIT in ed while waiting so child interrupts do not kill the editor.
var ignore: SigAction;
ignore.sa_handler = 1;
var oldInt: SigAction;
var oldQuit: SigAction;
sys.Call(13, 2, &ignore, &oldInt, 8);
sys.Call(13, 3, &ignore, &oldQuit, 8);

var pid: i64 = sys.Call(57);
if (pid < 0) {
    sys.Call(13, 2, &oldInt, null, 8);
    sys.Call(13, 3, &oldQuit, null, 8);
    return Fail(ed, "Cannot fork");
}
if (pid == 0) {
    sys.Call(13, 2, &oldInt, null, 8);
    sys.Call(13, 3, &oldQuit, null, 8);
    var argv: [4]str;
    argv[0] = "/bin/bash";
    argv[1] = "-c";
    argv[2] = text;
    argv[3] = null;
    sys.Call(59, "/bin/bash", &argv[0], envp);
    argv[0] = "/bin/sh";
    sys.Call(59, "/bin/sh", &argv[0], envp);
    sys.Exit(127);
}
var status: int = 0;
var waited: i64 = sys.Call(61, pid, &status, 0, null);
while (waited == -4) { waited = sys.Call(61, pid, &status, 0, null); }
sys.Call(13, 2, &oldInt, null, 8);
sys.Call(13, 3, &oldQuit, null, 8);
if (waited < 0) { return Fail(ed, "Wait failed"); }
if (!ed->silent) { Say("!\n"); }
return 0;

-[Replacement] {out: *buf.Buffer, repl: *buf.Buffer, match: *u8, n: usize} -> void
for (var i: usize = 0; i < repl->len; i++) {
    var c = repl->data[i];
    if (c == '&') { Add(out, match, n); }
    else {
        if (c == 92 && i + 1 < repl->len) { i++; }
        Add(out, repl->data + i, 1);
    }
}

-[Substitute] {ed: *EditorState, cmd: *Parser, r: *Range} -> int
var delim = *cmd->p;
if (delim == 0 || delim == 92 || delim == 32) { return Fail(ed, "Invalid delimiter"); }
cmd->p++;
var token: buf.Buffer;
var repl: buf.Buffer;
var changed: buf.Buffer;
defer buf.Free(&token);
defer buf.Free(&repl);
defer buf.Free(&changed);
if (!Field(cmd, delim, &token) || !Pattern(ed, &token)) { return Fail(ed, "Invalid pattern"); }
var closed = Field(cmd, delim, &repl);
var every: bool = false;
var occurrence: i64 = 1;
if (*cmd->p == 'g') { every = true; cmd->p++; }
else if (Digit(*cmd->p)) { occurrence = Number(cmd); }
var style: u8 = 0;
if (!closed) { style = 'p'; }
if (*cmd->p == 'p' || *cmd->p == 'n' || *cmd->p == 'l') { style = *cmd->p; cmd->p++; }
if (*cmd->p != 0 || occurrence < 1) { return Fail(ed, "Invalid substitution suffix"); }
var doc = &ed->current;
var start = Offset(doc, r->first - 1);
var pos = start;
var last: i64 = 0;
for (var row = r->first; row <= r->last; row++) {
    var end = EndLine(doc->text.data, pos);
    var line = doc->text.data + pos;
    var n = end - pos;
    var ends = Alloc(i64, n + 1);
    if (ends == null) { sys.Exit(12); }
    defer ends >> null;
    if (pattern.Spans(ed->patternText.data, line, n, ends) < 0) { sys.Exit(12); }
    var copy: usize = 0;
    var seen: i64 = 0;
    var previousEnd: i64 = -1;
    var i: usize = 0;
    while (i <= n) {
        var finish = ends[i];
        if (finish < 0 || (finish == (i as i64) && finish == previousEnd)) { i++; continue; }
        seen++;
        if (every || seen == occurrence) {
            Add(&changed, line + copy, i - copy);
            Replacement(&changed, &repl, line + i, finish - i);
            copy = finish;
            last = row;
            if (!every) { break; }
        }
        previousEnd = finish;
        if (finish == (i as i64)) { i++; } else { i = finish; }
    }
    Add(&changed, line + copy, n - copy + 1);
    pos = end + 1;
}
if (last == 0) { return Fail(ed, "No match"); }
Edit(ed, start, pos, &changed, last);
if (style != 0) {
    var one: Range = {last, last, true};
    PrintRange(ed, &one, style);
}
return 0;

-[Global] {ed: *EditorState, cmd: *Parser, r: *Range, inverse: bool} -> int
var delim = *cmd->p;
if (delim == 0) { return Fail(ed, "Expected pattern"); }
cmd->p++;
var token: buf.Buffer;
defer buf.Free(&token);
Field(cmd, delim, &token);
if (!Pattern(ed, &token)) { return Fail(ed, "Invalid pattern"); }
var op = *cmd->p;
if (op == 0) { op = 'p'; }
else if (cmd->p[1] != 0 || (op != 'd' && op != 'p' && op != 'n')) {
    return Fail(ed, "Expected global command p, n or d");
}
var doc = &ed->current;
var start = Offset(doc, r->first - 1);
var pos = start;
var kept: buf.Buffer;
defer buf.Free(&kept);
var removed: i64 = 0;
var dot = doc->dot;
for (var row = r->first; row <= r->last; row++) {
    var end = EndLine(doc->text.data, pos);
    var line = doc->text.data + pos;
    if (Matches(ed, line, end - pos) != inverse) {
        if (op == 'd') { dot = row - removed; removed++; }
        else { PrintLine(line, end - pos, row, op); doc->dot = row; }
    } else if (op == 'd') { Add(&kept, line, end - pos + 1); }
    pos = end + 1;
}
if (removed > 0) { Edit(ed, start, pos, &kept, dot); }
return 0;

-[Command] {ed: *EditorState, cmd: *Parser} -> int
var doc = &ed->current;
var r: Range;
if (!Addresses(ed, cmd, &r)) { return Fail(ed, "Invalid address"); }
var op = *cmd->p;
if (op != 0) { cmd->p++; }
if (op != 'q' && op != 'e') { ed->warned = false; }
if (op == 0) {
    if (!r.explicit) { r.first = doc->dot + 1; r.last = r.first; }
    op = 'p';
}
if (op == 'q' || op == 'Q' || op == 'h' || op == 'H' || op == 'u') {
    if (r.explicit || *cmd->p != 0) { return Fail(ed, "Unexpected address or suffix"); }
    if (op == 'h' || op == 'H') {
        if (op == 'H') { ed->verbose = !ed->verbose; }
        if ((op == 'h' || ed->verbose) && ed->message != null) { io.Print(ed->message); }
        return 0;
    }
    if (op == 'u') {
        if (!ed->undoable) { return Fail(ed, "Nothing to undo"); }
        var temp = ed->current;
        ed->current = ed->previous;
        ed->previous = temp;
        return 0;
    }
    if (op == 'q' && doc->version != ed->saved && !ed->warned) {
        ed->warned = true;
        return Fail(ed, "Buffer modified");
    }
    return 1;
}
if (op == '!') {
    if (r.explicit) { return Fail(ed, "Unexpected address"); }
    return ShellCommand(ed, cmd);
}
if (op == 'e' || op == 'E' || op == 'f' || op == 'r' || op == 'w' || op == 'W') {
    if (r.explicit && (op == 'e' || op == 'E' || op == 'f')) { return Fail(ed, "Unexpected address"); }
    var quit = op == 'w' && *cmd->p == 'q';
    if (quit) { cmd->p++; }
    var status = FileCommand(ed, cmd, &r, op);
    if (quit && status == 0) { return 1; }
    return status;
}
if (op == '=') {
    if (*cmd->p != 0) { return Fail(ed, "Unexpected suffix"); }
    if (!r.explicit) { io.Print(doc->lines); } else { io.Print(r.last); }
    return 0;
}
if (op == 'g' || op == 'v') {
    if (!r.explicit) { r.first = 1; r.last = doc->lines; }
    if (r.first < 1) { return Fail(ed, "Invalid address"); }
    return Global(ed, cmd, &r, op == 'v');
}
if (r.last > doc->lines || (r.first < 1 && op != 'a' && op != 'i')) {
    return Fail(ed, "Invalid address");
}
if (op == 'C') {
    if (*cmd->p != 0) { return Fail(ed, "Unexpected suffix"); }
    if (r.first != r.last) { return Fail(ed, "Expected one line"); }
    var start = Offset(doc, r.first - 1);
    var end = EndLine(doc->text.data, start);
    var line: buf.Buffer;
    defer buf.Free(&line);
    Add(&line, doc->text.data + start, end - start);
    var status = lineedit.ReadLine(&ed->reader, &line, false, true);
    if (status <= 0) { return Fail(ed, "Interactive edit failed"); }
    var changed = line.len != end - start;
    if (!changed) {
        for (var i: usize = 0; i < line.len; i++) {
            if (line.data[i] != doc->text.data[start + i]) { changed = true; break; }
        }
    }
    if (changed) {
        Add(&line, "\n", 1);
        Edit(ed, start, end + 1, &line, r.first);
    } else { doc->dot = r.first; }
    return 0;
}
if (op == 's') { return Substitute(ed, cmd, &r); }
if (op == 'd' || op == 'j' || op == 'm' || op == 't' || op == 'a' || op == 'i' || op == 'c') {
    var length = str.Len(cmd->p as str);
    if (length > 0) {
        var suffix = cmd->p[length - 1];
        if (suffix == 'p' || suffix == 'n' || suffix == 'l') {
            cmd->p[length - 1] = 0;
            ed->suffix = suffix;
        }
    }
}
var destination = doc->dot;
if (op == 'm' || op == 't') {
    destination = Address(ed, cmd, doc->dot);
    if (destination == -2) { destination = doc->dot; }
    if (destination < 0 || (op == 'm' && destination >= r.first && destination < r.last)) {
        return Fail(ed, "Invalid destination");
    }
}
if (*cmd->p != 0) { return Fail(ed, "Unexpected suffix"); }
if (op == 'p' || op == 'n' || op == 'l') { PrintRange(ed, &r, op); return 0; }
var block: buf.Buffer;
defer buf.Free(&block);
if (op == 'a' || op == 'i' || op == 'c') {
    var row = r.last;
    if (op == 'c') { row = r.first - 1; }
    if (op == 'i' && row > 0) { row--; }
    var start = Offset(doc, row);
    var end = start;
    if (op == 'c') { end = Offset(doc, r.last); }
    if (!Input(ed, &block)) { return Fail(ed, "Input failed"); }
    var next = row + Count(block.data, block.len);
    if (block.len == 0 && op == 'c') { next = row + 1; }
    if (end != start || block.len > 0) { Edit(ed, start, end, &block, next); }
    return 0;
}
var start = Offset(doc, r.first - 1);
var end = Offset(doc, r.last);
if (op == 'd') { Edit(ed, start, end, &block, r.first); return 0; }
if (op == 'j') {
    if (!r.explicit) {
        if (r.last == doc->lines) { return Fail(ed, "Invalid address"); }
        r.last++;
        end = Offset(doc, r.last);
    }
    if (r.first == r.last) { return 0; }
    var pos = start;
    while (pos < end) {
        var stop = EndLine(doc->text.data, pos);
        Add(&block, doc->text.data + pos, stop - pos);
        pos = stop + 1;
    }
    Add(&block, "\n", 1);
    Edit(ed, start, end, &block, r.first);
    return 0;
}
if (op == 't' || op == 'm') {
    var dest = Offset(doc, destination);
    var size = r.last - r.first + 1;
    if (op == 't') {
        Add(&block, doc->text.data + start, end - start);
        Edit(ed, dest, dest, &block, destination + size);
    } else if (dest < start) {
        Add(&block, doc->text.data + start, end - start);
        Add(&block, doc->text.data + dest, start - dest);
        Edit(ed, dest, end, &block, destination + size);
    } else if (dest > end) {
        Add(&block, doc->text.data + end, dest - end);
        Add(&block, doc->text.data + start, end - start);
        Edit(ed, start, dest, &block, destination);
    } else { doc->dot = r.last; }
    return 0;
}
return Fail(ed, "Unknown command");

-[Init] -> int
mod.add(std:io);
mod.add(std:fs);
mod.add(std:os);
mod.add(std:sys);
mod.add(std:buf);
mod.add(std:mem);
mod.add(std:str);
mod.add(std:fmt);
mod.add(pattern);
mod.add(lineedit);
var ed: EditorState;
defer buf.Free(&ed.current.text);
defer buf.Free(&ed.previous.text);
defer buf.Free(&ed.file);
defer buf.Free(&ed.patternText);
defer buf.Free(&ed.shellCmd);
defer lineedit.FreeHistory(&ed.reader);
var arg: int = 1;
if (arg < os.ArgCount() && str.Equals(os.Arg(arg), "-s")) { ed.silent = true; arg++; }
if (arg < os.ArgCount() && str.Equals(os.Arg(arg), "--")) { arg++; }
if (arg + 1 < os.ArgCount()) { fs.WriteAll(2, "usage: ed [-s] [file]\n", 22); return 2; }
var failed: bool = false;
if (arg < os.ArgCount()) {
    SetText(&ed.file, os.Arg(arg));
    var cmd: Parser = {"" as *u8};
    var range: Range;
    if (FileCommand(&ed, &cmd, &range, 'E') < 0) { Say("?\n"); failed = true; }
}
var input: buf.Buffer;
defer buf.Free(&input);
io.Print("Welcome to emergent ed. Version 0.0.1.");
while (true) {
    var status = lineedit.ReadLine(&ed.reader, &input, true, false);
    if (status <= 0) {
        if (status < 0 || (ed.current.version != ed.saved && !ed.warned)) { Say("?\n"); failed = true; }
        break;
    }
    if (!lineedit.AddHistory(&ed.reader, &input)) { sys.Exit(12); }
    var cmd: Parser = {input.data};
    ed.suffix = 0;
    var result = Command(&ed, &cmd);
    if (result == 0 && ed.suffix != 0) {
        if (ed.current.dot == 0) { result = Fail(&ed, "Invalid address"); }
        else {
            var one: Range = {ed.current.dot, ed.current.dot, true};
            PrintRange(&ed, &one, ed.suffix);
        }
    }
    if (result > 0) { break; }
    if (result < 0) {
        Say("?\n");
        if (ed.verbose && ed.message != null) { io.Print(ed.message); }
        failed = true;
    }
}
return failed as int;
