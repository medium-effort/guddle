// Class copy-initialization through a source-class conversion operator.
struct Target {
    int value;
};

struct Source {
    operator Target() const {
        Target t;
        t.value = 7;
        return t;
    }
};

Target make_from_source(const Source &s) {
    Target t = s;
    return t;
}

int main() {
    Source s;
    Target t = s;
    Target u = make_from_source(s);
    return (t.value == 7 && u.value == 7) ? 0 : 1;
}
