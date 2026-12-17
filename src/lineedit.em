--Module lineedit;

struct Reader {
    rxData: [64]u8;
    rxPos: usize;
    rxLen: usize;
    history: [100]buf.Buffer;
    historyLen: usize;
};

struct Termios {
    c_iflag: u32;
    c_oflag: u32;
    c_cflag: u32;
    c_lflag: u32;
    c_line: u8;
    c_cc: [19]u8;
};

struct Winsize {
    ws_row: u16;
    ws_col: u16;
    ws_xpixel: u16;
    ws_ypixel: u16;
};

struct PollFd {
    fd: i32;
    events: i16;
    revents: i16;
};

struct LineState {
    line: *buf.Buffer;
    cursor: usize;
    prevCursorRow: usize;
    historyPos: usize;
    historyEnabled: bool;
    draft: buf.Buffer;
};

-[Init] -> void
mod.add(std:sys);
mod.add(std:fs);
mod.add(std:buf);
mod.add(std:mem);
mod.add(std:fmt);
mod.add(std:os);
mod.add(std:str);
mod.add(std:io);

-[AppendBytes] {out: *buf.Buffer, data: *void, n: usize} -> bool
return n == 0 || buf.Append(out, data, n);

-[AppendByte] {out: *buf.Buffer, b: u8} -> bool
return buf.Push(out, b);

-[AppendCsiNum] {out: *buf.Buffer, n: usize, suffix: u8} -> bool
if (n == 0) { return true; }
var digits: [32]u8;
var count = fmt.Uint(&digits[0], n, 10);
var head: [2]u8 = {27, 91};
return AppendBytes(out, &head[0], 2) &&
       AppendBytes(out, &digits[0], count) &&
       AppendByte(out, suffix);

-[GetTermios] {fd: int, t: *Termios} -> bool
return sys.Call(16, fd, 0x5401, t) >= 0;

// Use TCSETSW (not TCSETSF) so type-ahead input stays intact while output drains.
-[SetTermios] {fd: int, t: *Termios} -> bool
var r: i64 = sys.Call(16, fd, 0x5403, t);
while (r == -4) { r = sys.Call(16, fd, 0x5403, t); }
return r >= 0;

-[IsTty] {fd: int} -> bool
var t: Termios;
return GetTermios(fd, &t);

-[IsDumbTerm] -> bool
var term = os.GetEnv("TERM");
if (term == null) { return false; }
return str.Equals(term, "dumb");

// Keep OPOST intact so \n continues to translate to CR+LF on output.
-[EnableRaw] {orig: *Termios} -> bool
var raw: Termios = *orig;
var iflagMask: u32 = 0x002 | 0x020 | 0x040 | 0x080 | 0x100 | 0x400;
var lflagMask: u32 = 0x00001 | 0x00002 | 0x00008 | 0x08000;
raw.c_iflag &= ~iflagMask;
raw.c_lflag &= ~lflagMask;
raw.c_cc[5] = 0;
raw.c_cc[6] = 1;
return SetTermios(0, &raw);

-[TermCols] -> usize
var ws: Winsize;
if (sys.Call(16, 1, 0x5413, &ws) >= 0 && ws.ws_col > 0) { return ws.ws_col; }
if (sys.Call(16, 0, 0x5413, &ws) >= 0 && ws.ws_col > 0) { return ws.ws_col; }
return 80;

-[HasBuffered] {r: *Reader} -> bool
return r->rxPos < r->rxLen;

-[WaitInput] {timeoutMs: int} -> int
var pfd: PollFd;
pfd.fd = 0;
pfd.events = 1;
pfd.revents = 0;
var res: i64 = sys.Call(7, &pfd, 1, timeoutMs);
while (res == -4) { res = sys.Call(7, &pfd, 1, timeoutMs); }
if (res < 0) { return -1; }
if (res == 0) { return 0; }
return 1;

-[ReadByte] {r: *Reader} -> int
if (r->rxPos < r->rxLen) {
    var b: u8 = r->rxData[r->rxPos];
    r->rxPos++;
    return b;
}
r->rxPos = 0;
r->rxLen = 0;
var n: i64 = fs.Read(0, &r->rxData[0], sizeof(r->rxData));
if (n < 0) { return n as int; }
if (n == 0) { return 256; }
r->rxLen = n as usize;
var b: u8 = r->rxData[0];
r->rxPos = 1;
return b;

// Returns 0..255 for a byte, 256 for EOF, 257 for timeout, < 0 on error.
-[ReadByteTimed] {r: *Reader, timeoutMs: int} -> int
if (r->rxPos < r->rxLen) {
    var b: u8 = r->rxData[r->rxPos];
    r->rxPos++;
    return b;
}
var ready = WaitInput(timeoutMs);
if (ready < 0) { return -1; }
if (ready == 0) { return 257; }
return ReadByte(r);

-[UnreadByte] {r: *Reader, b: u8} -> void
if (r->rxPos > 0) {
    r->rxPos--;
    r->rxData[r->rxPos] = b;
}

-[IsCont] {b: u8} -> bool
return (b & 0xC0) == 0x80;

-[Utf8LeadBytes] {lead: u8} -> usize
if (lead < 0x80) { return 1; }
if ((lead & 0xE0) == 0xC0 && lead >= 0xC2) { return 2; }
if ((lead & 0xF0) == 0xE0) { return 3; }
if ((lead & 0xF8) == 0xF0 && lead <= 0xF4) { return 4; }
return 1;

-[PrevChar] {s: *u8, cursor: usize} -> usize
if (cursor == 0) { return 0; }
var pos = cursor - 1;
var steps: usize = 0;
while (pos > 0 && steps < 3 && IsCont(s[pos])) {
    pos--;
    steps++;
}
if (pos < cursor - 1 && Utf8LeadBytes(s[pos]) == cursor - pos) {
    return pos;
}
return cursor - 1;

-[NextChar] {s: *u8, len: usize, cursor: usize} -> usize
if (cursor >= len) { return len; }
var expected = Utf8LeadBytes(s[cursor]);
var pos = cursor + 1;
while (pos < len && pos - cursor < expected && IsCont(s[pos])) {
    pos++;
}
return pos;

-[DecodeCodepoint] {s: *u8, len: usize, pos: usize, nextPos: *usize} -> u32
var b0: u32 = s[pos];
if (b0 < 0x80) { *nextPos = pos + 1; return b0; }
if ((b0 & 0xE0) == 0xC0 && pos + 1 < len && IsCont(s[pos + 1])) {
    *nextPos = pos + 2;
    return ((b0 & 0x1F) <<< 6) | (s[pos + 1] & 0x3F);
}
if ((b0 & 0xF0) == 0xE0 && pos + 2 < len && IsCont(s[pos + 1]) && IsCont(s[pos + 2])) {
    *nextPos = pos + 3;
    return ((b0 & 0x0F) <<< 12) | (((s[pos + 1] as u32) & 0x3F) <<< 6) | (s[pos + 2] & 0x3F);
}
if ((b0 & 0xF8) == 0xF0 && pos + 3 < len && IsCont(s[pos + 1]) && IsCont(s[pos + 2]) && IsCont(s[pos + 3])) {
    *nextPos = pos + 4;
    return ((b0 & 0x07) <<< 18) | (((s[pos + 1] as u32) & 0x3F) <<< 12) |
           (((s[pos + 2] as u32) & 0x3F) <<< 6) | (s[pos + 3] & 0x3F);
}
*nextPos = pos + 1;
return 0xFFFD;

-[CodepointWidth] {cp: u32} -> usize
if (cp < 32 || (cp >= 0x7F && cp < 0xA0)) { return 0; }
if ((cp >= 0x0300 && cp <= 0x036F) || (cp >= 0x1AB0 && cp <= 0x1AFF) ||
    (cp >= 0x1DC0 && cp <= 0x1DFF) || (cp >= 0x20D0 && cp <= 0x20FF) ||
    (cp >= 0xFE20 && cp <= 0xFE2F)) {
    return 0;
}
if (cp >= 0x1100 &&
    (cp <= 0x115F || cp == 0x2329 || cp == 0x232A ||
     (cp >= 0x2E80 && cp <= 0xA4CF && cp != 0x303F) ||
     (cp >= 0xAC00 && cp <= 0xD7A3) ||
     (cp >= 0xF900 && cp <= 0xFAFF) ||
     (cp >= 0xFE10 && cp <= 0xFE19) ||
     (cp >= 0xFE30 && cp <= 0xFE6F) ||
     (cp >= 0xFF00 && cp <= 0xFF60) ||
     (cp >= 0xFFE0 && cp <= 0xFFE6) ||
     (cp >= 0x1F300 && cp <= 0x1FAFF) ||
     (cp >= 0x20000 && cp <= 0x2FFFD) ||
     (cp >= 0x30000 && cp <= 0x3FFFD))) {
    return 2;
}
return 1;

-[AdvanceColumns] {s: *u8, len: usize, cols: usize, stopAt: usize, cursorColOut: *usize} -> usize
var col: usize = 0;
var i: usize = 0;
var recorded: bool = false;
while (i < len) {
    if (!recorded && i >= stopAt) {
        *cursorColOut = col;
        recorded = true;
    }
    if (s[i] == 9) {
        var inRow = col % cols;
        var step = 8 - (inRow % 8);
        if (inRow + step >= cols) { step = (cols - 1) - inRow; }
        col += step;
        i++;
        continue;
    }
    var nextPos: usize = i + 1;
    var cp = DecodeCodepoint(s, len, i, &nextPos);
    var w = CodepointWidth(cp);
    if (w == 2 && cols > 1 && (col % cols) == cols - 1) {
        col++;
    }
    col += w;
    i = nextPos;
}
if (!recorded) { *cursorColOut = col; }
return col;

-[IsWordChar] {c: u8} -> bool
return c >= 0x80 || (c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || c == '_';

-[WordLeft] {s: *u8, cursor: usize} -> usize
var pos = cursor;
while (pos > 0) {
    var prev = PrevChar(s, pos);
    if (IsWordChar(s[prev])) { break; }
    pos = prev;
}
while (pos > 0) {
    var prev = PrevChar(s, pos);
    if (!IsWordChar(s[prev])) { break; }
    pos = prev;
}
return pos;

-[WordRight] {s: *u8, len: usize, cursor: usize} -> usize
var pos = cursor;
while (pos < len && !IsWordChar(s[pos])) { pos = NextChar(s, len, pos); }
while (pos < len && IsWordChar(s[pos])) { pos = NextChar(s, len, pos); }
return pos;

-[SpaceWordLeft] {s: *u8, cursor: usize} -> usize
var pos = cursor;
while (pos > 0 && (s[pos - 1] == 32 || s[pos - 1] == 9)) { pos--; }
while (pos > 0 && s[pos - 1] != 32 && s[pos - 1] != 9) { pos = PrevChar(s, pos); }
return pos;

-[InsertBytes] {st: *LineState, data: *u8, n: usize} -> bool
if (n == 0) { return true; }
if (!buf.Reserve(st->line, st->line->len + n)) { return false; }
if (st->cursor < st->line->len) {
    mem.Move(st->line->data + st->cursor + n,
             st->line->data + st->cursor,
             st->line->len - st->cursor);
}
mem.Copy(st->line->data + st->cursor, data, n);
st->line->len += n;
st->line->data[st->line->len] = 0;
st->cursor += n;
return true;

-[DeleteRange] {st: *LineState, start: usize, end: usize} -> void
if (start >= end || end > st->line->len) { return; }
var count = end - start;
if (end < st->line->len) {
    mem.Move(st->line->data + start,
             st->line->data + end,
             st->line->len - end);
}
st->line->len -= count;
st->line->data[st->line->len] = 0;
if (st->cursor > end) { st->cursor -= count; }
else if (st->cursor > start) { st->cursor = start; }

-[Refresh] {st: *LineState} -> bool
var cols = TermCols();
var cursorCol: usize = 0;
var totalCols = AdvanceColumns(st->line->data, st->line->len, cols, st->cursor, &cursorCol);
var endRow: usize = 0;
if (totalCols > 0) { endRow = (totalCols - 1) / cols; }
var targetRow: usize = cursorCol / cols;
var targetCol: usize = cursorCol % cols;
var atPendingWrapEnd: bool = (cursorCol == totalCols) && (totalCols > 0) && ((totalCols % cols) == 0);
if (atPendingWrapEnd) { targetRow = endRow; }

var frame: buf.Buffer;
defer buf.Free(&frame);
var hideCursor: [6]u8 = {27, 91, '?', '2', '5', 'l'};
var showCursor: [6]u8 = {27, 91, '?', '2', '5', 'h'};
var eraseDown: [3]u8 = {27, 91, 'J'};

// Emit CR first so any pending-wrap state on prevCursorRow cancels before CUU.
var ok = AppendBytes(&frame, &hideCursor[0], 6) &&
         AppendByte(&frame, 13) &&
         AppendCsiNum(&frame, st->prevCursorRow, 'A') &&
         AppendBytes(&frame, &eraseDown[0], 3) &&
         AppendBytes(&frame, st->line->data, st->line->len);

if (ok && cursorCol < totalCols) {
    if (endRow > targetRow) {
        ok = AppendCsiNum(&frame, endRow - targetRow, 'A');
    }
    ok = ok && AppendByte(&frame, 13) && AppendCsiNum(&frame, targetCol, 'C');
}

ok = ok && AppendBytes(&frame, &showCursor[0], 6);
if (!ok || fs.WriteAll(1, frame.data, frame.len) < 0) { return false; }
st->prevCursorRow = targetRow;
return true;

-[FinishLine] {st: *LineState} -> void
var cols = TermCols();
var cursorCol: usize = 0;
var totalCols = AdvanceColumns(st->line->data, st->line->len, cols, st->cursor, &cursorCol);
var endRow: usize = 0;
if (totalCols > 0) { endRow = (totalCols - 1) / cols; }
if (endRow > st->prevCursorRow) {
    var moveBuf: buf.Buffer;
    defer buf.Free(&moveBuf);
    if (AppendCsiNum(&moveBuf, endRow - st->prevCursorRow, 'B')) {
        fs.WriteAll(1, moveBuf.data, moveBuf.len);
    }
}

-[ParseCsiParams] {params: *u8, len: usize, firstOut: *i64, modOut: *i64} -> void
*firstOut = 0;
*modOut = 1;
var i: usize = 0;
var val: i64 = 0;
var hasDigits: bool = false;
while (i < len && params[i] >= '0' && params[i] <= '9') {
    val = val * 10 + (params[i] - '0');
    hasDigits = true;
    i++;
}
if (hasDigits) { *firstOut = val; }
if (i < len && params[i] == ';') {
    i++;
    val = 0;
    hasDigits = false;
    while (i < len && params[i] >= '0' && params[i] <= '9') {
        val = val * 10 + (params[i] - '0');
        hasDigits = true;
        i++;
    }
    if (hasDigits) { *modOut = val; }
}

-[MoveLeft] {st: *LineState, word: bool, dirty: *bool} -> void
if (st->cursor == 0) { return; }
if (word) { st->cursor = WordLeft(st->line->data, st->cursor); }
else { st->cursor = PrevChar(st->line->data, st->cursor); }
*dirty = true;

-[MoveRight] {st: *LineState, word: bool, dirty: *bool} -> void
if (st->cursor >= st->line->len) { return; }
if (word) { st->cursor = WordRight(st->line->data, st->line->len, st->cursor); }
else { st->cursor = NextChar(st->line->data, st->line->len, st->cursor); }
*dirty = true;

-[MoveHome] {st: *LineState, dirty: *bool} -> void
if (st->cursor == 0) { return; }
st->cursor = 0;
*dirty = true;

-[MoveEnd] {st: *LineState, dirty: *bool} -> void
if (st->cursor >= st->line->len) { return; }
st->cursor = st->line->len;
*dirty = true;

-[DeleteAtCursor] {st: *LineState, dirty: *bool} -> void
if (st->cursor >= st->line->len) { return; }
var next = NextChar(st->line->data, st->line->len, st->cursor);
DeleteRange(st, st->cursor, next);
*dirty = true;

-[DeleteWordLeft] {st: *LineState, dirty: *bool} -> void
if (st->cursor == 0) { return; }
var start = SpaceWordLeft(st->line->data, st->cursor);
DeleteRange(st, start, st->cursor);
*dirty = true;

-[PrepareExitLine] {st: *LineState, orig: *Termios, dirty: bool, suffix: str} -> bool
if (dirty && !Refresh(st)) { return false; }
FinishLine(st);
SetTermios(0, orig);
return fs.WriteAll(1, suffix, str.Len(suffix)) >= 0;

// History is bounded and contains commands only, never text entered in input mode.
-[FreeHistory] {reader: *Reader} -> void
for (var i: usize = 0; i < reader->historyLen; i++) { buf.Free(&reader->history[i]); }

-[AddHistory] {reader: *Reader, line: *buf.Buffer} -> bool
if (line->len == 0) { return true; }
if (reader->historyLen == 100) {
    buf.Free(&reader->history[0]);
    for (var i: usize = 1; i < 100; i++) { reader->history[i - 1] = reader->history[i]; }
    reader->historyLen--;
    var empty: buf.Buffer;
    reader->history[reader->historyLen] = empty;
}
if (!buf.Append(&reader->history[reader->historyLen], line->data, line->len)) { return false; }
reader->historyLen++;
return true;

-[MoveHistory] {reader: *Reader, st: *LineState, up: bool, dirty: *bool} -> void
if (!st->historyEnabled) { return; }
if (up) {
    if (st->historyPos == 0) { return; }
    if (st->historyPos == reader->historyLen) {
        buf.Clear(&st->draft);
        if (!buf.Append(&st->draft, st->line->data, st->line->len)) { return; }
    }
    st->historyPos--;
} else {
    if (st->historyPos >= reader->historyLen) { return; }
    st->historyPos++;
}
var source = &st->draft;
if (st->historyPos < reader->historyLen) { source = &reader->history[st->historyPos]; }
if (!buf.Reserve(st->line, source->len)) { return; }
buf.Clear(st->line);
buf.Append(st->line, source->data, source->len);
st->cursor = st->line->len;
*dirty = true;

-[HandleEscape] {reader: *Reader, st: *LineState, dirty: *bool} -> void
// Short poll timeout distinguishes standalone Esc from multi-byte arrow/function sequences.
var b1 = ReadByteTimed(reader, 50);
if (b1 < 0 || b1 >= 256) { return; }
if (b1 == '[') {
    var params: [32]u8;
    var plen: usize = 0;
    var finalByte: u8 = 0;
    while (true) {
        var b = ReadByteTimed(reader, 50);
        if (b < 0 || b >= 256) { return; }
        if (b >= 0x40 && b <= 0x7E) {
            finalByte = b as u8;
            break;
        }
        if (plen < 31) {
            params[plen] = b as u8;
            plen++;
        }
    }
    params[plen] = 0;
    if (plen > 0 && (params[0] < '0' || params[0] > '9')) { return; }
    var first: i64 = 0;
    var modifier: i64 = 1;
    ParseCsiParams(&params[0], plen, &first, &modifier);
    var wordMod = modifier > 1 && (((modifier - 1) & 6) != 0);
    if (finalByte == 'A' && modifier == 1) { MoveHistory(reader, st, true, dirty); }
    else if (finalByte == 'B' && modifier == 1) { MoveHistory(reader, st, false, dirty); }
    else if (finalByte == 'D') { MoveLeft(st, wordMod, dirty); }
    else if (finalByte == 'C') { MoveRight(st, wordMod, dirty); }
    else if (finalByte == 'H') { MoveHome(st, dirty); }
    else if (finalByte == 'F') { MoveEnd(st, dirty); }
    else if (finalByte == '~') {
        if (first == 1 || first == 7) { MoveHome(st, dirty); }
        else if (first == 4 || first == 8) { MoveEnd(st, dirty); }
        else if (first == 3) { DeleteAtCursor(st, dirty); }
    }
    return;
}
if (b1 == 'O') {
    var b2 = ReadByteTimed(reader, 50);
    if (b2 == 'A') { MoveHistory(reader, st, true, dirty); }
    else if (b2 == 'B') { MoveHistory(reader, st, false, dirty); }
    else if (b2 == 'D') { MoveLeft(st, false, dirty); }
    else if (b2 == 'C') { MoveRight(st, false, dirty); }
    else if (b2 == 'd') { MoveLeft(st, true, dirty); }
    else if (b2 == 'c') { MoveRight(st, true, dirty); }
    else if (b2 == 'H') { MoveHome(st, dirty); }
    else if (b2 == 'F') { MoveEnd(st, dirty); }
    return;
}
if (b1 == 'b' || b1 == 'B') { MoveLeft(st, true, dirty); }
else if (b1 == 'f' || b1 == 'F') { MoveRight(st, true, dirty); }
else if (b1 == 127 || b1 == 8) { DeleteWordLeft(st, dirty); }

// Return 1 for a line (without LF), 0 for EOF, negative errno on failure.
-[ReadLine] {reader: *Reader, line: *buf.Buffer, historyEnabled: bool, initial: bool} -> int
var orig: Termios;
if (IsDumbTerm() || !GetTermios(0, &orig) || !IsTty(1)) {
    if (initial) { return -1; }
    return io.ReadLine(line);
}
if (!initial) { buf.Clear(line); }
if (!buf.Reserve(line, 0)) { return -12; }
if (!EnableRaw(&orig)) {
    if (initial) { return -1; }
    return io.ReadLine(line);
}
defer SetTermios(0, &orig);

var st: LineState;
st.line = line;
st.cursor = line->len;
st.prevCursorRow = 0;
st.historyPos = reader->historyLen;
st.historyEnabled = historyEnabled;
defer buf.Free(&st.draft);
var dirty: bool = initial && line->len > 0;
if (dirty) {
    if (!Refresh(&st)) { return -1; }
    dirty = false;
}

while (true) {
    var b = ReadByte(reader);
    if (b < 0) { return b; }
    if (b == 256 && line->len == 0) { return 0; }
    if (b == 256 || b == 13 || b == 10) {
        if (!PrepareExitLine(&st, &orig, dirty, "\n")) { return -1; }
        return 1;
    }
    if (b == 4) {
        if (line->len == 0) { return 0; }
        DeleteAtCursor(&st, &dirty);
    } else if (b == 3 || b == 28) {
        var msg = "\n";
        var sig: int = 3;
        if (b == 3) { msg = "^C\n"; sig = 2; }
        if (!PrepareExitLine(&st, &orig, dirty, msg)) { return -1; }
        sys.Call(62, sys.GetPid(), sig);
        if (!EnableRaw(&orig)) { return -1; }
        buf.Clear(line);
        st.cursor = 0;
        st.prevCursorRow = 0;
        dirty = false;
    } else if (b == 26) {
        if (!PrepareExitLine(&st, &orig, dirty, "\n")) { return -1; }
        sys.Call(62, sys.GetPid(), 20);
        if (!EnableRaw(&orig)) { return -1; }
        st.prevCursorRow = 0;
        if (line->len > 0) { dirty = true; }
    } else if (b == 127 || b == 8) {
        if (st.cursor > 0) {
            var prev = PrevChar(line->data, st.cursor);
            DeleteRange(&st, prev, st.cursor);
            dirty = true;
        }
    } else if (b == 1) {
        MoveHome(&st, &dirty);
    } else if (b == 5) {
        MoveEnd(&st, &dirty);
    } else if (b == 2) {
        MoveLeft(&st, false, &dirty);
    } else if (b == 6) {
        MoveRight(&st, false, &dirty);
    } else if (b == 11) {
        if (st.cursor < line->len) { DeleteRange(&st, st.cursor, line->len); dirty = true; }
    } else if (b == 21) {
        if (st.cursor > 0) { DeleteRange(&st, 0, st.cursor); dirty = true; }
    } else if (b == 23) {
        DeleteWordLeft(&st, &dirty);
    } else if (b == 27) {
        HandleEscape(reader, &st, &dirty);
    } else if (b == 9 || (b >= 32 && b != 127)) {
        var expected = Utf8LeadBytes(b as u8);
        var seq: [4]u8;
        seq[0] = b as u8;
        var seqLen: usize = 1;
        while (seqLen < expected) {
            var next = ReadByteTimed(reader, 50);
            if (next < 0 || next >= 256) { break; }
            if (!IsCont(next as u8)) {
                UnreadByte(reader, next as u8);
                break;
            }
            seq[seqLen] = next as u8;
            seqLen++;
        }
        if (!InsertBytes(&st, &seq[0], seqLen)) { return -12; }
        dirty = true;
    }
    if (dirty && !HasBuffered(reader)) {
        if (!Refresh(&st)) { return -1; }
        dirty = false;
    }
}
return 0;
