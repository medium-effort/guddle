struct Registry {
    int base = 5;
    template <typename T>
    static int reg(bool flag = false);
    template <typename T>
    int get(T x) const;
};

template <typename T>
int Registry::reg(bool flag) {
    return flag ? (int)sizeof(T) : 0;
}

template <typename T>
int Registry::get(T x) const {
    return base + (int)x;
}

int main() {
    Registry r;
    if (Registry::reg<int>(true) != 4) return 1;
    if (Registry::reg<long>() != 0) return 2;
    if (r.get<int>(3) != 8) return 3;
    return 0;
}
