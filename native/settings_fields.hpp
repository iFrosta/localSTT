#pragma once
#include "common.hpp"
#include <string_view>
#include <vector>

namespace localstt {
// One editable setting on a Settings page. kind: bool, choice, microphone, hotkey, int,
// number, text, nullable (empty text = null) or array (comma-separated strings).
struct Field {
    const char* key; const wchar_t* label; const char* kind;
    double minimum=0, maximum=1e9;
    const wchar_t* options=L"";
    const wchar_t* description=L"";
};
// The fields of every Settings page, in page order (Section in ui.cpp).
const std::vector<std::vector<Field>>& settings_fields();
// How a value appears in a text field, and how that text is read back for the field.
// parse_field throws, naming the key, when the text is not a value the field accepts.
std::wstring display_value(const Json& value);
Json parse_field(const Field& field, std::wstring_view text);
}
