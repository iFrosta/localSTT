#pragma once
// Who among the other participants of a conversation is speaking: speaker diarization of the
// computer's track. The microphone is always you, so only the computer's track is diarized.
//
// The diarizer (sherpa-onnx: pyannote segmentation 3.0, then CAM++ voice embeddings, CPU) is
// loaded at run time from the application folder. When it is missing or fails, the other side
// stays one speaker; the transcript never depends on it.
//
// In Auto the number of people is guessed, and the guess leans to fewer: one person split in
// two is worse than two people under one name. Clusters whose voices are alike are merged,
// and a cluster with little speech is folded into the one it sounds most like.
#include "conversation.hpp"
#include <atomic>
#include <filesystem>
#include <map>
#include <string>
#include <vector>

namespace localstt {

// A stretch of the computer's track and who the diarizer heard in it.
struct SpeakerTurn { double start = 0, end = 0; int speaker = 0; };

// One cluster the diarizer found: its id, seconds of speech, when it first spoke and the mean
// of its voice embeddings (unit length; empty when none could be computed).
struct VoiceCluster { int id = 0; double seconds = 0, first = 0; std::vector<float> centroid; };

struct DiarizationTuning {
    double merge_similarity = .55; // Clusters at least this alike are one person.
    double min_seconds = 9;        // A cluster with less speech than this is folded...
    double min_share = .1;         // ...and so is one with less than this share of all speech.
};

double cosine_similarity(const std::vector<float>& a, const std::vector<float>& b);

// Diarizer id -> speaker 0..n-1, numbered in order of first appearance. Auto merges alike
// clusters, folds small ones and so prefers fewer speakers; fixed only renumbers.
std::map<int, int> settle_speakers(std::vector<VoiceCluster> clusters, bool fixed, const DiarizationTuning& tuning = {});

// Turns with their settled speakers; touching turns of one speaker become one.
std::vector<SpeakerTurn> relabel(const std::vector<SpeakerTurn>& turns, const std::map<int, int>& speakers);

// Gives each segment `first + speaker` of the turn that overlaps it most. A segment that no
// turn overlaps takes the nearest turn's speaker. No turns: every segment gets `first`.
void assign_speakers(std::vector<Segment>& segments, const std::vector<SpeakerTurn>& turns, int first);

// Only where the other side speaks is diarized: the segments, padded and joined into one
// shorter signal with a short silence between pieces. This maps the joined times back.
struct SpeechMap {
    struct Piece { double source = 0, joined = 0, length = 0; };
    std::vector<Piece> pieces;
    double joined_length() const;
    std::vector<SpeakerTurn> to_source(const std::vector<SpeakerTurn>& joined) const;
    double to_joined(double source) const; // A time inside a piece; others go to the nearest piece edge.
};
SpeechMap speech_regions(const std::vector<Segment>& segments, double total, double pad = .3, double gap = .2);

// Labels by speaker: you, then the other side, numbered when there is more than one.
std::vector<std::wstring> speaker_labels(const std::wstring& me, const std::wstring& other, int remote);

// Which voice a sentence sounds like: another speaker only when clearly closer than the
// current one (by `margin`) and alike enough to be that person (`floor`); else `current`.
int closer_voice(const std::vector<float>& sound, const std::vector<std::vector<float>>& voices, int current, double margin = .15, double floor = .5);

// "auto" or "0" -> 0 (guess); "1".."4" -> that many; anything else -> 0.
int remote_speakers_setting(const std::string& value);

struct Diarization {
    std::vector<SpeakerTurn> turns; // Settled speakers, 0-based.
    int speakers = 1, found = 1;    // After settling, and what the clustering found.
    double seconds = 0, cpu_seconds = 0; // Processing time, and CPU time on all threads.
    std::vector<int> votes;         // Per sentence: the speaker its own sound points to, or -1.
};
// Diarizes 16 kHz mono audio. remote: 0 guesses the number, n forces n. root holds
// sherpa-onnx-c-api.dll and models/diarization. sentences (start, end in the audio) get a
// vote each when there is more than one speaker. Throws when the diarizer is missing or fails.
Diarization diarize(const std::vector<float>& audio, int remote, const std::filesystem::path& root, const std::vector<std::pair<double, double>>& sentences = {}, const std::atomic<bool>* cancel = nullptr);

}
