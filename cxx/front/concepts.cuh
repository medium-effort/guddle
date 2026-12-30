// C++20 concepts and requires syntax helpers. Index skips requires-clauses while recording
// declarations; Sema skips requires-expressions while reading expressions. Constraint
// satisfaction is not evaluated here; the syntax is consumed so MSVC STL headers parse.
#pragma once

// Angle-bracket matching for template-ids inside constraint expressions. Mirrors Index::angles.
HD u32 cx_angles(const Core& x, u32 p) {
    const u32 e = x.tk(p).encl; int d = 0;
    for (u32 q = p; x.tk(q).kind != T_EOF && x.tk(q).encl == e; q++) {
        if (x.tk(q).kind != T_P) continue;
        const u64 c = x.tk(q).h;
        if (c == '<') { if (q == p || x.isid(q - 1)) d++; }
        else if (c == '>') { if (!--d) { const u8 k = x.tk(q + 1).kind; return k == T_NUM || k == T_STR || k == T_CHR ? 0 : q + 1; } }
        else if (c == '(' || c == '[' || c == '{') q = x.tk(q).match;
        else if (c == ';' || c == ')' || c == '}') return 0;
    }
    return 0;
}

NI u32 cx_primary(const Core& x, u32 p);

// Qualified names, member access, template arguments, calls, indexing, and postfix ++/--.
NI u32 cx_postfix(const Core& x, u32 p) {
    for (;;) {
        if (x.isp(p, COLONS)) {
            u32 q = p + 1; if (x.isid(q)) {
                if (x.isk(q, h_template)) q++;
                if (x.isid(q)) q++;
                if (x.isp(q, '<')) { const u32 a = cx_angles(x, q); if (a) q = a; }
                p = q; continue;
            }
            break;
        }
        if (x.isp(p, '.') || x.isp(p, ARROW)) {
            u32 q = p + 1;
            if (x.isid(q)) {
                if (x.isk(q, h_template)) q++;
                if (x.isid(q)) q++;
                if (x.isp(q, '<')) { const u32 a = cx_angles(x, q); if (a) q = a; }
                p = q; continue;
            }
            break;
        }
        if (x.isp(p, '<')) { const u32 a = cx_angles(x, p); if (a) { p = a; continue; } }
        if (x.isp(p, '(') || x.isp(p, '[')) { p = x.tk(p).match + 1; continue; }
        if (x.isp(p, DOTS) || x.isp(p, P2('+', '+')) || x.isp(p, P2('-', '-'))) { p++; continue; }
        break;
    }
    return p;
}

// One primary expression, skipping balanced groups wholesale.
NI u32 cx_primary(const Core& x, u32 p) {
    for (;;) {
        if (x.isp(p, '!') || x.isp(p, '~') || x.isp(p, '-') || x.isp(p, '+') || x.isp(p, '*') || x.isp(p, '&') ||
            x.isp(p, P2('+', '+')) || x.isp(p, P2('-', '-')) || x.isp(p, DOTS)) { p++; continue; }
        break;
    }
    if (x.isp(p, '(') || x.isp(p, '[') || x.isp(p, '{')) { p = x.tk(p).match + 1; return cx_postfix(x, p); }
    if (x.isp(p, COLONS)) { p++; return cx_primary(x, p); } // leading global ::
    if (x.tk(p).kind == T_NUM || x.tk(p).kind == T_STR || x.tk(p).kind == T_CHR) { p++; return cx_postfix(x, p); }
    if (x.isid(p)) {
        if (x.isk(p, h_requires)) { // requires-expression: requires (params)? { requirements }
            p++;
            if (x.isp(p, '(')) p = x.tk(p).match + 1;
            if (x.isp(p, '{')) p = x.tk(p).match + 1;
            return cx_postfix(x, p);
        }
        p++;
        if (x.isp(p, '<')) { const u32 a = cx_angles(x, p); if (a) p = a; }
        return cx_postfix(x, p);
    }
    return p;
}

HD bool cx_binary(u64 h) {
    if (h == '<' || h == '>' || h == '+' || h == '-' || h == '*' || h == '/' || h == '%' ||
        h == '&' || h == '|' || h == '^') return true;
    return h == P2('&', '&') || h == P2('|', '|') || h == P2('=', '=') || h == P2('!', '=') ||
           h == P2('<', '=') || h == P2('>', '=') || h == P2('<', '<') || h == P2('>', '>') ||
           h == P3('<', '<', '=') || h == P3('>', '>', '=') || h == P3('<', '=', '>');
}

// Skip a constraint-expression starting at p. Stops when the next token cannot continue
// an expression, which is where the following declaration or function body begins.
NI u32 cx_skip_expr(const Core& x, u32 p) {
    for (;;) {
        u32 q = cx_primary(x, p);
        if (q == p) return p;
        p = q;
        while (x.tk(p).kind == T_P) {
            const u64 h = x.tk(p).h;
            if (h == '?') {
                p++;
                q = cx_primary(x, p);
                if (q == p) return p;
                p = q;
                if (x.isp(p, ':')) {
                    p++;
                    q = cx_primary(x, p);
                    if (q == p) return p;
                    p = q;
                }
                continue;
            }
            if (!cx_binary(h)) break;
            p++;
            q = cx_primary(x, p);
            if (q == p) return p;
            p = q;
        }
        return p;
    }
}

// Skip the tokens after a requires keyword in a requires-clause.
NI u32 cx_skip_clause(const Core& x, u32 p) { return cx_skip_expr(x, p); }

// Skip a requires-expression whose requires keyword is at p.
NI u32 cx_skip_requires(const Core& x, u32 p) { return cx_primary(x, p); }

// Record a C++20 `concept Name = constraint-expression;` declaration (p at concept).
template <class I, class W> NI u32 cx_concept_decl(I& x, u32 p, Ent& e, W& w) {
    if (!x.isid(p + 1) || !x.isp(p + 2, '=')) return x.past(p, ';') + 1;
    e.kind = E_CONCEPT; e.name = p + 1; e.h = x.tk(p + 1).h; e.type = p + 2; e.init = p + 3;
    u32 q = cx_skip_expr(x, p + 3);
    if (x.isp(q, ';')) q++; else q = x.past(q, ';') + 1;
    x.ent(e, w); return q;
}
