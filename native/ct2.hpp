#pragma once
#include "engine.hpp"
#include "dictionary.hpp"
namespace localstt {
class Ct2Backend {
public:
    // model: a folder under models\ctranslate2 to load instead of the configured "model"
    // (live dictation's own model); empty for the configured one.
    explicit Ct2Backend(Config& config, std::string model = {});
    ~Ct2Backend();
    void load();
    Result transcribe(const std::vector<float>& audio,std::string language,int beam,bool words,std::atomic<bool>* cancel,
                      std::string_view committed_context = {});
    Json health() const;
    Json gpu_info() const;
    // The dictionary's term list, re-encoded whenever dictionary.json changes and kept at
    // the start of every window's prompt, with a Russian lead-in for Russian windows.
    // Returns how many terms fit prompt_term_budget in both forms.
    std::size_t set_initial_prompt(const Dictionary& dictionary);
private:
    struct Impl;std::unique_ptr<Impl> p_;
};
}
