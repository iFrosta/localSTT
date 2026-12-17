#include "settings_fields.hpp"
#include <iostream>
#include <sstream>
#include <stdexcept>

using namespace localstt;
static void check(bool value, const std::string& description) {
    if (!value) throw std::runtime_error(description);
}
static bool blank(const Json& value) { return value.is_null() || (value.is_string() && value.get<std::string>().empty()); }

// A freshly opened Settings window must show no unsaved changes. With the default
// config that holds only if every field shows its default in a form that reads back
// as exactly that value, inside the field's range, and every choice offers it.
int main() {
    try {
        const auto defaults = default_config();
        int checked = 0;
        for (const auto& page : settings_fields()) {
            for (const auto& field : page) {
                const std::string key = field.key, kind = field.kind;
                check(defaults.contains(key), key + ": no default in default_config()");
                const auto& value = defaults[key];
                if (kind == "bool") check(value.is_boolean(), key + ": default is not a bool");
                else if (kind == "hotkey") check(value.is_string(), key + ": default is not a chord string");
                else if (kind == "choice") {
                    std::wistringstream options(field.options); std::wstring option; bool offered = false;
                    while (std::getline(options, option, L'|')) offered = offered || Json(utf8(option)) == value;
                    check(offered, key + ": the choice list does not offer the default");
                } else if (kind != "microphone") {
                    const auto parsed = parse_field(field, display_value(value));
                    check(parsed == value || (blank(parsed) && blank(value)), key + ": " + value.dump() + " reads back as " + parsed.dump());
                    if (kind == "int" || kind == "number")
                        check(value.get<double>() >= field.minimum && value.get<double>() <= field.maximum, key + ": default outside the field's range");
                }
                ++checked;
            }
        }
        check(checked > 40, "the settings table looks empty");

        // Text the field refuses is refused with the key named, never silently changed.
        Field port{"api_port", L"Port", "int", 1, 65535};
        check(parse_field(port, L" 7777 ") == 7777, "surrounding spaces are ignored");
        for (const wchar_t* bad : {L"0", L"70000", L"77.5", L"port", L""}) {
            bool threw = false;
            try { parse_field(port, bad); } catch (const std::exception& e) { threw = std::string(e.what()).starts_with("api_port"); }
            check(threw, "api_port refuses " + utf8(bad));
        }
        Field list{"allowed_languages", L"Allowed languages", "array"};
        check(parse_field(list, display_value(Json{"ru", "en", "auto"})) == Json({"ru", "en", "auto"}), "lists read back");
        check(parse_field(Field{"ollama_model", L"", "nullable"}, L"  ").is_null(), "empty nullable text is null");
        std::cout << "settings: " << checked << " fields ok\n";
        return 0;
    } catch (const std::exception& e) {
        std::cerr << "settings: " << e.what() << '\n';
        return 1;
    }
}
