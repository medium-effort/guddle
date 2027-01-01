#pragma once

#include <map>
#include <optional>
#include <ostream>
#include <string>
#include <vector>

namespace drv {

struct JsonValue {
    enum class Type { Null, Bool, Int, Double, String, Array, Object };
    Type type = Type::Null;
    bool b = false;
    long long i = 0;
    double d = 0.0;
    std::string s;
    std::vector<JsonValue> arr;
    std::map<std::string, JsonValue> obj;

    static JsonValue make_null();
    static JsonValue make_bool(bool v);
    static JsonValue make_int(long long v);
    static JsonValue make_number(double v);
    static JsonValue make_string(std::string v);
    static JsonValue make_array();
    static JsonValue make_object();

    bool is_null() const { return type == Type::Null; }
    bool is_bool() const { return type == Type::Bool; }
    bool is_int() const { return type == Type::Int; }
    bool is_number() const { return type == Type::Int || type == Type::Double; }
    bool is_string() const { return type == Type::String; }
    bool is_array() const { return type == Type::Array; }
    bool is_object() const { return type == Type::Object; }

    const JsonValue* get(const std::string& key) const;
    JsonValue* find(const std::string& key);
    JsonValue& set(const std::string& key, JsonValue value);
    void push(JsonValue value);

    std::string dump(bool compact = false) const;
    static std::optional<JsonValue> parse(const std::string& text);
};

bool json_truthy(const JsonValue& v);
std::string json_python_float(double v);
double json_to_double(const JsonValue& v, bool& ok);
std::string json_to_display_string(const JsonValue& v);

void append_record(const std::string& state_file, const JsonValue& record);
bool reset_state(const std::string& state_file);
std::map<std::string, JsonValue> load_records(const std::string& state_file);
int print_summary(const std::string& state_file, bool verbose, std::ostream& out);

}  // namespace drv
