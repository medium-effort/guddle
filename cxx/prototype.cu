// Feasibility spike: lowers a C++ subset to C. Overload resolution, template deduction and
// template instantiation run on the GPU, one thread per function instance, in waves.
#include <cuda_runtime.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <string>
#include <vector>
#include <algorithm>
#include <chrono>
#include <thrust/device_ptr.h>
#include <thrust/copy.h>
#include <thrust/scan.h>
#include <thrust/iterator/counting_iterator.h>
#include <thrust/execution_policy.h>
typedef uint32_t u32; typedef uint64_t u64; typedef int32_t i32; typedef uint8_t u8; typedef long long i64;
#define HD __host__ __device__ inline
#define NI __host__ __device__ __noinline__
constexpr u64 H(const char* s){ u64 h=14695981039346656037ULL; while(*s){ h^=(u8)*s++; h*=1099511628211ULL; } return h; }
#define KW(n) static constexpr u64 h_##n=H(#n);
KW(const)KW(typename)KW(struct)KW(class)KW(static)KW(inline)KW(constexpr)KW(virtual)KW(explicit)KW(unsigned)KW(signed)KW(long)KW(short)
KW(int)KW(char)KW(bool)KW(double)KW(float)KW(void)KW(auto)KW(size_t)KW(template)KW(public)KW(private)KW(protected)KW(operator)KW(override)
KW(noexcept)KW(final)KW(default)KW(delete)KW(new)KW(this)KW(true)KW(false)KW(nullptr)KW(sizeof)KW(static_cast)KW(reinterpret_cast)KW(const_cast)
KW(if)KW(else)KW(while)KW(for)KW(do)KW(return)KW(break)KW(continue)KW(switch)KW(case)KW(main)KW(begin)KW(end)KW(malloc)KW(realloc)KW(calloc)KW(strlen)KW(sqrt)
static constexpr u64 h_opbase=H("operator"), h_dtor=H("~");
#define P1(a) ((u64)(a))
#define P2(a,b) ((u64)(a)|((u64)(b)<<8))
#define P3(a,b,c) (P2(a,b)|((u64)(c)<<16))
enum{T_EOF,T_ID,T_NUM,T_STR,T_CHR,T_P};
enum{K_NONE,K_VOID,K_BOOL,K_CHAR,K_UCHAR,K_SHORT,K_USHORT,K_INT,K_UINT,K_I64,K_U64,K_FLOAT,K_DOUBLE,K_NULL,K_AUTO,K_PTR,K_REF,K_CLASS,K_ARR,K_INTVAL};
static constexpr u32 BUSY=0xFFFFFFFFu;
struct Tok{ u64 h; u32 off,len,match; u8 k,adj; uint16_t dep; };
struct Type{ u32 k,a,n; u32 args[4]; };
struct Par{ u32 ts,te,name; };
struct Fld{ u64 h; u32 ts,name,init,arr; };
struct Fn{ u64 h; u64 tp[4]; u32 ntp,name,ret,par0,npar,init,body; i32 cls,next; u8 kind,virt,pure; }; // kind 0 fn, 1 ctor, 2 dtor
struct Cls{ u64 h; u64 tp[4]; u32 ntp,name,base,f0,nf,m0,nm; };
struct Glob{ u64 h; u32 ts,name,init; };
struct Inst{ i32 fn; u32 cls; u32 args[4]; u32 ret,status,errtok; const char* msg; u32 body_n,proto_n; }; // status 0 new, 1 done, 2 retry, 3 error
struct Txt{ u32 a,b,depth,err; };
enum{C_TY,C_INST,C_CLS,C_FN,C_PAR,C_FLD,C_GLOB,C_ERR,C_N};
struct Env{
  const char* src; u32 nsrc; Tok* tk; u32 ntok,captok; Type* ty; u32* th; Inst* in; u32* ih; Cls* cl; Fn* fn; Par* par; Fld* fl; Glob* gl; u32* ch; i32* fh; u32* c;
  u32 capty,capin,capcl,capfn,cappar,capfl,capgl,hm; char* out; u32 ocap; char* cout; u32 ccap; Txt* ct;
};
HD u32 a_add(u32* p,u32 v){
#ifdef __CUDA_ARCH__
  return atomicAdd(p,v);
#else
  u32 o=*p; *p+=v; return o;
#endif
}
HD u32 a_cas(u32* p,u32 c,u32 v){
#ifdef __CUDA_ARCH__
  return atomicCAS(p,c,v);
#else
  u32 o=*p; if(o==c)*p=v; return o;
#endif
}
HD i32 a_xch(i32* p,i32 v){
#ifdef __CUDA_ARCH__
  return atomicExch(p,v);
#else
  i32 o=*p; *p=v; return o;
#endif
}
HD void fence(){
#ifdef __CUDA_ARCH__
  __threadfence();
#endif
}
HD u32 vl(const u32* p){ return *(const volatile u32*)p; }
struct Out{ char* p; u32 n,cap; bool ovf;
  HD void c(char x){ if(n<cap)p[n++]=x; else ovf=true; }
  NI void s(const char* q){ while(*q)c(*q++); }
  NI void s(const char* q,u32 l){ for(u32 i=0;i<l;i++)c(q[i]); }
  NI void u(u64 v){ char b[24]; int k=0; do{b[k++]='0'+(char)(v%10);v/=10;}while(v); while(k)c(b[--k]); }
  NI void ins(u32 at,const char* q,u32 l){ if(n+l>cap){ovf=true;return;} for(u32 i=n;i>at;i--)p[i-1+l]=p[i-1]; for(u32 i=0;i<l;i++)p[at+i]=q[i]; n+=l; }
  NI void ins(u32 at,const char* q){ u32 l=0; while(q[l])l++; ins(at,q,l); }
};
struct Subst{ i32 fn; u32* a; u32 cls; };
struct Val{ u32 t; bool lv; };
struct Arg{ u32 pos,end; Val v; };
struct Pick{ i32 fn; u32 cls; u32 args[4]; u32 pt[8]; };
struct Loc{ u64 h; u32 name,t; u8 scope,dt; };
HD u64 mix(u64 h,u64 v){ h^=v+0x9E3779B97F4A7C15ULL+(h<<6)+(h>>2); return h*1099511628211ULL; }
HD bool ident_c(char c){ return (c>='a'&&c<='z')||(c>='A'&&c<='Z')||c=='_'||(c>='0'&&c<='9'); }

struct Base{ Env* E;
  HD const Tok& tk(u32 i)const{ return E->tk[i]; }
  HD bool isp(u32 i,u64 c)const{ return E->tk[i].k==T_P&&E->tk[i].h==c; }
  HD bool isk(u32 i,u64 h)const{ return E->tk[i].k==T_ID&&E->tk[i].h==h; }
  HD const Type& ty(u32 t)const{ return E->ty[t]; }
  HD bool cls(u32 t)const{ return E->ty[t].k==K_CLASS; }
  NI u32 mk(const Type& n){
    u64 h=mix(mix(mix(7,n.k),n.a),n.n); for(int i=0;i<4;i++)h=mix(h,n.args[i]);
    for(u32 s=(u32)(h>>20)&E->hm;;s=(s+1)&E->hm){
      u32 v=vl(E->th+s);
      if(!v){ v=a_cas(E->th+s,0,BUSY);
        if(!v){ u32 id=a_add(E->c+C_TY,1); if(id>=E->capty){ a_add(E->c+C_ERR,1); id=1; } else E->ty[id]=n; fence(); *(volatile u32*)(E->th+s)=id; return id; } }
      while(v==BUSY)v=vl(E->th+s);
      const Type& o=E->ty[v]; if(o.k==n.k&&o.a==n.a&&o.n==n.n&&o.args[0]==n.args[0]&&o.args[1]==n.args[1]&&o.args[2]==n.args[2]&&o.args[3]==n.args[3])return v;
    } }
  HD u32 mk(u32 k,u32 a,u32 n=0){ Type t{}; t.k=k;t.a=a;t.n=n; return mk(t); }
  NI u32 inst(i32 fn,u32 cl,const u32* a){
    u64 h=mix(mix(3,(u32)fn),cl); for(int i=0;i<4;i++)h=mix(h,a?a[i]:0);
    for(u32 s=(u32)(h>>20)&E->hm;;s=(s+1)&E->hm){
      u32 v=vl(E->ih+s);
      if(!v){ v=a_cas(E->ih+s,0,BUSY);
        if(!v){ u32 id=a_add(E->c+C_INST,1); if(id>=E->capin){ a_add(E->c+C_ERR,1); id=1; } else { Inst x{}; x.fn=fn;x.cls=cl; for(int i=0;i<4;i++)x.args[i]=a?a[i]:0; E->in[id]=x; } fence(); *(volatile u32*)(E->ih+s)=id; return id; } }
      while(v==BUSY)v=vl(E->ih+s);
      const Inst& o=E->in[v]; bool eq=o.fn==fn&&o.cls==cl; for(int i=0;i<4&&eq;i++)eq=o.args[i]==(a?a[i]:0); if(eq)return v;
    } }
  NI i32 find_class(u64 h)const{ for(u32 s=(u32)h&E->hm;;s=(s+1)&E->hm){ u32 v=E->ch[s]; if(!v)return -1; if(E->cl[v-1].h==h)return (i32)v-1; } }
  HD i32 fn_head(u64 h)const{ return E->fh[(u32)h&E->hm]; }
  NI u32 tparam(const Subst& s,u64 h,bool& is)const{ is=false;
    if(s.fn>=0){ const Fn& f=E->fn[s.fn]; for(u32 i=0;i<f.ntp;i++)if(f.tp[i]==h){is=true;return s.a[i];} }
    if(s.cls){ const Cls& c=E->cl[ty(s.cls).a]; for(u32 i=0;i<c.ntp;i++)if(c.tp[i]==h){is=true;return ty(s.cls).args[i];} } return 0; }
  // ---- integer constant expressions (template arguments, if constexpr, array sizes)
  NI bool ceval(u32& p,const Subst& s,i64& v,int mp,bool noGt){
    if(isp(p,'(')){ p++; if(!ceval(p,s,v,0,false)||!isp(p,')'))return false; p++; }
    else if(isp(p,'-')){ p++; if(!ceval(p,s,v,20,noGt))return false; v=-v; }
    else if(isp(p,'!')){ p++; if(!ceval(p,s,v,20,noGt))return false; v=!v; }
    else if(tk(p).k==T_NUM){ v=0; for(u32 i=0;i<tk(p).len;i++){ char c=E->src[tk(p).off+i]; if(c<'0'||c>'9')break; v=v*10+(c-'0'); } p++; }
    else if(isk(p,h_true)){v=1;p++;} else if(isk(p,h_false)){v=0;p++;}
    else if(tk(p).k==T_ID){ bool is; u32 t=tparam(s,tk(p).h,is); if(!is||!t||ty(t).k!=K_INTVAL)return false; v=(i32)ty(t).n; p++; }
    else return false;
    for(;;){ if(tk(p).k!=T_P)return true; u64 o=tk(p).h; int pr=0;
      if(o=='*'||o=='/'||o=='%')pr=9; else if(o=='+'||o=='-')pr=8; else if(o=='<'||o==P2('<','=')||o==P2('>','=')||(o=='>'&&!noGt))pr=6; else if(o==P2('=','=')||o==P2('!','='))pr=5; else if(o==P2('&','&'))pr=3; else if(o==P2('|','|'))pr=2;
      if(!pr||pr<=mp)return true; p++; i64 r; if(!ceval(p,s,r,pr,noGt))return false;
      switch(o){ case '*':v*=r;break; case '/':if(!r)return false;v/=r;break; case '%':if(!r)return false;v%=r;break; case '+':v+=r;break; case '-':v-=r;break; case '<':v=v<r;break; case '>':v=v>r;break;
        case P2('<','='):v=v<=r;break; case P2('>','='):v=v>=r;break; case P2('=','='):v=v==r;break; case P2('!','='):v=v!=r;break; case P2('&','&'):v=v&&r;break; default:v=v||r; } } }
  NI bool targs(u32& q,const Subst& s,u32* a,int& n){ q++; n=0; while(!isp(q,'>')){ u32 x=ptype(q,s); if(!x){ i64 v; if(!ceval(q,s,v,0,true))return false; x=mk(K_INTVAL,0,(u32)v); } if(n>=4)return false; a[n++]=x; if(isp(q,','))q++; else if(!isp(q,'>'))return false; } q++; return true; }
  NI u32 ptype(u32& p,const Subst& s){
    bool cst=false; u32 q=p,t=0,b=0; int lg=0; bool un=false,sh=false,any=false;
    for(;;q++){ if(tk(q).k!=T_ID)return 0; u64 h=tk(q).h; if(h==h_const)cst=true; else if(!(h==h_typename||h==h_struct||h==h_class||h==h_static||h==h_inline||h==h_constexpr||h==h_virtual||h==h_explicit))break; }
    for(;tk(q).k==T_ID;q++){ u64 h=tk(q).h; if(h==h_unsigned)un=any=true; else if(h==h_signed)any=true; else if(h==h_long){lg++;any=true;} else if(h==h_short)sh=any=true; else if(h==h_int)any=true;
      else if(h==h_char)b=K_CHAR; else if(h==h_bool)b=K_BOOL; else if(h==h_double)b=K_DOUBLE; else if(h==h_float)b=K_FLOAT; else if(h==h_void)b=K_VOID; else if(h==h_auto)b=K_AUTO; else if(h==h_size_t)b=K_U64; else if(h==h_const)cst=true; else break; }
    if(b)t=(b==K_CHAR&&un)?K_UCHAR:b; else if(any)t=sh?(un?K_USHORT:K_SHORT):lg>1?(un?K_U64:K_I64):(un?K_UINT:K_INT);
    else { bool is; t=tparam(s,tk(q).h,is);
      if(is){ if(!t||ty(t).k==K_INTVAL)return 0; q++; }
      else { i32 c=find_class(tk(q).h); if(c<0)return 0; q++; const Cls& C=E->cl[c]; u32 a[4]={0,0,0,0}; int n=0;
        if(C.ntp){ if(isp(q,'<')){ if(!targs(q,s,a,n)||n!=(int)C.ntp)return 0; } else if(s.cls&&ty(s.cls).a==(u32)c)t=s.cls; else return 0; }
        if(!t){ Type x{}; x.k=K_CLASS;x.a=c; for(int i=0;i<4;i++)x.args[i]=a[i]; t=mk(x); } } }
    for(;;q++){ if(isk(q,h_const))cst=true; else if(isp(q,'*')){ t=mk(K_PTR,t); cst=false; } else if(isp(q,'&')){ if(ty(t).k!=K_REF)t=mk(K_REF,t,cst?1:0); } else if(isp(q,P2('&','&'))){ if(ty(t).k!=K_REF)t=mk(K_REF,t,2); } else break; }
    p=q; return t; }
  // ---- class queries
  HD const Cls& cd(u32 t)const{ return E->cl[ty(t).a]; }
  NI u32 base_of(u32 t){ const Cls& c=cd(t); if(!c.base)return 0; u32 p=c.base; Subst s{-1,nullptr,t}; return ptype(p,s); }
  NI u32 ftype(u32 t,u32 f){ Subst s{-1,nullptr,t}; const Fld& F=E->fl[f]; u32 p=F.ts; u32 r=ptype(p,s); if(r&&F.arr){ u32 q=F.arr; i64 n; if(!ceval(q,s,n,0,false))return 0; r=mk(K_ARR,r,(u32)n); } return r; }
  NI bool poly(u32 t){ for(;t;t=base_of(t)){ const Cls& c=cd(t); for(u32 i=0;i<c.nm;i++)if(E->fn[c.m0+i].virt)return true; } return false; }
  NI bool needs(u32 t,int kind){ // kind 1: a constructor must run, 2: a destructor must run
    if(!t)return false; if(ty(t).k==K_ARR)return needs(ty(t).a,kind); if(!cls(t))return false;
    if(kind==1&&poly(t))return true; const Cls& c=cd(t); for(u32 i=0;i<c.nm;i++)if(E->fn[c.m0+i].kind==kind)return true;
    if(c.base&&needs(base_of(t),kind))return true;
    for(u32 i=0;i<c.nf;i++){ if(kind==1&&E->fl[c.f0+i].init)return true; if(needs(ftype(t,c.f0+i),kind))return true; } return false; }
  NI bool derived(u32 d,u32 b){ if(!cls(d)||!cls(b))return false; for(d=base_of(d);d;d=base_of(d))if(d==b)return true; return false; }
  NI int vtab(u32 t,i32* s,u32* own){ if(!t)return 0; int n=vtab(base_of(t),s,own); const Cls& c=cd(t);
    for(u32 i=0;i<c.nm;i++){ i32 fi=c.m0+i; const Fn& f=E->fn[fi]; if(f.kind==1)continue; int j=0; for(;j<n;j++){ const Fn& g=E->fn[s[j]]; if(g.h==f.h&&g.npar==f.npar)break; } if(j<n||f.virt){ if(j>=16)return n; s[j]=fi; own[j]=t; if(j==n)n++; } } return n; }
  HD bool arith(u32 t)const{ u32 k=ty(t).k; return k>=K_BOOL&&k<=K_DOUBLE; }
  NI void pty(Out& o,u32 t){ switch(ty(t).k){ case K_VOID:o.s("void");break; case K_BOOL:o.s("_Bool");break; case K_CHAR:o.s("char");break; case K_UCHAR:o.s("unsigned char");break; case K_SHORT:o.s("short");break; case K_USHORT:o.s("unsigned short");break;
      case K_INT:o.s("int");break; case K_UINT:o.s("unsigned");break; case K_I64:o.s("long long");break; case K_U64:o.s("unsigned long long");break; case K_FLOAT:o.s("float");break; case K_DOUBLE:o.s("double");break; case K_NULL:o.s("void*");break;
      case K_PTR: case K_REF: pty(o,ty(t).a);o.c('*');break; case K_CLASS:o.s("struct C");o.u(t);break; default:o.s("BADTYPE"); } }
  HD void name(Out& o,u32 t)const{ o.s(E->src+tk(t).off,tk(t).len); }
};

struct Cx:Base{ Out o; u32 p; Subst S; u32 ret; Loc loc[40]; int nl; int scope,brk,cont; u32 tmp; bool retry; const char* msg; u32 et;
  HD bool bad()const{ return msg||retry; }
  HD void err(const char* m){ if(!msg&&!retry){ msg=m; et=p; } }
  HD void want(u64 c){ if(isp(p,c))p++; else err("syntax not supported"); }
  NI void iname(Out& q,u32 id){ const Inst& i=E->in[id]; if(i.fn>=0){ const Fn& f=E->fn[i.fn]; if(f.cls<0&&(f.h==h_main||!f.body)){ name(q,f.name); return; } } q.c('f'); q.u(id); }
  // ---- conversions
  NI int rank(Val v,u32 to){ const Type& T=ty(to); u32 f=v.t; if(ty(f).k==K_VOID)return -1;
    if(T.k==K_REF){ if(f==T.a){ if(v.lv)return T.n==2?-1:T.n; return T.n==0?-1:T.n==2?0:1; } if(derived(f,T.a)&&(v.lv?T.n!=2:T.n!=0))return 3; if(T.n&&arith(f)&&arith(T.a))return 3; return -1; }
    if(f==to)return 0;
    if(arith(f)&&arith(to)){ u32 a=ty(f).k,b=T.k; if(b==K_INT&&a<K_INT)return 1; if(a==K_FLOAT&&b==K_DOUBLE)return 1; return 2; }
    if(T.k==K_PTR){ const Type& F=ty(f); if(F.k==K_NULL)return 1; if(F.k==K_ARR&&F.a==T.a)return 0; if(F.k==K_PTR){ if(ty(T.a).k==K_VOID)return 2; if(derived(F.a,T.a))return 2; } }
    if(T.k==K_BOOL&&ty(f).k==K_PTR)return 3;
    return -1; }
  NI void conv(u32 a,u32 e,Val v,u32 to){ const Type& T=ty(to); if(rank(v,to)<0){ err("no conversion between these types"); return; } char b[64]; Out q{b,0,64,false};
    if(T.k==K_REF){ if(v.lv&&(v.t==T.a||cls(T.a))){ if(v.t!=T.a&&poly(v.t)!=poly(T.a)){ err("base class at another offset"); return; } o.ins(e,"))"); q.s("(("); pty(q,to); q.s(")&("); }
      else { if(needs(v.t,2)){ err("temporary with a destructor"); return; } if(v.t!=T.a&&cls(v.t)){ err("temporary bound to a base class"); return; } o.ins(e,"}"); q.c('('); pty(q,T.a); q.s("[1]){"); } o.ins(a,b,q.n); return; }
    if(T.k==K_PTR&&ty(v.t).k==K_PTR&&v.t!=to){ if(cls(T.a)&&poly(ty(v.t).a)!=poly(T.a)){ err("base class at another offset"); return; } o.ins(e,"))"); q.s("(("); pty(q,to); q.s(")("); o.ins(a,b,q.n); return; }
    if(T.k==K_CLASS&&v.lv&&needs(to,2))err("copy of a class with a destructor"); }
  // ---- template argument deduction and overload resolution
  NI bool deduce(u32 a,u32 e,u32 at,const Subst& s){ while(e>a&&(isk(e-1,h_const)||isp(e-1,'&')||isp(e-1,P2('&','&'))))e--; const Type A=ty(at);
    if(e>a&&isp(e-1,'*')){ if(A.k!=K_PTR&&A.k!=K_ARR)return true; return deduce(a,e-1,A.a,s); }
    while(a<e&&(isk(a,h_const)||isk(a,h_typename)))a++; if(a>=e)return true; const Fn& f=E->fn[s.fn];
    if(e-a==1){ for(u32 i=0;i<f.ntp;i++)if(f.tp[i]==tk(a).h){ if(s.a[i]&&s.a[i]!=at)return false; s.a[i]=at; return true; } return true; }
    if(tk(a).k==T_ID&&isp(a+1,'<')){ i32 c=find_class(tk(a).h); if(c<0)return true; while(at&&cls(at)&&ty(at).a!=(u32)c)at=base_of(at); if(!at||!cls(at))return false; const Type B=ty(at);
      u32 q=a+2; for(int j=0;j<4&&q<e;j++){ u32 st=q; int d=0; for(;q<e;q++){ if(isp(q,'<'))d++; else if(isp(q,'>')){ if(!d)break; d--; } else if(isp(q,',')&&!d)break; } if(!deduce(st,q,B.args[j],s))return false; if(isp(q,'>'))break; q++; } }
    return true; }
  NI int cand(i32 fi,u32 cl,const u32* ex,int nex,const Arg* a,int na,Pick& k){ const Fn& f=E->fn[fi]; if((int)f.npar!=na||nex>(int)f.ntp)return -1; k.fn=fi; k.cls=cl; for(int i=0;i<4;i++)k.args[i]=i<nex?ex[i]:0;
    Subst s{fi,k.args,cl}; if(f.ntp){ for(int i=0;i<na;i++){ const Par& P=E->par[f.par0+i]; if(!deduce(P.ts,P.te,a[i].v.t,s))return -1; } for(u32 i=0;i<f.ntp;i++)if(!k.args[i])return -1; }
    int cost=(f.ntp?2:0)+(f.body?0:1); for(int i=0;i<na;i++){ u32 q=E->par[f.par0+i].ts; u32 t=ptype(q,s); if(!t)return -1; int r=rank(a[i].v,t); if(r<0)return -1; cost+=r*4; k.pt[i]=t; } return cost; }
  NI bool pick(u64 h,u32 cl,int kind,const u32* ex,int nex,const Arg* a,int na,Pick& best){ int bc=1<<30; bool amb=false; Pick k;
    if(cl){ for(;cl;cl=base_of(cl)){ const Cls& c=cd(cl); bool seen=false; for(u32 i=0;i<c.nm;i++){ const Fn& f=E->fn[c.m0+i]; if(f.kind!=kind||(kind==0&&f.h!=h))continue; seen=true; int r=cand(c.m0+i,cl,ex,nex,a,na,k); if(r>=0){ if(r<bc){bc=r;best=k;amb=false;} else if(r==bc)amb=true; } } if(seen||kind)break; } }
    else for(i32 i=fn_head(h);i>=0;i=E->fn[i].next){ if(E->fn[i].h!=h)continue; int r=cand(i,0,ex,nex,a,na,k); if(r>=0){ if(r<bc){bc=r;best=k;amb=false;} else if(r==bc)amb=true; } }
    if(amb)err("ambiguous call"); return bc<(1<<30); }
  // Text so far: [object][arg,arg...]. Turns it into a call.
  NI Val call(Pick& k,u32 pos0,bool obj,Val ov,u32 oe,bool ptr,const Arg* a,int na){ const Fn& f=E->fn[k.fn]; Subst s{k.fn,k.args,k.cls}; u32 rt=K_VOID; char b[400]; Out q{b,0,400,false};
    i32 sl[16]; u32 ow[16]; int slot=-1; if(obj&&f.kind!=1&&poly(k.cls)){ int n=vtab(k.cls,sl,ow); for(int i=0;i<n;i++)if(E->fn[sl[i]].h==f.h&&E->fn[sl[i]].npar==f.npar)slot=i; }
    u32 id=0; if(slot<0)id=inst(k.fn,k.cls,k.args);
    if(f.kind==0){ u32 r=f.ret; rt=ptype(r,s); if(!rt){ err("return type not supported"); return {K_VOID,false}; } if(rt==K_AUTO){ rt=id?vl(&E->in[id].ret):0; if(!rt){ retry=true; return {K_VOID,false}; } } }
    o.c(')'); for(int i=na-1;i>=0;i--){ conv(a[i].pos,a[i].end,a[i].v,k.pt[i]); if(bad())return {K_VOID,false}; }
    u32 t=tmp++; bool ref=ty(rt).k==K_REF;
    if(obj){ bool mat=!ptr&&!ov.lv; if(mat&&needs(ov.t,2)){ err("temporary with a destructor"); return {K_VOID,false}; }
      if(slot>=0){ q.s("; (("); pty(q,rt); q.s("(*)(struct C"); q.u(k.cls); q.c('*'); for(int i=0;i<na;i++){ q.c(','); pty(q,k.pt[i]); } q.s("))(*(void***)_o"); q.u(t); q.s(")["); q.u(slot); q.s("])(_o"); q.u(t); if(na)q.c(','); o.ins(oe,b,q.n); q.n=0; }
      else if(na)o.ins(oe,",");
      o.ins(oe,mat?"}":")");
      if(slot>=0){ q.s(ref?"(*({struct C":"({struct C"); q.u(k.cls); q.s("* _o"); q.u(t); q.s("=(struct C"); q.u(k.cls); q.s("*)"); } else { if(ref)q.s("(*"); iname(q,id); q.s("((struct C"); q.u(k.cls); q.s("*)"); }
      if(mat){ q.s("(struct C"); q.u(ov.t); q.s("[1]){"); } else q.s(ptr?"(":"&("); o.ins(pos0,b,q.n); if(slot>=0)o.s(";})"); }
    else { if(ref)q.s("(*"); iname(q,id); q.c('('); o.ins(pos0,b,q.n); }
    if(ref){ o.c(')'); return {ty(rt).a,true}; } return {rt,false}; }
  NI int args(Arg* a,u64 close){ int n=0; while(!isp(p,close)&&!bad()){ if(n>=8){ err("more than 8 arguments"); break; } if(n){ want(','); o.c(','); } a[n].pos=o.n; a[n].v=expr(1); a[n].end=o.n; n++; } want(close); return n; }
  NI bool opcall(u64 op,u32 pos0,u32 oe,Val l,Arg* a,int na,Val& r){ Pick k; u64 h=mix(h_opbase,op); if(cls(l.t)&&pick(h,l.t,0,nullptr,0,a,na,k)){ r=call(k,pos0,true,l,oe,false,a,na); return true; } if(bad()||na>1)return bad();
    Arg b[2]; b[0]={pos0,oe,l}; if(na)b[1]=a[0]; if(!pick(h,0,0,nullptr,0,b,na+1,k))return false; if(na){ o.ins(oe,","); b[1].pos++; b[1].end++; } r=call(k,pos0,false,l,0,false,b,na+1); return true; }
  // Text at pos0 is a pointer to raw storage, followed by the arguments.
  NI void ctor(u32 t,u32 pos0,u32 oe,Arg* a,int na){ Pick k; if(pick(0,t,1,nullptr,0,a,na,k)){ call(k,pos0,true,{t,true},oe,true,a,na); o.s(";"); return; } if(bad())return;
    if(!na){ if(needs(t,1)){ const Cls& c=cd(t); for(u32 i=0;i<c.nm;i++)if(E->fn[c.m0+i].kind==1){ err("no default constructor"); return; } char b[32]; Out q{b,0,32,false}; q.c('f'); q.u(inst(-1,t,nullptr)); q.c('('); o.ins(pos0,b,q.n); o.s(");"); } else o.n=pos0; return; }
    if(na==1&&a[0].v.t==t){ if(a[0].v.lv&&needs(t,2)){ err("copy of a class with a destructor"); return; } o.ins(oe,")="); o.ins(pos0,"*("); o.s(";"); return; } err("no matching constructor"); }
  NI void dtor(Out& q,u32 t){ const Cls& c=cd(t); i32 f=-2; for(u32 i=0;i<c.nm;i++)if(E->fn[c.m0+i].kind==2)f=c.m0+i; q.c('f'); q.u(inst(f,t,nullptr)); }
  NI void dtors(int down,int skip=-1){ for(int i=nl-1;i>=0&&loc[i].scope>down;i--)if(loc[i].dt&&i!=skip){ dtor(o,loc[i].t); o.s("(&v_"); name(o,loc[i].name); o.s(");"); } }
  // ---- expressions
  NI u32 common(u32 a,u32 b){ if(!arith(a)||!arith(b))return arith(a)?b:a; u32 k=ty(a).k>ty(b).k?ty(a).k:ty(b).k; return k<K_INT?K_INT:k; }
  NI int prec(u64& op,int& len){ if(tk(p).k!=T_P)return 0; op=tk(p).h; len=1; if(op=='>'&&isp(p+1,'>')&&tk(p+1).adj){ op=P2('>','>'); len=2; return 10; }
    switch(op){ case '=':case P2('+','='):case P2('-','='):case P2('*','='):case P2('/','='):case P2('%','='):case P2('&','='):case P2('|','='):case P2('^','='):return 1; case '?':return 2; case P2('|','|'):return 3; case P2('&','&'):return 4; case '|':return 5; case '^':return 6; case '&':return 7;
      case P2('=','='):case P2('!','='):return 8; case '<':case '>':case P2('<','='):case P2('>','='):return 9; case P2('<','<'):return 10; case '+':case '-':return 11; case '*':case '/':case '%':return 12; } return 0; }
  NI Val expr(int mp){ u32 pos0=o.n; Val l=unary();
    while(!bad()){ u64 op=0; int len=0; int pr=prec(op,len); if(!pr||pr<mp)return l; p+=len;
      if(pr==2){ o.c('?'); Val a=expr(1); want(':'); o.c(':'); Val b=expr(1); o.ins(pos0,"("); o.c(')'); l={common(a.t,b.t),false}; continue; }
      u32 mid=o.n; Val r=expr(pr==1?1:pr+1); if(bad())break;
      if(cls(l.t)||cls(r.t)){ Arg a[1]={{mid,o.n,r}}; if(opcall(op,pos0,mid,l,a,1,l))continue; if(!(op=='='&&l.t==r.t&&!needs(l.t,2))){ err("no matching operator"); break; } }
      else if(op=='=')conv(mid,o.n,r,l.t);
      char b[6]; Out q{b,0,6,false}; q.c(' '); for(u64 x=op;x;x>>=8)q.c((char)x); q.c(' '); o.ins(mid,b,q.n); o.ins(pos0,"("); o.c(')');
      if(pr==1)l.lv=true; else if(pr==3||pr==4||pr==8||pr==9)l={K_BOOL,false}; else if(ty(l.t).k==K_PTR&&ty(r.t).k==K_PTR)l={K_I64,false}; else if(ty(l.t).k==K_ARR)l={mk(K_PTR,ty(l.t).a),false}; else l={common(l.t,pr==10?l.t:r.t),false}; }
    return l; }
  NI Val unary(){ if(bad())return {K_INT,false}; u32 pos0=o.n; if(tk(p).k==T_P){ u64 op=tk(p).h;
      if(op=='-'||op=='!'||op=='~'||op=='*'||op=='&'||op==P2('+','+')||op==P2('-','-')){ p++; Val v=unary(); if(bad())return v; if(cls(v.t)&&op!='&'){ Val r; if(!opcall(op,pos0,o.n,v,nullptr,0,r)){ err("no matching operator"); } return r; }
        char b[4]; Out q{b,0,4,false}; q.c('('); for(u64 x=op;x;x>>=8)q.c((char)x); o.ins(pos0,b,q.n); o.c(')');
        if(op=='*'){ if(ty(v.t).k!=K_PTR&&ty(v.t).k!=K_ARR)err("not a pointer"); return {ty(v.t).a,true}; } if(op=='&')return {mk(K_PTR,v.t),false}; if(op=='!')return {K_BOOL,false}; if(op=='-'||op=='~')return {common(v.t,K_INT),false}; return {v.t,true}; } }
    return postfix(); }
  NI bool field(u32 t,u64 h,int& d,u32& ft,u32& nm){ for(d=0;t;t=base_of(t),d++){ const Cls& c=cd(t); for(u32 i=0;i<c.nf;i++)if(E->fl[c.f0+i].h==h){ ft=ftype(t,c.f0+i); nm=E->fl[c.f0+i].name; return ft!=0; } } return false; }
  NI Val fld(u32 pos0,int d,u32 ft,u32 nm){ while(d--)o.s("base."); o.s("m_"); name(o,nm); if(ty(ft).k==K_REF){ o.ins(pos0,"(*"); o.c(')'); ft=ty(ft).a; } return {ft,true}; }
  NI Val temp(u32 t,u64 close){ u32 k=tmp++; o.s("({"); pty(o,t); o.s(" _t"); o.u(k); o.c(';'); u32 a0=o.n; o.s("&_t"); o.u(k); u32 oe=o.n; Arg a[8]; int n=args(a,close); if(!bad())ctor(t,a0,oe,a,n); o.s("_t"); o.u(k); o.s(";})"); return {t,false}; }
  NI Val primary(){ u32 pos0=o.n; const Tok& T=tk(p);
    if(T.k==T_NUM){ bool d=false,f=false,l=false; for(u32 i=0;i<T.len;i++){ char c=E->src[T.off+i]; if(c=='.')d=true; if(c=='f'&&d)f=true; if(c=='L'||c=='l')l=true; } name(o,p); p++; return {(u32)(f?K_FLOAT:d?K_DOUBLE:l?K_I64:K_INT),false}; }
    if(T.k==T_STR){ while(tk(p).k==T_STR){ name(o,p); p++; } return {mk(K_PTR,K_CHAR),false}; }
    if(T.k==T_CHR){ o.s("((char)"); name(o,p); o.c(')'); p++; return {K_CHAR,false}; }
    if(isp(p,'(')){ u32 q=p+1; u32 t=ptype(q,S); if(t&&isp(q,')')){ p=q+1; o.s("(("); pty(o,t); o.c(')'); unary(); o.c(')'); return {t,false}; } p++; o.c('('); Val v=expr(1); want(')'); o.c(')'); return v; }
    if(T.k!=T_ID){ err("expression not supported"); return {K_INT,false}; }
    u64 h=T.h; if(h==h_true||h==h_false){ o.c(h==h_true?'1':'0'); p++; return {K_BOOL,false}; } if(h==h_nullptr){ o.s("((void*)0)"); p++; return {K_NULL,false}; }
    if(h==h_this){ o.s("self"); p++; return {mk(K_PTR,S.cls),false}; }
    if(h==h_sizeof){ p++; want('('); u32 t=ptype(p,S); if(!t){ err("sizeof expression"); return {K_U64,false}; } want(')'); o.s("sizeof("); pty(o,t); o.c(')'); return {K_U64,false}; }
    if(h==h_static_cast||h==h_reinterpret_cast||h==h_const_cast){ p++; want('<'); u32 t=ptype(p,S); want('>'); want('('); if(!t||cls(t)||ty(t).k==K_REF){ err("cast not supported"); return {K_INT,false}; } o.s("(("); pty(o,t); o.s(")("); expr(1); want(')'); o.s("))"); return {t,false}; }
    if(h==h_new){ p++; u32 t=ptype(p,S); if(!t){ err("new not supported"); return {K_INT,false}; } u32 pt=mk(K_PTR,t); if(isp(p,'[')){ if(needs(t,1)||needs(t,2)){ err("array new of a class"); return {K_INT,false}; } p++; o.s("(("); pty(o,pt); o.s(")malloc("); expr(1); want(']'); o.s("*sizeof("); pty(o,t); o.s(")))"); return {pt,false}; }
      u32 k=tmp++; o.s("({"); pty(o,pt); o.s(" _n"); o.u(k); o.s("=malloc(sizeof("); pty(o,t); o.s("));"); u32 a0=o.n; if(cls(t)){ o.s("_n"); o.u(k); u32 oe=o.n; Arg a[8]; int n=0; if(isp(p,'(')){ p++; n=args(a,')'); } if(!bad())ctor(t,a0,oe,a,n); } else if(isp(p,'(')){ p++; o.s("*_n"); o.u(k); o.c('='); expr(1); want(')'); o.c(';'); } o.s("_n"); o.u(k); o.s(";})"); return {pt,false}; }
    for(int i=nl-1;i>=0;i--)if(loc[i].h==h){ p++; bool r=ty(loc[i].t).k==K_REF; if(r)o.s("(*"); o.s("v_"); name(o,loc[i].name); if(r)o.c(')'); return {r?ty(loc[i].t).a:loc[i].t,true}; }
    { bool is; u32 t=tparam(S,h,is); if(is&&t&&ty(t).k==K_INTVAL){ p++; i32 v=(i32)ty(t).n; if(v<0){ o.s("(-"); o.u((u64)-(i64)v); o.c(')'); } else o.u(v); return {K_INT,false}; } }
    if(S.cls){ int d; u32 ft,nm; if(field(S.cls,h,d,ft,nm)){ p++; o.s("self->"); return fld(pos0,d,ft,nm); } }
    { u32 q=p; u32 t=ptype(q,S); if(t&&(isp(q,'(')||isp(q,'{'))){ bool br=isp(q,'{'); p=q+1; if(cls(t))return temp(t,br?(u64)'}':(u64)')'); o.s("(("); pty(o,t); o.s(")("); if(isp(p,')')||isp(p,'}'))o.c('0'); else expr(1); want(br?(u64)'}':(u64)')'); o.s("))"); return {t,false}; } }
    u32 nm=p; p++; u32 ex[4]={0,0,0,0}; int nex=0; if(isp(p,'<')){ bool tpl=false; for(i32 i=fn_head(h);i>=0;i=E->fn[i].next)if(E->fn[i].h==h&&E->fn[i].ntp)tpl=true; if(tpl&&!targs(p,S,ex,nex)){ err("template argument not supported"); return {K_INT,false}; } }
    if(isp(p,'(')){ bool mem=false; if(S.cls)for(u32 t=S.cls;t&&!mem;t=base_of(t)){ const Cls& c=cd(t); for(u32 i=0;i<c.nm;i++)if(E->fn[c.m0+i].kind==0&&E->fn[c.m0+i].h==h)mem=true; }
      p++; if(mem)o.s("self"); u32 oe=o.n; Arg a[8]; int n=args(a,')'); if(bad())return {K_INT,false}; Pick k; if(pick(h,mem?S.cls:0,0,ex,nex,a,n,k))return call(k,pos0,mem,{S.cls,true},oe,true,a,n); if(bad())return {K_INT,false};
      bool known=mem; for(i32 i=fn_head(h);i>=0;i=E->fn[i].next)if(E->fn[i].h==h)known=true; if(known){ p=nm; err("no matching function"); return {K_INT,false}; }
      for(int i=0;i<n;i++)if(cls(a[i].v.t)){ err("class passed to a C function"); return {K_INT,false}; } char b[64]; Out q{b,0,64,false}; name(q,nm); q.c('('); o.ins(pos0,b,q.n); o.c(')'); return {(u32)(h==h_malloc||h==h_realloc||h==h_calloc?mk(K_PTR,K_VOID):h==h_strlen?K_U64:h==h_sqrt?K_DOUBLE:K_INT),false}; }
    for(u32 i=0;i<E->c[C_GLOB];i++)if(E->gl[i].h==h){ u32 q=E->gl[i].ts; Subst e{-1,nullptr,0}; o.s("g_"); name(o,nm); return {ptype(q,e),true}; }
    p=nm; err("this name is not declared"); return {K_INT,false}; }
  NI Val postfix(){ u32 pos0=o.n; Val v=primary();
    while(!bad()&&tk(p).k==T_P){ u64 op=tk(p).h;
      if(op=='.'||op==P2('-','>')){ bool ar=op!='.'; if(ar&&cls(v.t)){ Val r; if(!opcall(op,pos0,o.n,v,nullptr,0,r)){ err("no operator->"); return v; } v=r; if(bad())return v; } p++; u32 m=p++; u32 c=ar?(ty(v.t).k==K_PTR?ty(v.t).a:0):v.t; if(!c||!cls(c)){ err("member of something that is not a class"); return v; }
        if(isp(p,'(')){ p++; u32 oe=o.n; Arg a[8]; int n=args(a,')'); if(bad())return v; Pick k; if(!pick(tk(m).h,c,0,nullptr,0,a,n,k)){ p=m; err("no matching member function"); return v; } v=call(k,pos0,true,{c,v.lv},oe,ar,a,n); }
        else { int d; u32 ft,nm; if(!field(c,tk(m).h,d,ft,nm)){ p=m; err("no such member"); return v; } o.s(ar?"->":"."); v=fld(pos0,d,ft,nm); } }
      else if(op=='['||(op=='('&&cls(v.t))){ p++; if(cls(v.t)){ u32 oe=o.n; Arg a[8]; int n=args(a,op=='['?(u64)']':(u64)')'); if(bad())return v; Val r; if(!opcall(op,pos0,oe,v,a,n,r)){ err("no matching operator"); return v; } v=r; } else { o.c('['); expr(1); want(']'); o.c(']'); v={ty(v.t).a,true}; } }
      else if(op==P2('+','+')||op==P2('-','-')){ p++; o.ins(pos0,"("); o.c((char)op); o.c((char)op); o.c(')'); v.lv=false; } else break; }
    return v; }
  // ---- statements
  HD void add(u32 nm,u32 t){ if(nl>=40){ err("too many locals"); return; } loc[nl++]={tk(nm).h,nm,t,(u8)scope,(u8)needs(t,2)}; }
  NI void open(){ scope++; if(scope>200)err("nested too deep"); o.c('{'); }
  NI void close(){ dtors(scope-1); while(nl&&loc[nl-1].scope>=scope)nl--; scope--; o.c('}'); }
  NI void decl(u32 t){ for(;;){ u32 nm=p; if(tk(p).k!=T_ID){ err("declaration not supported"); return; } p++; u32 a0=o.n; char b[96]; Out q{b,0,96,false}; const Type T=ty(t);
      if(t==K_AUTO||(T.k==K_REF&&T.a==K_AUTO)){ want('='); Val v=expr(1); if(bad())return; u32 r=ty(v.t).k==K_ARR?mk(K_PTR,ty(v.t).a):v.t; if(T.k==K_REF)r=mk(K_REF,v.t,T.n); conv(a0,o.n,v,r); pty(q,r); q.s(" v_"); name(q,nm); q.c('='); o.ins(a0,b,q.n); o.c(';'); add(nm,r); }
      else if(isp(p,'[')){ p++; i64 n; if(!ceval(p,S,n,0,false)||needs(t,1)||needs(t,2)){ err("array not supported"); return; } want(']'); pty(o,t); o.s(" v_"); name(o,nm); o.c('['); o.u(n); o.c(']'); if(isp(p,'=')){ p++; want('{'); o.s("={"); Arg a[8]; while(!isp(p,'}')&&!bad()){ expr(1); if(isp(p,',')){ p++; o.c(','); } } want('}'); o.c('}'); (void)a; } o.c(';'); add(nm,mk(K_ARR,t,(u32)n)); }
      else if(T.k==K_CLASS){ bool agg=!needs(t,1); if((isp(p,'{')||(isp(p,'=')&&isp(p+1,'{')))&&agg){ p+=isp(p,'=')?2:1; pty(o,t); o.s(" v_"); name(o,nm); o.s("={"); if(isp(p,'}'))o.c('0'); Arg a[8]; args(a,'}'); o.s("};"); }
        else { pty(o,t); o.s(" v_"); name(o,nm); o.c(';'); u32 a1=o.n; o.s("&v_"); name(o,nm); u32 oe=o.n; Arg a[8]; int n=0; if(isp(p,'(')||isp(p,'{')){ u64 cl=isp(p,'(')?')':'}'; p++; n=args(a,cl); } else if(isp(p,'=')){ p++; a[0].pos=o.n; a[0].v=expr(1); a[0].end=o.n; n=1; } if(bad())return; if(n==1&&a[0].v.t==t&&!a[0].v.lv){ o.ins(oe,")="); o.ins(a1,"*("); o.c(';'); } else ctor(t,a1,oe,a,n); } add(nm,t); }
      else { pty(o,t); o.s(" v_"); name(o,nm); if(isp(p,'=')||isp(p,'(')||isp(p,'{')){ u64 cl=isp(p,'(')?')':isp(p,'{')?'}':0; p++; o.c('='); u32 a=o.n; if(cl&&isp(p,cl))o.c('0'); else { Val v=expr(1); if(bad())return; conv(a,o.n,v,t); } if(cl)want(cl); } else if(T.k==K_REF)err("reference without a value"); o.c(';'); add(nm,t); }
      if(bad())return; if(isp(p,',')){ p++; continue; } return; } }
  NI void simple(){ u32 q=p; u32 t=ptype(q,S); if(t&&tk(q).k==T_ID){ p=q; decl(t); want(';'); return; } expr(1); want(';'); o.c(';'); }
  NI void skip(){ if(isp(p,'{')){ p=tk(p).match+1; return; } if(isk(p,h_if)){ p++; if(isk(p,h_constexpr))p++; p=tk(p).match+1; skip(); if(isk(p,h_else)){ p++; skip(); } return; } if(isk(p,h_for)||isk(p,h_while)){ p++; p=tk(p).match+1; skip(); return; } while(!isp(p,';')&&tk(p).k!=T_EOF)p=(isp(p,'(')||isp(p,'{'))?tk(p).match+1:p+1; p++; }
  NI void body(){ open(); stmt(); close(); }
  NI void stmt(){ if(bad())return; u64 h=tk(p).k==T_ID?tk(p).h:0;
    if(isp(p,'{')){ p++; open(); while(!isp(p,'}')&&!bad())stmt(); p++; close(); return; } if(isp(p,';')){ p++; o.c(';'); return; }
    if(h==h_if){ p++; if(isk(p,h_constexpr)){ p++; u32 e=tk(p).match; p++; i64 v; if(!ceval(p,S,v,0,false)||p!=e){ err("constant expression not supported"); return; } p=e+1; if(v)body(); else skip(); if(isk(p,h_else)){ p++; if(v)skip(); else body(); } return; }
      want('('); o.s("if("); expr(1); want(')'); o.c(')'); body(); if(isk(p,h_else)){ p++; o.s("else"); body(); } return; }
    int sb=brk,sc=cont;
    if(h==h_while){ p++; want('('); o.s("while("); expr(1); want(')'); o.c(')'); brk=cont=scope; body(); brk=sb;cont=sc; return; }
    if(h==h_do){ p++; o.s("do"); brk=cont=scope; body(); brk=sb;cont=sc; if(!isk(p,h_while)){ err("syntax not supported"); return; } p++; want('('); o.s("while("); expr(1); want(')'); want(';'); o.s(");"); return; }
    if(h==h_switch){ p++; want('('); o.s("switch("); expr(1); want(')'); o.c(')'); brk=scope; stmt(); brk=sb; return; }
    if(h==h_case){ p++; o.s("case "); expr(3); want(':'); o.c(':'); return; } if(h==h_default){ p++; want(':'); o.s("default:"); return; }
    if(h==h_for){ p++; u32 e=tk(p).match; p++; open(); u32 cp=0; for(u32 q=p;q<e;q++){ if(isp(q,';'))break; if(isp(q,'(')||isp(q,'{'))q=tk(q).match; else if(isp(q,':')){ cp=q; break; } }
      if(cp){ u32 t=ptype(p,S); u32 nm=p; p=cp+1; u32 k=tmp++; u32 a0=o.n; Val c=expr(1); if(bad())return; if(!t||!cls(c.t)||!c.lv){ err("range-for over this type"); return; } char b[64]; Out q{b,0,64,false}; pty(q,c.t); q.s("* _c"); q.u(k); q.s("=&("); o.ins(a0,b,q.n); o.s(");"); u32 it=0;
        for(int i=0;i<2;i++){ Pick pk; if(!pick(i?h_end:h_begin,c.t,0,nullptr,0,nullptr,0,pk)){ err("no begin()/end()"); return; } a0=o.n; o.s("_c"); o.u(k); Val v=call(pk,a0,true,{c.t,true},o.n,true,nullptr,0); if(bad())return; it=v.t; if(ty(it).k!=K_PTR){ err("iterator is not a pointer"); return; } q.n=0; pty(q,it); q.s(i?" _e":" _b"); q.u(k); q.c('='); o.ins(a0,b,q.n); o.c(';'); }
        p=e+1; o.s("for(;_b"); o.u(k); o.s("!=_e"); o.u(k); o.s(";++_b"); o.u(k); o.c(')'); brk=cont=scope; open(); u32 el=ty(it).a; bool r=ty(t).k==K_REF; u32 vt=r?mk(K_REF,el,ty(t).n):(t==K_AUTO?el:t); if(!r&&needs(vt,2)){ err("copy of a class with a destructor"); return; } pty(o,vt); o.s(" v_"); name(o,nm); o.s(r?"=_b":"=*_b"); o.u(k); o.c(';'); add(nm,vt); stmt(); close(); }
      else { if(isp(p,';')){ p++; } else simple(); o.s("for(;"); if(!isp(p,';'))expr(1); want(';'); o.c(';'); while(p<e&&!bad()){ expr(1); if(isp(p,',')){ p++; o.c(','); } else break; } want(')'); o.c(')'); brk=cont=scope; body(); }
      brk=sb;cont=sc; close(); return; }
    if(h==h_break||h==h_continue){ p++; want(';'); dtors(h==h_break?brk:cont); o.s(h==h_break?"break;":"continue;"); return; }
    if(h==h_delete){ p++; bool arr=false; if(isp(p,'[')){ p+=2; arr=true; } u32 k=tmp++; u32 a0=o.n; Val v=expr(1); want(';'); if(bad())return; if(ty(v.t).k!=K_PTR){ err("delete of something that is not a pointer"); return; } char b[64]; Out q{b,0,64,false}; q.c('{'); pty(q,v.t); q.s(" _d"); q.u(k); q.c('='); o.ins(a0,b,q.n); o.c(';'); u32 c=ty(v.t).a;
      if(!arr&&needs(c,2)){ o.s("if(_d"); o.u(k); o.c(')'); i32 sl[16]; u32 ow[16]; int vs=-1; if(poly(c)){ int n=vtab(c,sl,ow); for(int i=0;i<n;i++)if(E->fn[sl[i]].kind==2)vs=i; } if(vs>=0){ o.s("((void(*)(void*))(*(void***)_d"); o.u(k); o.s(")["); o.u(vs); o.s("])"); } else dtor(o,c); o.s("(_d"); o.u(k); o.s(");"); } o.s("free(_d"); o.u(k); o.s(");}"); return; }
    if(h==h_return){ p++; if(isp(p,';')){ p++; dtors(0); o.s("return;"); if(ret==K_AUTO)ret=K_VOID; return; }
      if(tk(p).k==T_ID&&isp(p+1,';'))for(int i=nl-1;i>=0;i--)if(loc[i].h==tk(p).h){ if(cls(loc[i].t)&&loc[i].scope>0&&(ret==K_AUTO||ret==loc[i].t)){ ret=loc[i].t; dtors(0,i); o.s("return v_"); name(o,loc[i].name); o.c(';'); p+=2; return; } break; }
      u32 a0=o.n; Val v=expr(1); want(';'); if(bad())return; if(ret==K_AUTO)ret=ty(v.t).k==K_ARR?mk(K_PTR,ty(v.t).a):v.t; if(cls(ret)&&v.t!=ret){ err("return needs a constructor"); return; } if(ret!=K_VOID)conv(a0,o.n,v,ret);
      bool d=false; for(int i=0;i<nl;i++)if(loc[i].dt)d=true; if(d&&ret!=K_VOID){ char b[64]; Out q{b,0,64,false}; q.c('{'); pty(q,ret); q.s(" _r="); o.ins(a0,b,q.n); o.c(';'); dtors(0); o.s("return _r;}"); } else { o.ins(a0,"return "); o.c(';'); } return; }
    simple(); }
  // ---- a function instance
  NI void members(u32 t,u32 il){ // base, vtable pointer, then fields
    const Cls& c=cd(t); u32 b=base_of(t); u32 be=il?E->tk[il].match:0; (void)be; u32 sp=p;
    for(int i=-1;i<(int)c.nf&&!bad();i++){ u32 ft=i<0?b:ftype(t,c.f0+i); if(i>=0||b){ if(!ft){ err("member type not supported"); return; } u32 at=0; for(u32 q=il;q;){ if(tk(q).h==(i<0?cd(b).h:E->fl[c.f0+i].h)){ at=q+1; if(isp(at,'<')){ while(!isp(at,'('))at++; } break; } while(!isp(q,'('))q++; q=tk(q).match+1; if(isp(q,','))q++; else break; }
        u32 a0=o.n; o.s(cls(ft)?"&self->":"self->"); if(i<0)o.s("base"); else { o.s("m_"); name(o,E->fl[c.f0+i].name); }
        if(cls(ft)){ u32 oe=o.n; Arg a[8]; int n=0; if(at){ p=at+1; n=args(a,')'); } if(!bad())ctor(ft,a0,oe,a,n); }
        else if(at||E->fl[c.f0+i].init){ u32 st=at?at+1:E->fl[c.f0+i].init; p=st; o.c('='); u32 a1=o.n; if(isp(p,')')||isp(p,'}'))o.c('0'); else { Val v=expr(1); if(!bad())conv(a1,o.n,v,ft); } o.c(';'); }
        else o.n=a0; }
      if(i<0&&poly(t)){ o.s("*(void***)self=VT"); o.u(t); o.c(';'); i32 sl[16]; u32 ow[16]; int n=vtab(t,sl,ow); for(int j=0;j<n;j++)if(E->fn[sl[j]].body)inst(sl[j],ow[j],nullptr); } }
    p=sp; }
  NI void fields_dtor(u32 t){ const Cls& c=cd(t); for(int i=(int)c.nf-1;i>=-1;i--){ u32 ft=i<0?base_of(t):ftype(t,c.f0+i); if(ft&&cls(ft)&&needs(ft,2)){ dtor(o,ft); o.s("(&self->"); if(i<0)o.s("base"); else { o.s("m_"); name(o,E->fl[c.f0+i].name); } o.s(");"); } } }
  NI void run(u32 id){ Inst& I=E->in[id]; u32 ar[4]={I.args[0],I.args[1],I.args[2],I.args[3]}; S={I.fn>=0?I.fn:-1,ar,I.cls}; nl=0;scope=0;brk=cont=0;tmp=0;retry=false;msg=nullptr;et=0; o={E->out+(u64)id*E->ocap,0,E->ocap,false}; ret=K_VOID; u32 pn=0,np=0; const Fn* f=nullptr;
    if(I.fn>=0){ f=&E->fn[I.fn]; pn=f->par0; np=f->npar; p=f->name; if(f->kind==0){ u32 q=f->ret; ret=ptype(q,S); if(!ret)err("return type not supported"); } for(u32 i=0;i<np&&!bad();i++){ u32 q=E->par[pn+i].ts; u32 t=ptype(q,S); if(!t){ err("parameter type not supported"); break; } if(E->par[pn+i].name){ scope=0; add(E->par[pn+i].name,t); loc[nl-1].dt=0; } }
      scope=0; if(f->body&&!bad()){ o.c('{'); if(f->kind==1)members(I.cls,f->init); if(!bad()){ p=f->body+1; scope=1; while(!isp(p,'}')&&!bad())stmt(); if(!bad())dtors(0); } if(f->kind==2&&!bad())fields_dtor(I.cls); o.c('}'); } }
    else if(I.fn==-1){ o.c('{'); members(I.cls,0); o.c('}'); } else { o.c('{'); fields_dtor(I.cls); o.c('}'); }
    if(ret==K_AUTO)ret=K_VOID; if(o.ovf)err("function too long for the output buffer"); I.body_n=o.n;
    if(!bad()){ pty(o,ret); o.c(' '); iname(o,id); o.c('('); if(I.cls){ o.s("struct C"); o.u(I.cls); o.s("*self"); } for(u32 i=0;i<np;i++){ if(i||I.cls)o.c(','); u32 q=E->par[pn+i].ts; pty(o,ptype(q,S)); if(E->par[pn+i].name){ o.s(" v_"); name(o,E->par[pn+i].name); } else { o.s(" p"); o.u(i); } } if(!np&&!I.cls)o.s("void"); o.c(')'); if(o.ovf)err("function too long for the output buffer"); }
    I.proto_n=o.n; I.msg=msg; I.errtok=et; if(!bad()){ fence(); *(volatile u32*)&I.ret=ret; } fence(); I.status=msg?3:retry?2:1; }
  // ---- a class: struct text, then vtable text
  NI u32 depth(u32 t,int g){ if(g>12)return 99; u32 d=0; const Cls& c=cd(t); for(int i=-1;i<(int)c.nf;i++){ u32 f=i<0?base_of(t):ftype(t,c.f0+i); while(f&&ty(f).k==K_ARR)f=ty(f).a; if(f&&cls(f)){ u32 x=depth(f,g+1)+1; if(x>d)d=x; } } return d; }
  NI void klass(u32 t){ Txt& X=E->ct[t]; X={0,0,0,0}; if(!cls(t))return; o={E->cout+(u64)t*E->ccap,0,E->ccap,false}; const Cls& c=cd(t); o.s("struct C"); o.u(t); o.c('{'); u32 b=base_of(t); bool pl=poly(t); if(pl&&!(b&&poly(b)))o.s("void**vt;"); if(b){ pty(o,b); o.s(" base;"); }
    for(u32 i=0;i<c.nf;i++){ u32 f=ftype(t,c.f0+i); if(!f){ X.err=E->fl[c.f0+i].name; return; } u32 e=ty(f).k==K_ARR?ty(f).a:f; pty(o,e); o.s(" m_"); name(o,E->fl[c.f0+i].name); if(e!=f){ o.c('['); o.u(ty(f).n); o.c(']'); } o.c(';'); } if(!c.nf&&!b&&!pl)o.s("char pad;"); o.s("};\n"); X.a=o.n;
    if(pl){ i32 sl[16]; u32 ow[16]; int n=vtab(t,sl,ow); o.s("void*VT"); o.u(t); o.s("[]={"); bool all=true; for(int i=0;i<n;i++){ if(i)o.c(','); if(!E->fn[sl[i]].body){ o.c('0'); continue; } u32 k=find(sl[i],ow[i]); if(!k){ all=false; break; } o.s("(void*)f"); o.u(k); } if(all)o.s("};\n"); else o.n=X.a; } X.b=o.n; X.depth=depth(t,0); if(o.ovf)X.err=c.name; }
  NI u32 find(i32 fn,u32 cl){ u64 h=mix(mix(3,(u32)fn),cl); for(int i=0;i<4;i++)h=mix(h,0); for(u32 s=(u32)(h>>20)&E->hm;;s=(s+1)&E->hm){ u32 v=E->ih[s]; if(!v)return 0; if(E->in[v].fn==fn&&E->in[v].cls==cl)return v; } }
};

// ---- single-threaded front: tokens and declarations (gpu2exe already proves the parallel versions)
struct Front:Base{ bool ok,dry; u32 et; u32 cn[C_N]; u64 chash;
  NI void lex(){ const char* s=E->src; u32 n=E->nsrc,i=0,k=0; u32 st[256]; int sp=0; tkput(k,T_EOF,0,0,0,0);k++; u32 pe=0;
    while(i<n&&k+2<E->captok){ char c=s[i]; if(c==' '||c=='\n'||c=='\t'||c=='\r'){i++;continue;} if(c=='/'&&s[i+1]=='/'){ while(i<n&&s[i]!='\n')i++; continue; } if(c=='/'&&s[i+1]=='*'){ i+=2; while(i<n&&!(s[i]=='*'&&s[i+1]=='/'))i++; i+=2; continue; }
      u32 b=i; if(c>='0'&&c<='9'){ while(ident_c(s[i])||s[i]=='.')i++; tkput(k,T_NUM,b,i-b,0,0); } else if(ident_c(c)){ u64 h=14695981039346656037ULL; while(ident_c(s[i])){ h^=(u8)s[i++]; h*=1099511628211ULL; } tkput(k,T_ID,b,i-b,h,0); }
      else if(c=='"'||c=='\''){ i++; while(i<n&&s[i]!=c){ if(s[i]=='\\')i++; i++; } i++; tkput(k,c=='"'?T_STR:T_CHR,b,i-b,0,0); }
      else { char d=s[i+1]; u64 h=(u8)c; u32 l=1; if((d=='='&&(c=='='||c=='!'||c=='<'||c=='>'||c=='+'||c=='-'||c=='*'||c=='/'||c=='%'||c=='&'||c=='|'||c=='^'))||(d==c&&(c=='+'||c=='-'||c=='&'||c=='|'||c=='<'||c==':'))||(c=='-'&&d=='>')){ h=P2((u8)c,(u8)d); l=2; } i+=l; tkput(k,T_P,b,l,h,pe==b);
        if(l==1){ if(c=='('||c=='{'||c=='['){ if(sp<256)st[sp++]=k; } else if(c==')'||c=='}'||c==']'){ if(!sp){ ok=false; et=k; return; } u32 m=st[--sp]; E->tk[m].match=k; E->tk[k].match=m; } } }
      E->tk[k].dep=(uint16_t)((l1open(k))?sp-1:sp); pe=i; k++; }
    if(sp){ ok=false; et=st[sp-1]; } tkput(k,T_EOF,n,0,0,0); E->ntok=k; }
  HD bool l1open(u32 k){ return isp(k,'(')||isp(k,'{')||isp(k,'['); }
  HD void tkput(u32 k,u8 kd,u32 off,u32 len,u64 h,bool adj){ Tok& t=E->tk[k]; t.k=kd;t.off=off;t.len=len;t.h=h;t.adj=adj;t.match=0; }
  NI u32 ang(u32 q){ int d=0; for(;tk(q).k!=T_EOF;q++){ if(isp(q,'<'))d++; else if(isp(q,'>')){ if(!--d)return q+1; } else if(isp(q,'('))q=tk(q).match; else if(isp(q,';'))break; } return q; }
  NI void tparams(u32& p,u64* tp,u32& n){ n=0; p+=2; while(!isp(p,'>')&&tk(p).k!=T_EOF){ if(tk(p).k==T_ID&&(isp(p+1,',')||isp(p+1,'>'))&&n<4)tp[n++]=tk(p).h; p++; } p++; }
  NI void func(u32& p,u32 ret,u32 nm,u64 h,u8 kind,bool virt,i32 cl,const u64* tp,u32 ntp){ u32 id=cn[C_FN]++; if(!dry&&id>=E->capfn){ ok=false; et=p; return; } Fn f{}; f.h=h;f.ntp=ntp; for(u32 i=0;i<ntp;i++)f.tp[i]=tp[i]; f.name=nm;f.ret=ret;f.cls=cl;f.kind=kind;f.virt=virt;f.par0=cn[C_PAR]; u32 e=tk(p).match; p++; if(isk(p,h_void)&&p+1==e)p++;
    while(p<e){ u32 st=p,la=p; for(;p<e&&!isp(p,',');p++){ if(isp(p,'<')){ p=ang(p)-1; } la=p; } u32 x=cn[C_PAR]++; if(!dry&&x>=E->cappar){ ok=false; et=p; return; } u64 lh=tk(la).h; bool nmd=la>st&&tk(la).k==T_ID&&!(lh==h_int||lh==h_char||lh==h_long||lh==h_double||lh==h_float||lh==h_bool||lh==h_const); if(!dry)E->par[x]={st,nmd?la:la+1,nmd?la:0}; f.npar++; if(isp(p,','))p++; } p=e+1;
    while(isk(p,h_const)||isk(p,h_override)||isk(p,h_noexcept)||isk(p,h_final))p++; if(isp(p,'=')){ if(isk(p+1,h_default)&&kind==2){ f.body=0; } f.pure=1; while(!isp(p,';'))p++; } if(isp(p,':')){ p++; f.init=p; for(;;){ while(!isp(p,'(')&&tk(p).k!=T_EOF)p++; p=tk(p).match+1; if(isp(p,','))p++; else break; } }
    if(isp(p,'{')){ f.body=p; p=tk(p).match+1; } else if(isp(p,';'))p++; else { ok=false; et=p; return; } if(dry)return; f.next=-1; if(cl<0)f.next=a_xch(E->fh+((u32)h&E->hm),(i32)id); E->fn[id]=f; }
  // one member or global: function or variable
  NI void item(u32& p,i32 cl,const u64* tp,u32 ntp){ bool virt=false; u32 st=p; while(isk(p,h_virtual)||isk(p,h_static)||isk(p,h_inline)||isk(p,h_constexpr)||isk(p,h_explicit)){ if(isk(p,h_virtual))virt=true; p++; } u32 ty=p;
    if(cl>=0){ if(isp(p,'~')){ u32 nm=p+1; p+=2; func(p,0,nm,h_dtor,2,virt,cl,tp,ntp); return; } if(tk(p).k==T_ID&&tk(p).h==chash&&isp(p+1,'(')){ u32 nm=p; p++; func(p,0,nm,0,1,false,cl,tp,ntp); return; } }
    for(;tk(p).k!=T_EOF;p++){ if(isk(p,h_operator)){ u32 nm=p; p++; u64 op=tk(p).h; if(isp(p,'(')||isp(p,'['))p++; p++; func(p,ty,nm,mix(h_opbase,op),0,virt,cl,tp,ntp); return; } if(isp(p,'<')){ p=ang(p)-1; continue; } if(isp(p,'(')||isp(p,';')||isp(p,'=')||isp(p,'[')||isp(p,',')||isp(p,'{'))break; }
    if(p==st||tk(p-1).k!=T_ID){ ok=false; et=p; return; } if(isp(p,'(')){ u32 nm=p-1; func(p,ty,nm,tk(nm).h,0,virt,cl,tp,ntp); return; }
    for(;;){ u32 nm=p-1,init=0,arr=0; if(isp(p,'[')){ arr=p+1; p=tk(p).match+1; } if(isp(p,'=')||isp(p,'{')){ init=p+1; while(!isp(p,';')&&!isp(p,','))p=(isp(p,'(')||isp(p,'{'))?tk(p).match+1:p+1; }
      if(cl>=0){ u32 x=cn[C_FLD]++; if(!dry&&x>=E->capfl){ ok=false; et=p; return; } if(!dry)E->fl[x]={tk(nm).h,ty,nm,init,arr}; } else { u32 x=cn[C_GLOB]++; if(!dry&&x>=E->capgl){ ok=false; et=p; return; } if(!dry)E->gl[x]={tk(nm).h,ty,nm,init}; } if(isp(p,',')){ p+=2; continue; } if(!isp(p,';')){ ok=false; et=p; return; } p++; return; } }
  NI void one(u32& p){ { u64 tp[4]; u32 ntp=0; if(isp(p,';')){p++;return;} if(isk(p,h_template))tparams(p,tp,ntp);
      if((isk(p,h_class)||isk(p,h_struct))&&tk(p+1).k==T_ID&&(isp(p+2,'{')||isp(p+2,':')||isp(p+2,';')||isk(p+2,h_final))){ u32 nm=p+1; p+=2; if(isp(p,';')){p++;return;} if(isk(p,h_final))p++; u32 id=cn[C_CLS]++; if(!dry&&id>=E->capcl){ ok=false; et=p; return; } Cls c{}; c.h=tk(nm).h;c.name=nm;c.ntp=ntp; for(u32 i=0;i<ntp;i++)c.tp[i]=tp[i];
        if(isp(p,':')){ p++; while(isk(p,h_public)||isk(p,h_private)||isk(p,h_protected))p++; c.base=p; while(!isp(p,'{')&&tk(p).k!=T_EOF)p++; } u32 e=tk(p).match; p++; c.f0=cn[C_FLD]; c.m0=cn[C_FN]; chash=c.h;
        while(p<e&&ok){ if((isk(p,h_public)||isk(p,h_private)||isk(p,h_protected))&&isp(p+1,':')){ p+=2; continue; } u64 mt[4]; u32 mn=0; if(isk(p,h_template))tparams(p,mt,mn); item(p,(i32)id,mt,mn); } c.nf=cn[C_FLD]-c.f0; c.nm=cn[C_FN]-c.m0; if(!dry){ E->cl[id]=c; for(u32 s=(u32)c.h&E->hm;;s=(s+1)&E->hm)if(!a_cas(E->ch+s,0,id+1))break; } p=e+1; if(isp(p,';'))p++; else { ok=false; et=p; } return; }
      item(p,-1,tp,ntp); } }
  NI void decls(){ u32 p=1; while(tk(p).k!=T_EOF&&ok)one(p); }
  HD void init(){ ok=true; dry=false; et=0; chash=0; for(int i=0;i<C_N;i++)cn[i]=0; }
  HD void fail(){ if(!ok)a_cas(E->c+C_ERR,0,0x10000+et); }
  HD void seed(u32 i){ const Fn& f=E->fn[i]; if(f.cls<0&&!f.ntp&&f.body)inst((i32)i,0,nullptr); }
  NI void runlex(){ init(); for(u32 k=0;k<=K_AUTO;k++){ Type t{}; t.k=k; E->ty[k]=t; } E->c[C_TY]=K_AUTO+1; E->c[C_INST]=1; lex(); fail(); }
  NI void rundecl(){ init(); decls(); for(int i=C_CLS;i<=C_GLOB;i++)E->c[i]=cn[i]; if(ok)for(u32 i=0;i<cn[C_FN];i++)seed(i); fail(); }
};
__global__ void k_lex(Env* E){ Front f; f.E=E; f.runlex(); }
__global__ void k_declseq(Env* E){ Front f; f.E=E; f.rundecl(); }
// ---- parallel declarations: every token decides alone whether a declaration starts there, then one thread per declaration
struct Starts{ const Env* E; __device__ bool operator()(u32 i)const{ const Tok* t=E->tk+i; if(t->dep||t->k==T_EOF||(t->k==T_P&&t->h==';'))return false; if(i==1)return true; --t; return !t->dep&&t->k==T_P&&(t->h==';'||t->h=='}'); } };
__global__ void k_decl(Env* E,const u32* st,u32 n,u32* cnt,bool dry){ u32 i=blockIdx.x*blockDim.x+threadIdx.x; if(i>=n)return; Front f; f.E=E; f.init(); f.dry=dry; if(!dry)for(int k=C_CLS;k<=C_GLOB;k++)f.cn[k]=cnt[(k-C_CLS)*(size_t)(n+1)+i];
  u32 p=st[i]; f.one(p); if(f.ok){ while(f.isp(p,';'))p++; if(f.tk(p).k!=T_EOF&&(i+1>=n||p!=st[i+1])){ f.ok=false; f.et=p; } } if(dry)for(int k=C_CLS;k<=C_GLOB;k++)cnt[(k-C_CLS)*(size_t)(n+1)+i]=f.cn[k]; f.fail(); }
__global__ void k_seed(Env* E,u32 n){ u32 i=blockIdx.x*blockDim.x+threadIdx.x; if(i<n){ Front f; f.E=E; f.seed(i); } }
__global__ void k_wave(Env* E,const u32* w,u32 n){ u32 i=blockIdx.x*blockDim.x+threadIdx.x; if(i<n){ Cx c; c.E=E; c.run(w[i]); } }
__global__ void k_class(Env* E,u32 lo,u32 hi){ u32 i=lo+blockIdx.x*blockDim.x+threadIdx.x; if(i<hi){ Cx c; c.E=E; c.msg=nullptr; c.retry=false; c.klass(i); } }
#define CK(x) do{ cudaError_t e_=(x); if(e_!=cudaSuccess){ fprintf(stderr,"CUDA error line %d: %s\n",__LINE__,cudaGetErrorString(e_)); exit(9);} }while(0)
static double now(){ return std::chrono::duration<double,std::milli>(std::chrono::steady_clock::now().time_since_epoch()).count(); }
int main(int ac,char** av){ bool cpu=false,seq=false; std::string in,outp; for(int i=1;i<ac;i++){ std::string a=av[i]; if(a=="--cpu")cpu=true; else if(a=="--seq")seq=true; else if(in.empty())in=a; else outp=a; } if(outp.empty()){ fprintf(stderr,"cxxlow [--cpu] in.cpp out.c\n"); return 2; }
  FILE* f=fopen(in.c_str(),"rb"); if(!f){ fprintf(stderr,"cannot open %s\n",in.c_str()); return 2; } std::string src,pre; { std::string all; char b[65536]; size_t n; while((n=fread(b,1,sizeof b,f))>0)all.append(b,n); fclose(f); size_t i=0; while(i<all.size()){ size_t e=all.find('\n',i); if(e==std::string::npos)e=all.size(); std::string l=all.substr(i,e-i); if(!l.empty()&&l[0]=='#'){ pre+=l+"\n"; src+="\n"; } else src+=l+"\n"; i=e+1; } } u32 ns=(u32)src.size(); src.append(8,'\0');
  Env H_{}; Env& h=H_; h.nsrc=ns; h.captok=ns+16; u32 sc=ns/64+1024; h.capty=sc*4; h.capin=sc*4; h.capcl=sc; h.capfn=sc; h.cappar=sc*2; h.capfl=sc; h.capgl=256; u32 hs=1; while(hs<h.capin*4)hs*=2; h.hm=hs-1; h.ocap=6144; h.ccap=1024;
  auto al=[&](size_t n,int fill)->void*{ void* p; if(cpu){ p=malloc(n); memset(p,fill,n); } else { CK(cudaMalloc(&p,n)); CK(cudaMemset(p,fill,n)); } return p; };
  if(!cpu){ CK(cudaDeviceSetLimit(cudaLimitStackSize,16384)); }
  char* ds=(char*)al(src.size(),0); if(cpu)memcpy(ds,src.data(),src.size()); else CK(cudaMemcpy(ds,src.data(),src.size(),cudaMemcpyHostToDevice)); h.src=ds;
#define A(m,T,n,fl) h.m=(T*)al(sizeof(T)*(size_t)(n),fl)
  A(tk,Tok,h.captok,0);A(ty,Type,h.capty,0);A(th,u32,hs,0);A(in,Inst,h.capin,0);A(ih,u32,hs,0);A(cl,Cls,h.capcl,0);A(fn,Fn,h.capfn,0);A(par,Par,h.cappar,0);A(fl,Fld,h.capfl,0);A(gl,Glob,h.capgl,0);A(ch,u32,hs,0);A(fh,i32,hs,0xFF);A(c,u32,C_N,0);A(ct,Txt,h.capty,0);
  h.out=(char*)al((size_t)h.capin*h.ocap,0); h.cout=(char*)al((size_t)h.capty*h.ccap,0); Env* E=(Env*)al(sizeof(Env),0); if(cpu)*E=h; else CK(cudaMemcpy(E,&h,sizeof h,cudaMemcpyHostToDevice)); u32* dw=(u32*)al(sizeof(u32)*h.capin,0);
  auto rd=[&](void* d,const void* s,size_t n){ if(cpu)memcpy(d,s,n); else CK(cudaMemcpy(d,s,n,cudaMemcpyDeviceToHost)); }; auto sync=[&]{ if(!cpu)CK(cudaDeviceSynchronize()); };
  auto line=[&](u32 tok){ Tok t; rd(&t,h.tk+tok,sizeof t); int l=1; for(u32 i=0;i<t.off&&i<ns;i++)l+=src[i]=='\n'; return std::make_pair(l,src.substr(t.off,t.len)); };
  u32 *dst=nullptr,*dcnt=nullptr; if(!cpu){ dst=(u32*)al(4*(size_t)h.captok,0); dcnt=(u32*)al(4*5*(size_t)(ns/4+64),0); } double t0=now(); Front hf; hf.E=E; if(cpu)hf.runlex(); else k_lex<<<1,1>>>(E); sync(); double tl=now(); u32 nd=0;
  if(cpu)hf.rundecl(); else if(seq)k_declseq<<<1,1>>>(E); else { Env t; rd(&t,E,sizeof t); u32 e0; rd(&e0,h.c+C_ERR,4); if(!e0){ auto ci=thrust::make_counting_iterator<u32>(1); auto e=thrust::copy_if(thrust::device,ci,ci+(t.ntok-1),thrust::device_pointer_cast(dst),Starts{E}); nd=(u32)(e-thrust::device_pointer_cast(dst)); u32 g=(nd+31)/32; k_decl<<<g,32>>>(E,dst,nd,dcnt,true); 
    u32 tot[C_N]={0}; for(int k=C_CLS;k<=C_GLOB;k++){ auto q=thrust::device_pointer_cast(dcnt+(k-C_CLS)*(size_t)(nd+1)); thrust::exclusive_scan(thrust::device,q,q+nd+1,q); rd(&tot[k],dcnt+(k-C_CLS)*(size_t)(nd+1)+nd,4); }
    CK(cudaMemcpy(h.c+C_CLS,tot+C_CLS,4*(C_GLOB-C_CLS+1),cudaMemcpyHostToDevice)); k_decl<<<g,32>>>(E,dst,nd,dcnt,false); k_seed<<<(tot[C_FN]+31)/32,32>>>(E,tot[C_FN]); } }
  sync(); double t1=now(); u32 c[C_N]; rd(c,h.c,sizeof c); if(cpu){ h.ntok=E->ntok; } else { Env t; rd(&t,E,sizeof t); h.ntok=t.ntok; }
  if(c[C_ERR]){ auto l=line(c[C_ERR]-0x10000); fprintf(stderr,"%s:%d: declaration not supported near '%s'\n",in.c_str(),l.first,l.second.c_str()); return 1; }
  std::vector<u32> w; for(u32 i=1;i<c[C_INST];i++)w.push_back(i); u32 seen=c[C_INST]; int waves=0; u32 widest=0,reruns=0; std::vector<Inst> I; Cx* hc=cpu?new Cx:nullptr;
  while(!w.empty()){ waves++; widest=std::max(widest,(u32)w.size()); if(cpu){ for(u32 id:w){ hc->E=E; hc->run(id); } } else { CK(cudaMemcpy(dw,w.data(),w.size()*4,cudaMemcpyHostToDevice)); k_wave<<<(u32)(w.size()+31)/32,32>>>(E,dw,(u32)w.size()); } sync(); rd(c,h.c,sizeof c); if(c[C_ERR]){ fprintf(stderr,"table full\n"); return 1; }
    I.resize(c[C_INST]); rd(I.data(),h.in,sizeof(Inst)*c[C_INST]); std::vector<u32> nx; u32 rt=0; for(u32 id:w){ if(I[id].status==3){ auto l=line(I[id].errtok); char m[96]={0}; if(cpu)strncpy(m,I[id].msg,95); else snprintf(m,96,"not supported or not valid"); fprintf(stderr,"%s:%d: %s near '%s'\n",in.c_str(),l.first,m,l.second.c_str()); return 1; } if(I[id].status==2){ nx.push_back(id); rt++; } }
    for(u32 i=seen;i<c[C_INST];i++)nx.push_back(i); if(rt&&rt==w.size()&&seen==c[C_INST]){ fprintf(stderr,"circular auto return type\n"); return 1; } reruns+=rt; seen=c[C_INST]; w.swap(nx); }
  double t2=now(); u32 lo=1,hi=c[C_TY]; while(lo<hi){ if(cpu){ for(u32 i=lo;i<hi;i++){ hc->E=E; hc->msg=nullptr; hc->retry=false; hc->klass(i); } } else k_class<<<(hi-lo+31)/32,32>>>(E,lo,hi); sync(); rd(c,h.c,sizeof c); lo=hi; hi=c[C_TY]; } double t3=now();
  std::vector<Txt> X(hi); rd(X.data(),h.ct,sizeof(Txt)*hi); std::vector<char> cb((size_t)hi*h.ccap),ob((size_t)seen*h.ocap); rd(cb.data(),h.cout,cb.size()); rd(ob.data(),h.out,ob.size()); std::vector<Type> TY(hi); rd(TY.data(),h.ty,sizeof(Type)*hi); std::vector<u32> cs; for(u32 i=1;i<hi;i++)if(TY[i].k==K_CLASS){ if(X[i].err){ auto l=line(X[i].err); fprintf(stderr,"%s:%d: class member not supported near '%s'\n",in.c_str(),l.first,l.second.c_str()); return 1; } cs.push_back(i); } std::stable_sort(cs.begin(),cs.end(),[&](u32 a,u32 b){ return X[a].depth<X[b].depth; });
  std::string o=pre+"#include <stdlib.h>\n"; for(u32 i:cs)o+="struct C"+std::to_string(i)+";\n"; for(u32 i:cs)o.append(&cb[(size_t)i*h.ccap],X[i].a); { std::vector<Glob> G(c[C_GLOB]); if(!G.empty()){ rd(G.data(),h.gl,sizeof(Glob)*G.size()); for(auto& g:G){ auto a=line(g.ts),n=line(g.name); o+=a.second+" g_"+n.second; if(g.init)o+="="+line(g.init).second; o+=";\n"; } } }
  for(u32 i=1;i<seen;i++){ o.append(&ob[(size_t)i*h.ocap]+I[i].body_n,I[i].proto_n-I[i].body_n); o+=";\n"; } for(u32 i:cs)o.append(&cb[(size_t)i*h.ccap]+X[i].a,X[i].b-X[i].a); for(u32 i=1;i<seen;i++)if(I[i].body_n){ o.append(&ob[(size_t)i*h.ocap]+I[i].body_n,I[i].proto_n-I[i].body_n); o.append(&ob[(size_t)i*h.ocap],I[i].body_n); o+="\n"; }
  f=fopen(outp.c_str(),"wb"); fwrite(o.data(),1,o.size(),f); fclose(f);
  printf("%s: %u tokens, %u function instances, %zu classes, %d waves (widest %u, %u reruns) | tokens %.1f ms, declarations (%s) %.2f ms, instantiate %.1f ms, classes %.1f ms\n",cpu?"CPU":"GPU",h.ntok,seen-1,cs.size(),waves,widest,reruns,tl-t0,cpu||seq?"in order":"parallel",t1-tl,t2-t1,t3-t2); return 0; }
