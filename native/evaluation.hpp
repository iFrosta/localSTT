#pragma once
#include "common.hpp"
#include <optional>
#include <string>
#include <vector>

namespace localstt {
// The evaluation set: the audio of recent dictations with what was recognised, kept in
// %APPDATA%\LocalSTT\eval so that models and settings can be compared on the user's own
// speech (eval_benchmark.py). Per recording, sharing one id (its local time, so names
// sort by age):
//   <id>.wav      16 kHz mono 16-bit PCM, exactly what recognition was given
//   <id>.json     recognised text, model and settings
//   <id>.ref.txt  the correct text, once the user has checked it (Settings -> Evaluation)
// Unchecked recordings beyond `keep` are deleted, oldest first. Checked ones are the
// point of the set and stay until the user deletes them.
struct EvalRecording {
    std::string id;
    Json info;
    std::optional<std::wstring> reference;
    fs::path audio;
};

fs::path evaluation_dir(const fs::path& state_dir);
// Writes one recording and prunes the set. Returns its id.
std::string save_evaluation(const fs::path& dir, const std::vector<float>& audio_16k, Json info, int keep);
// Newest first.
std::vector<EvalRecording> list_evaluations(const fs::path& dir);
void set_evaluation_reference(const fs::path& dir, const std::string& id, std::wstring_view text);
void delete_evaluation(const fs::path& dir, const std::string& id);
// Deletes unchecked recordings beyond `keep`; returns how many went.
std::size_t prune_evaluations(const fs::path& dir, int keep);
// 16 kHz mono float samples as a 16-bit PCM WAV file.
void write_wav(const fs::path& path, const std::vector<float>& samples, int sample_rate = 16000);
}
