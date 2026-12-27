#include "diarization.hpp"
#include <cmath>
#include <iostream>
#include <stdexcept>

using namespace localstt;
namespace {
void check(bool value, const std::string& description) {
    if (!value) throw std::runtime_error(description);
}
bool close_to(double a, double b, double tolerance) { return std::abs(a - b) <= tolerance; }
// A unit voice pointing mostly along one axis, with a little of a second: alike voices share
// the axis.
std::vector<float> voice(int axis, double other = 0, int second = 0) {
    std::vector<float> v(8, 0.f);
    v[static_cast<size_t>(axis)] = 1;
    v[static_cast<size_t>(second)] += static_cast<float>(other);
    return v;
}
int count(const std::map<int, int>& speakers) {
    int n = 0;
    for (auto [id, s] : speakers) n = std::max(n, s + 1);
    return n;
}

void similarity() {
    check(close_to(cosine_similarity(voice(0), voice(0)), 1, 1e-9), "Same voice");
    check(close_to(cosine_similarity(voice(0), voice(1)), 0, 1e-9), "Different voices");
    check(close_to(cosine_similarity(voice(0), voice(0, 1, 1)), std::sqrt(.5), 1e-6), "In between");
    check(cosine_similarity({}, voice(0)) == 0 && cosine_similarity(voice(0), std::vector<float>(3, 1.f)) == 0, "Nothing to compare");
}

void merging() {
    // One person the clustering split in two (alike voices), and a second person.
    std::vector<VoiceCluster> clusters = {{0, 40, 0, voice(0)}, {1, 30, 5, voice(1)}, {2, 20, 9, voice(0, .3, 2)}};
    auto s = settle_speakers(clusters, false);
    check(count(s) == 2 && s[0] == s[2] && s[0] != s[1], "Alike clusters are one person");
    check(s[0] == 0 && s[1] == 1, "Numbered by first appearance");
    // Below the merge threshold two voices stay apart.
    s = settle_speakers({{0, 40, 0, voice(0)}, {1, 40, 3, voice(0, 2, 1)}}, false); // cos ~ .45
    check(count(s) == 2, "Different enough voices stay two");
    DiarizationTuning loose;
    loose.merge_similarity = .4;
    check(count(settle_speakers({{0, 40, 0, voice(0)}, {1, 40, 3, voice(0, 2, 1)}}, false, loose)) == 1, "The threshold decides");
    // A merge chain: three pieces of one voice end up as one.
    s = settle_speakers({{5, 20, 0, voice(0)}, {6, 20, 2, voice(0, .2, 1)}, {7, 20, 4, voice(0, .2, 2)}}, false);
    check(count(s) == 1 && s[5] == 0 && s[6] == 0 && s[7] == 0, "All pieces of one voice merge");
}

void folding() {
    // A real second person, but with only 5 s of speech: folded into the nearest voice.
    auto s = settle_speakers({{0, 120, 0, voice(0)}, {1, 5, 10, voice(1)}, {2, 60, 20, voice(2, .2, 1)}}, false);
    check(count(s) == 2 && s[1] == s[2] && s[0] == 0, "A small cluster joins the voice it sounds most like");
    // Ten seconds, but under a tenth of all speech.
    s = settle_speakers({{0, 300, 0, voice(0)}, {1, 20, 10, voice(1)}}, false);
    check(count(s) == 1, "Under a tenth of the speech is folded");
    // Enough of both: two people.
    s = settle_speakers({{0, 60, 0, voice(0)}, {1, 30, 10, voice(1)}}, false);
    check(count(s) == 2, "Two real people stay two");
    // A cluster with no voice measured cannot be trusted either.
    s = settle_speakers({{0, 60, 0, voice(0)}, {1, 40, 10, {}}}, false);
    check(count(s) == 1, "A cluster without a voice is folded");
    // A short recording: nobody has enough speech, so one speaker.
    s = settle_speakers({{0, 6, 0, voice(0)}, {1, 5, 3, voice(1)}}, false);
    check(count(s) == 1, "Too little speech for two");
    check(settle_speakers({}, false).empty() && count(settle_speakers({{3, 1, 0, {}}}, false)) == 1, "Empty and single");
}

void fixed_count() {
    // A fixed number keeps what the diarizer gave, only renumbered by first appearance.
    auto s = settle_speakers({{4, 3, 30, voice(0)}, {9, 50, 2, voice(0)}, {1, 40, 10, voice(0)}}, true);
    check(count(s) == 3 && s[9] == 0 && s[1] == 1 && s[4] == 2, "Fixed: all kept, numbered by first appearance");
}

void mapping() {
    // Turns: speaker 7 then 3, settled as 0 and 1; touching turns of one speaker join.
    std::vector<SpeakerTurn> raw = {{0, 4, 7}, {4.02, 6, 7}, {6.5, 10, 3}, {11, 12, 7}};
    auto turns = relabel(raw, {{7, 0}, {3, 1}});
    check(turns.size() == 3 && close_to(turns[0].end, 6, 1e-9) && turns[1].speaker == 1 && turns[2].speaker == 0, "Relabelled and joined");
    std::vector<Segment> segments = {{1, 0.5, 3, L"раз"}, {1, 5, 8, L"два"}, {1, 8.5, 9.5, L"три"}, {1, 10.4, 10.9, L"четыре"}, {1, 20, 21, L"пять"}};
    assign_speakers(segments, turns, 1);
    check(segments[0].speaker == 1 && segments[2].speaker == 2, "Inside one turn");
    check(segments[1].speaker == 2, "Across a change: the larger overlap wins (1.5 s against 1 s)");
    check(segments[3].speaker == 1 && segments[4].speaker == 1, "No overlap: the nearest turn");
    assign_speakers(segments, {}, 1);
    check(segments[1].speaker == 1, "No turns: the other side as one");
}

void regions() {
    std::vector<Segment> segments = {{1, 10, 12, L"a"}, {1, 12.4, 13, L"b"}, {1, 30, 31, L"c"}, {1, 59.9, 61, L"d"}};
    auto map = speech_regions(segments, 60);
    // 9.7-13.3 joins a and b; c is 29.7-31.3; d is cut at the end of the file.
    check(map.pieces.size() == 3, "Padded segments join: " + std::to_string(map.pieces.size()));
    check(close_to(map.pieces[0].source, 9.7, 1e-9) && close_to(map.pieces[0].length, 3.6, 1e-9) && map.pieces[0].joined == 0, "First piece");
    check(close_to(map.pieces[1].joined, 3.8, 1e-9) && close_to(map.pieces[2].length, .4, 1e-9), "A gap between pieces; the end is clipped");
    check(close_to(map.joined_length(), 3.6 + .2 + 1.6 + .2 + .4, 1e-9), "Joined length");
    // A turn that spans the gap between pieces maps back to both, at their source times.
    auto back = map.to_source({{1, 4.5, 2}});
    check(back.size() == 2 && close_to(back[0].start, 10.7, 1e-9) && close_to(back[0].end, 13.3, 1e-9), "Back into the first piece");
    check(close_to(back[1].start, 29.7, 1e-9) && close_to(back[1].end, 30.4, 1e-9) && back[1].speaker == 2, "And into the second");
    check(close_to(map.to_joined(11), 1.3, 1e-9) && close_to(map.to_joined(30), 4.1, 1e-9), "Into the joined signal");
    check(close_to(map.to_joined(20), 3.6, 1e-9) && close_to(map.to_joined(29), 3.8, 1e-9), "Outside a piece: its nearest edge");
    check(speech_regions({}, 10).pieces.empty() && speech_regions({}, 10).joined_length() == 0, "No speech");
}

void votes() {
    const std::vector<std::vector<float>> voices = {voice(0), voice(1)};
    // A sentence that clearly sounds like the other voice moves to it.
    check(closer_voice(voice(1, .2, 0), voices, 0) == 1, "Clearly the other voice");
    check(closer_voice(voice(0, .2, 1), voices, 0) == 0, "Already the right voice");
    // In between, or like neither, it stays where the turns put it.
    check(closer_voice(voice(0, 1.2, 1), voices, 0) == 0, "Not clearly closer (margin)");
    check(closer_voice(voice(2, .5, 1), voices, 0) == 0, "Like nobody (floor)");
    check(closer_voice(voice(1), voices, 5) == 5 && closer_voice({}, voices, 1) == 1, "Out of range, or no sound");
}

void labels() {
    auto one = speaker_labels(L"Я", L"Собеседник", 1);
    check(one.size() == 2 && one[1] == L"Собеседник", "One other speaker keeps the plain label");
    auto three = speaker_labels(L"Я", L"Собеседник", 3);
    check(three.size() == 4 && three[0] == L"Я" && three[1] == L"Собеседник 1" && three[3] == L"Собеседник 3", "Numbered from 1");
    check(speaker_labels(L"Me", L"Them", 0).size() == 2, "Zero is one");
    check(remote_speakers_setting("auto") == 0 && remote_speakers_setting("1") == 1 && remote_speakers_setting("4") == 4, "Setting values");
    check(remote_speakers_setting("5") == 0 && remote_speakers_setting("") == 0 && remote_speakers_setting("12") == 0, "Unknown values guess");
}

void missing_runtime() {
    // Without the DLL beside it the diarizer says so; the caller then keeps one speaker.
    bool threw = false;
    try { diarize(std::vector<float>(16000, 0.f), 0, std::filesystem::temp_directory_path() / L"localstt-no-diarizer"); }
    catch (const std::exception& e) { threw = std::string(e.what()).find("not installed") != std::string::npos; }
    check(threw, "A missing diarizer is reported");
    check(diarize({}, 0, L"C:\\nowhere").turns.empty(), "No audio needs no diarizer");
}
}

int main() {
    try {
        similarity();
        merging();
        folding();
        fixed_count();
        mapping();
        regions();
        votes();
        labels();
        missing_runtime();
        std::cout << "Diarization clustering, mapping and label tests passed\n";
        return 0;
    } catch (const std::exception& error) {
        std::cerr << error.what() << '\n';
        return 1;
    }
}
