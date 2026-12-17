--Module pattern;

// For every possible start, store the end of the longest matching span.
// -1 means no match. Evaluate atoms backwards without recursive backtracking.
-[Spans] {pat: *u8, line: *u8, n: usize, ends: *i64} -> int
mod.add(std:regex);
mod.add(std:str);
var atoms = Alloc(usize, str.Len(pat as str) + 1);
if (atoms == null) { return -12; }
defer atoms >> null;
var count: usize = 0;
var pos: usize = 0;
var anchored: bool = pat[0] == '^';
if (anchored) { pos++; }
var atEnd: bool = false;
while (pat[pos] != 0) {
    if (pat[pos] == '$' && pat[pos + 1] == 0) { atEnd = true; break; }
    atoms[count] = pos;
    count++;
    pos = regex.End(pat, pos);
    if (pos == 0) { return -22; }
    if (regex.Repeat(pat[pos])) { pos++; }
}
for (var i: usize = 0; i <= n; i++) {
    ends[i] = i;
    if (atEnd && i != n) { ends[i] = -1; }
}
while (count > 0) {
    count--;
    pos = atoms[count];
    var q = pat[regex.End(pat, pos)];
    var optional = q == '*' || q == '?';
    var repeated = q == '*' || q == '+';
    var previous = ends[n];
    if (!optional) { ends[n] = -1; }
    var i = n;
    while (i > 0) {
        i--;
        var old = ends[i];
        var best: i64 = -1;
        if (optional) { best = old; }
        if (regex.Accept(pat + pos, line[i])) {
            if (previous > best) { best = previous; }
            if (repeated && ends[i + 1] > best) { best = ends[i + 1]; }
        }
        ends[i] = best;
        previous = old;
    }
}
if (anchored) {
    for (var i: usize = 1; i <= n; i++) { ends[i] = -1; }
}
return 0;
