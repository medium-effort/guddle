namespace godot {
struct String {
    const char* data;
    int size;
    String();
    String(const String& other);
    ~String();
    String& operator=(const String& other);
    bool operator==(const String& other) const;
    const char* c_str() const;
};
String::String() : data(nullptr), size(0) {}
String::String(const String& other) : data(other.data), size(other.size) {}
String::~String() {}
String& String::operator=(const String& other) { data = other.data; size = other.size; return *this; }
bool String::operator==(const String& other) const { return size == other.size && data == other.data; }
const char* String::c_str() const { return data; }
struct FileAccess { int handle; int open(); };
int FileAccess::open() { return handle; }
template <class T>
struct Ref {
    T* ptr;
    T* get() const { return ptr; }
    void reset(T* p) { ptr = p; }
};
template <class T>
struct Vector {
    T* data;
    int count;
    T& at(int i);
    void push(const T& v);
};
template <class T>
T& Vector<T>::at(int i) { return data[i]; }
template <class T>
void Vector<T>::push(const T& v) { data[count++] = v; }
struct Entry { int a; int b; };
int validate(const Ref<FileAccess>& access, unsigned long long off, unsigned long long len, const char* tag);
int validate(const Ref<FileAccess>& access, unsigned long long off, unsigned long long len, const char* tag) {
    return access.get()->open() + (int)(off + len) + (tag ? tag[0] : 0);
}
int use_both(const Ref<FileAccess>& r, const Vector<Entry>& entries, const String& name, const String& other) {
    Ref<FileAccess> copy = r;
    Vector<Entry> v = entries;
    Entry e = v.at(0);
    v.push(e);
    return validate(copy, 1, 2, name.c_str()) + (name == other ? 1 : 0);
}
int use_many(int a, int b, int c, int d, int e, int f, int g, int h, int i, int j, int k) {
    return a + b + c + d + e + f + g + h + i + j + k;
}
template <class T>
T pick(T a, T b) { return a < b ? b : a; }
template <class T>
int pick_ref(const T& a, const T& b, const T& c, T* p, const T* q) { return (a < b ? 1 : 0) + (c < a ? 2 : 0) + (p ? 4 : 0) + (q ? 8 : 0); }
int use_templates() {
    int x = pick(3, 4);
    x += pick_ref(x, 2, 1, &x, &x);
    return x;
}
} // namespace godot
