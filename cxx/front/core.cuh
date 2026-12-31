// Shared by all parts of the C++ front end: tokens, tables, and the lock-free hash tables that let
// many GPU threads add types and functions at the same time. Compiles for the GPU (nvcc) and the CPU (cl).
#pragma once
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifdef __CUDACC__
#include <cuda_runtime.h>
#define HD __host__ __device__ inline
#define NI __host__ __device__ __noinline__
#define HDL __host__ __device__ // lambdas
#else
#define HD inline
#define NI inline
#define HDL
#endif
typedef uint8_t u8; typedef uint16_t u16; typedef uint32_t u32; typedef uint64_t u64; typedef int32_t i32; typedef int64_t i64;

// ---------------------------------------------------------------- names and tokens
constexpr u64 FNV0 = 14695981039346656037ULL, FNV1 = 1099511628211ULL;
constexpr u64 H(const char* s) { u64 h = FNV0; while (*s) { h ^= (u8)*s++; h *= FNV1; } return h; }
HD u64 mix(u64 h, u64 v) { h ^= v + 0x9E3779B97F4A7C15ULL + (h << 6) + (h >> 2); return h * FNV1; }
#define KW(n) static constexpr u64 h_##n = H(#n);
KW(alignas) KW(alignof) KW(auto) KW(bool) KW(break) KW(case) KW(char) KW(char8_t) KW(char16_t) KW(char32_t) KW(class) KW(const) KW(const_cast) KW(constexpr)
KW(continue) KW(decltype) KW(default) KW(delete) KW(do) KW(double) KW(else) KW(enum) KW(explicit) KW(extern) KW(false) KW(final) KW(float) KW(for)
KW(friend) KW(goto) KW(if) KW(inline) KW(int) KW(long) KW(mutable) KW(namespace) KW(new) KW(noexcept) KW(nullptr) KW(operator) KW(override)
KW(private) KW(protected) KW(public) KW(register) KW(reinterpret_cast) KW(return) KW(short) KW(signed) KW(sizeof) KW(static) KW(static_assert)
KW(static_cast) KW(struct) KW(switch) KW(template) KW(this) KW(thread_local) KW(true) KW(typedef) KW(typename) KW(union) KW(unsigned) KW(using)
KW(virtual) KW(void) KW(volatile) KW(wchar_t) KW(while) KW(main) KW(__int8) KW(__int16) KW(__int32) KW(__int64) KW(__alignof) KW(__pragma) KW(__declspec) KW(__attribute__)
KW(__forceinline) KW(__inline) KW(_Pragma) KW(__cdecl) KW(__stdcall) KW(__fastcall) KW(__vectorcall) KW(__thiscall) KW(__clrcall) KW(__ptr64)
KW(__ptr32) KW(__unaligned) KW(__restrict) KW(__w64) KW(__extension__) KW(R) KW(LR) KW(u8R) KW(uR) KW(UR) KW(L) KW(u8) KW(u) KW(U) KW(typeid) KW(throw) KW(__underlying_type)
KW(concept) KW(requires) KW(consteval) KW(constinit) KW(__nullptr)
#undef KW
static constexpr u64 h_dtor = H("~"), h_ctor = H("(ctor)"), h_inherit = H("(using ctor)"), h_lambda = H("(lambda)"), h_local = H("(local)"), h_guide = H("(guide)"), h_conv = H("(conversion)"), h_op = H("operator");
HD u64 h_oper(u64 punct) { return mix(h_op, punct); }

enum TokKind : u8 { T_EOF, T_ID, T_NUM, T_STR, T_CHR, T_P };
constexpr u64 P2(char a, char b) { return (u64)(u8)a | ((u64)(u8)b << 8); }
constexpr u64 P3(char a, char b, char c) { return P2(a, b) | ((u64)(u8)c << 16); }
constexpr u64 COLONS = P2(':', ':'), ANDAND = P2('&', '&'), DOTS = P3('.', '.', '.'), ARROW = P2('-', '>');
struct Tok {
    u64 h;      // name: hash; punctuation: its characters
    u32 off, len;
    u32 match;  // the other bracket of a pair
    u32 encl;   // the bracket this token is inside, 0 at file level
    u8 kind, adj; // adj: 1 no space before it, 2 __declspec(align) before it
    u8 pack;    // active #pragma pack(N) at this token, 0 = default
    u8 align;   // __declspec(align(N)) before this token, 0 = none
    u32 attr;   // uuid("...") source offset before this token, 0 = none
};

// ---------------------------------------------------------------- what the declaration reader records
enum EntKind : u32 { E_NONE, E_NS, E_USINGDIR, E_NSALIAS, E_CLASS, E_SPEC, E_ENUM, E_ENUMR, E_TYPEDEF, E_USING, E_FUNC, E_VAR, E_VARSPEC, E_OUTDEF, E_ASSERT, E_CONCEPT };
enum EntFlags : u32 {
    F_STATIC = 1, F_VIRTUAL = 2, F_EXPLICIT = 4, F_CONSTEXPR = 8, F_CONST = 16, F_PURE = 32, F_DELETED = 64, F_DEFAULTED = 128, F_CTOR = 256,
    F_DTOR = 512, F_CONV = 1024, F_ELLIPSIS = 2048, F_ALIAS = 4096, F_EXTERN = 8192, F_EXTC = 16384, F_FRIEND = 32768, F_ANON = 65536,
    F_UNION = 1 << 17, F_FULLSPEC = 1 << 18, F_SCOPED = 1 << 19, F_BRACE = 1 << 20, F_LREF = 1 << 21, F_RREF = 1 << 22, F_INLINE = 1 << 23,
    F_TEMPLATE = 1 << 24, F_MUTABLE = 1 << 25, F_VOLATILE = 1 << 26, F_NOEXCEPT = 1 << 27, F_TRAILING = 1 << 28, F_FINAL = 1 << 29, F_ALIGNED = 1 << 30, F_LAMBDA = 1u << 31
};
struct Ent {
    u64 h, scope;       // name, and the scope it was declared in
    u64 sub;            // namespace, class, enum: the scope it opens
    u32 kind, flags;
    u32 name;           // token
    u32 type, decl;     // tokens: start of the type, start of this declarator
    u32 body;           // '{', or 0
    u32 init;           // variable: initializer; constructor: first member initializer; class: first base; enumerator: last explicit value
    u32 bits;           // bit-field width; noexcept(...) condition; trailing return type is in `type`
    u32 tp0, ntp, par0, npar;
    i32 next;           // next entity with the same scope and name
    i32 parent, ns;     // enclosing class and namespace, or -1
    i32 child, sib;     // class members in order
    u32 aux;            // enumerator: its enum, and npar counts from `init`; variable or function specialization: its '<'
    u32 req;            // requires-clause token after `requires`, 0 = none
    u32 win;            // first alignas(...) token of this declaration, 0 = none
    u8 align;           // __declspec(align(N)) on this declaration, 0 = none
    u8 dll;             // __declspec(dllexport)=1, __declspec(dllimport)=2
    u8 transparent;     // extern "C"/"C++" linkage block: transparent lookup scope, not anonymous namespace
    u8 ceval;           // consteval declaration
};
struct TPar { u64 h; u32 kind, pack, type, def; };   // kind: 0 type, 1 value, 2 template
struct Par { u32 ts, te, def; };

// ---------------------------------------------------------------- types
enum TypeKind : u32 {
    K_NONE, K_VOID, K_BOOL, K_CHAR, K_SCHAR, K_UCHAR, K_CHAR8, K_WCHAR, K_CHAR16, K_CHAR32, K_SHORT, K_USHORT, K_INT, K_UINT, K_LONG, K_ULONG, K_LLONG,
    K_ULLONG, K_FLOAT, K_DOUBLE, K_LDOUBLE, K_NULLPTR, K_AUTO, K_DAUTO, K_BUILTINS,
    K_CV,       // a: type, n: 1 const, 2 volatile
    K_PTR, K_LREF, K_RREF,
    K_ARR,      // a: element, n: length; K_UARR: unknown length
    K_UARR,
    K_FUNC,     // a: result, list: parameters, n: FuncFlags
    K_MEMPTR,   // a: member type, own: class
    K_CLASS,    // a: entity of the main template, list: arguments, own: enclosing class
    K_ENUM,     // a: entity, own: enclosing class
    // the rest only occurs as a template argument or inside a template that is not filled in yet
    K_VALUE,    // a: type, val
    K_TMPL,     // a: entity, own: enclosing class
    K_PACK,     // list
    K_TPARAM,   // a: number, n: 1 for a pack, list: arguments when it is a template
    K_EXPAND,   // a: pattern of `x...`
    K_DEP       // depends on a template parameter in a way that cannot be deduced
};
enum FuncFlags : u32 { FF_ELLIPSIS = 1, FF_NOEXCEPT = 2, FF_CONST = 4, FF_VOLATILE = 8, FF_LREF = 16, FF_RREF = 32 };
struct Type { u32 k, a, n, own, list, dep; i64 val; };
static constexpr i32 RESULT = 0x40000000, PICK = 0x10000000; // added to the number of a function: only its return type; of a template: only which specialization fits
static constexpr i32 EMIT = 0x20000000; // added to the number of a variable: the variable itself, not only its value
struct Inst { i32 ent; u32 cls, args, ret, status, errtok, on, root, vars, params, sig, fini; const char* msg; }; // one function or variable to write
enum InstStatus : u32 { I_NEW, I_DONE, I_ERROR, I_DEEP /* no thread has enough room for it */ };

struct Memo { i32 ent; u32 cls, args, t, cat, known; i64 v; }; // a constant or alias that has been worked out

// ---------------------------------------------------------------- the tree of a function
// Printed as C for now. `next` links the statements of a block and the arguments of a call.
enum Op : u32 {
    X_NONE, X_INT /* a, b: value */, X_TOK /* a: number */, X_STR /* a: first token, b: how many */, X_LOCAL /* a: L_VAR */, X_GLOBAL /* a: instance */, X_FN /* a: instance */,
    X_SELF, X_UN /* a, c: operator */, X_POST, X_BIN /* a, b, c: operator */, X_ASSIGN, X_COND /* a, b, c */, X_COMMA /* a, b */, X_CALL /* a: function, b: arguments */,
    X_FIELD /* a: object, b: member */, X_BASE /* a: object, b: number of the base, c: 1 if it takes no room */, X_DEREF, X_ADDR, X_CAST, X_ZERO /* a: object */, X_TYPEID /* a: type */, X_UUIDOF /* a: source offset of the uuid string */, X_ICE /* 1 in constants, 0 when the program runs */, X_HOLE /* a: the object, filled in later */,
    X_INIT /* a class value that has no place yet. a: expression that builds it, b: its X_HOLE */, X_VPTR /* a: object */, X_SLOT /* a: object, b: number, c: parameter types; t: result */, X_VTABLE /* a: instance */, X_VBASE /* t: base, a: object, b: table entry, c: vbptr offset */, X_VBGLOBAL /* a: 0 ctor busy, 1 dtor busy */, X_VBSET /* t: class, a: vbptr slot offset */, X_COPYSTR /* a: array, b: string */,
    S_EXPR, S_IF, S_WHILE, S_DO, S_FOR, S_RET, S_BREAK, S_CONT, S_BLOCK, S_SWITCH, S_CASE, S_DEFAULT, S_LABEL, S_GOTO, S_ONCE /* a: L_VAR, b: statement run the first time */,
    L_VAR /* a: name, b: previous local, c: LocalFlags, d: number, e: next of all locals */, L_TYPE, L_NS /* using namespace. c: namespace */, L_USE /* using X::name. c: entity, d: class */, L_PACK /* c: how many, d: first element, linked by next */
};
enum LocalFlags : u32 { LF_BYPTR = 1 /* the variable holds the address */, LF_DTOR = 2, LF_KNOWN = 4 /* next: X_INT */, LF_STATIC = 8, LF_PARAM = 16, LF_MAYBE = 32 /* a flag says if it was built */, LF_CONSTEXPR = 64, LF_TLS = 128 /* thread_local local static */ };
struct Node { u32 op, t, a, b, c, d, next, e; };

enum Counter { C_ENT, C_TPAR, C_PAR, C_TYPE, C_LIST, C_INST, C_MEMO, C_NODE, C_ERR, C_FULL, C_N };
struct Db {
    const char* src; Tok* tok; Ent* ent; TPar* tpar; Par* par; u32* names;  // names: hash table of entities
    Type* type; u32* types; u32* list; u32* lists; Inst* inst; u32* insts;
    u32 *sel, *selargs; // per class type: the entity that defines it (plus 1), and the arguments of that entity
    Memo* memo; u32* memos; Node* node; u32 cap_node;
    u32* cnt; char* room; u32 rooms, room_size; // room: what each thread may use besides its stack, see Sema::Room
    u32 nsrc, ntok, cap_tok, cap_ent, cap_tpar, cap_par, cap_type, cap_list, cap_inst, cap_memo, mask, stack;
};

// ---------------------------------------------------------------- atomics that also work on the CPU
HD u32 a_add(u32* p, u32 v) {
#ifdef __CUDA_ARCH__
    return atomicAdd(p, v);
#else
    u32 o = *p; *p += v; return o;
#endif
}
HD u32 a_cas(u32* p, u32 c, u32 v) {
#ifdef __CUDA_ARCH__
    return atomicCAS(p, c, v);
#else
    u32 o = *p; if (o == c) *p = v; return o;
#endif
}
HD void a_fence() {
#ifdef __CUDA_ARCH__
    __threadfence();
#endif
}
HD u32 a_load(const u32* p) { return *(const volatile u32*)p; }
HD void a_store(u32* p, u32 v) { a_fence(); *(volatile u32*)p = v; }

HD u32 slot(u64 h) { h ^= h >> 32; h *= 0xD6E8FEB86659FD93ull; h ^= h >> 32; h *= 0xD6E8FEB86659FD93ull; return (u32)(h >> 32); } // where to start in a hash table: spreads similar values

struct Core {
    Db* D;
    HD const Tok& tk(u32 i) const { return D->tok[i]; }
    HD bool isp(u32 i, u64 c) const { return D->tok[i].kind == T_P && D->tok[i].h == c; }
    HD bool isk(u32 i, u64 h) const { return D->tok[i].kind == T_ID && D->tok[i].h == h; }
    HD bool isid(u32 i) const { return D->tok[i].kind == T_ID; }
    HD const Ent& en(i32 i) const { return D->ent[i]; }
    HD const Type& ty(u32 t) const { return D->type[t]; }
    HD u32 ln(u32 l) const { return D->list[l]; }                 // length of a list
    HD u32 li(u32 l, u32 i) const { return D->list[l + 1 + i]; }  // item of a list
    HD void full(u32 what) const { a_cas(D->cnt + C_FULL, 0, what + 1); }

    // Each table: 0 is empty, BUSY means another thread is adding this entry right now.
    // On Pascal and older (no independent thread scheduling) a lane must not spin in a
    // separate BUSY loop while the lane that owns the slot is still inside make(): the
    // warp-cooperative retry loop below lets every lane advance to the next iteration so
    // the owner can store its id and waiting lanes can observe it.
    static constexpr u32 BUSY = 0xFFFFFFFFu;
    template <class Same, class Make> HD u32 intern(u32* table, u64 h, Same same, Make make) const {
        u32 s = slot(h) & D->mask;
        u32 id = 0;
        bool done = false;
        while (!done) {
            u32 v = a_load(table + s);
            if (!v) {
                v = a_cas(table + s, 0, BUSY);
                if (!v) { id = make(); a_store(table + s, id); done = true; }
            }
            if (!done && v != BUSY) {
                a_fence();
                if (same(v)) { id = v; done = true; }
                else s = (s + 1) & D->mask;
            }
        }
        return id;
    }
    NI u32 mk(const Type& n) const {
        u64 h = mix(mix(mix(mix(mix(n.k, n.a), n.n), n.own), n.list), (u64)n.val);
        return intern(D->types, h,
            [&](u32 v) { const Type& o = D->type[v]; return o.k == n.k && o.a == n.a && o.n == n.n && o.own == n.own && o.list == n.list && o.val == n.val; },
            [&]() -> u32 { u32 id = a_add(D->cnt + C_TYPE, 1); if (id >= D->cap_type) { full(C_TYPE); return K_INT; } D->type[id] = n; D->type[id].dep = depends(n); return id; });
    }
    HD u32 mk(u32 k, u32 a = 0, u32 n = 0, u32 list = 0, u32 own = 0) const { Type t{}; t.k = k; t.a = a; t.n = n; t.list = list; t.own = own; return mk(t); }
    HD u32 mkval(u32 type, i64 v) const { Type t{}; t.k = K_VALUE; t.a = type; t.val = v; return mk(t); }
    NI u32 depends(const Type& n) const {
        if (n.k >= K_TPARAM) return 1;
        if (n.k < K_BUILTINS) return 0;
        if (n.k != K_CLASS && n.k != K_ENUM && n.k != K_TMPL && n.a && ty(n.a).dep) return 1;
        if (n.own && ty(n.own).dep) return 1;
        if (n.list) for (u32 i = 0; i < ln(n.list); i++) if (li(n.list, i) && ty(li(n.list, i)).dep) return 1;
        return 0;
    }
    NI u32 mklist(const u32* a, u32 n) const {
        u64 h = mix(77, n); for (u32 i = 0; i < n; i++) h = mix(h, a[i]);
        return intern(D->lists, h,
            [&](u32 v) { if (ln(v) != n) return false; for (u32 i = 0; i < n; i++) if (li(v, i) != a[i]) return false; return true; },
            [&]() -> u32 { u32 id = a_add(D->cnt + C_LIST, n + 1); if (id + n + 1 >= D->cap_list) { full(C_LIST); return 1; } D->list[id] = n; for (u32 i = 0; i < n; i++) D->list[id + 1 + i] = a[i]; return id; });
    }
    // Results shared by all threads. Two threads may work out the same one at the same time; they get the same answer.
    NI const Memo* recall(i32 ent, u32 cls, u32 args) const {
        const u64 h = mix(mix(mix(9, (u32)ent), cls), args);
        for (u32 s = slot(h) & D->mask;; s = (s + 1) & D->mask) {
            const u32 v = a_load(D->memos + s); if (!v || v == BUSY) return nullptr; a_fence();
            const Memo& o = D->memo[v]; if (o.ent == ent && o.cls == cls && o.args == args) return &o;
        }
    }
    NI void remember(const Memo& x) const {
        if (a_load(D->cnt + C_MEMO) > D->mask / 2) return; // nearly full: working it out again is slower, not wrong
        intern(D->memos, mix(mix(mix(9, (u32)x.ent), x.cls), x.args),
            [&](u32 v) { const Memo& o = D->memo[v]; return o.ent == x.ent && o.cls == x.cls && o.args == x.args; },
            [&]() -> u32 { const u32 id = a_add(D->cnt + C_MEMO, 1); D->memo[id] = x; return id; });
    }
    NI u32 mkinst(i32 ent, u32 cls, u32 args) const {
        return intern(D->insts, mix(mix(mix(5, (u32)ent), cls), args),
            [&](u32 v) { const Inst& o = D->inst[v]; return o.ent == ent && o.cls == cls && o.args == args; },
            [&]() -> u32 { u32 id = a_add(D->cnt + C_INST, 1); if (id >= D->cap_inst) { full(C_INST); return 1; } Inst x{}; x.ent = ent; x.cls = cls; x.args = args; D->inst[id] = x; return id; });
    }
    // First entity called `h` declared directly in `scope`, or -1. Follow `next` for the others.
    NI i32 find(u64 scope, u64 h) const {
        for (u32 s = slot(mix(scope, h)) & D->mask;; s = (s + 1) & D->mask) {
            u32 v = a_load(D->names + s);
            if (!v) return -1;
            if (D->ent[v - 1].h == h && D->ent[v - 1].scope == scope) return (i32)v - 1;
        }
    }
    NI void link(u32 id) const {
        Ent& e = D->ent[id];
        for (u32 s = slot(mix(e.scope, e.h)) & D->mask;; s = (s + 1) & D->mask) {
            for (;;) {
                u32 v = a_load(D->names + s);
                if (v && !(D->ent[v - 1].h == e.h && D->ent[v - 1].scope == e.scope)) break;
                e.next = (i32)v - 1; a_fence();
                if (a_cas(D->names + s, v, id + 1) == v) return;
            }
        }
    }
};
#include "concepts.cuh"
static constexpr u64 GLOBAL = 1; // scope hash of the global namespace
