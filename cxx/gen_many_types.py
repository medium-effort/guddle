# Writes a C++ program with N types, to measure speed: python gen_many_types.py N out.cpp
import sys
n=int(sys.argv[1]); base=open(__file__.replace('gen_many_types.py', 'tests/e_template.cpp')).read().split('int main()')[0]
o=[base]
for i in range(n):
    o.append(f"struct S{i} {{ int a; double b; S{i}(int x) : a(x), b(x * 0.5) {{}} bool operator<(const S{i}& o) const {{ return a < o.a; }} bool operator>(const S{i}& o) const {{ return a > o.a; }} }};\n"
             f"struct By{i} {{ bool operator()(const S{i}& x, const S{i}& y) const {{ return x < y; }} }};\n"
             f"int use{i}(int k) {{ Vec<S{i}*> v; for (int i = 0; i < 5; i++) v.push(new S{i}((i * k) % 7)); int s = 0; for (auto& x : v) s += x->a * {i%9+1}; S{i} m = mx(S{i}(k), S{i}(3)); Arr<S{i}*, 3> r; Pair<S{i}*, int> q = make(v[0], s); for (auto& x : v) delete x; return s + m.a + r.size() + q.second + quarter(k); }}\n")
for j in range(0,n,20):
    o.append(f"long long grp{j//20}() {{ long long t = 0;\n"+"".join(f"t += use{i}({i%11+1});\n" for i in range(j,min(n,j+20)))+"return t; }\n")
m=(n+19)//20
for j in range(0,m,20): o.append(f"long long top{j//20}() {{ long long t = 0;\n"+"".join(f"t += grp{i}();\n" for i in range(j,min(m,j+20)))+"return t; }\n")
o.append("int main() { long long t = 0;\n"+"".join(f"t += top{i}();\n" for i in range((m+19)//20))+'printf("%lld\\n", t); return 0; }\n')
open(sys.argv[2],'w').write("".join(o))
