#include "common.hpp"
#include "engine.hpp"
#include "platform.hpp"
#include "commands.hpp"
#include "ui.hpp"
#include "hotkeys.hpp"
#include "updates.hpp"
#include "evaluation.hpp"
#include "diarization.hpp"
#include "glow.hpp"
#include "recordings.hpp"
#include "cancelled.hpp"
#include "vendor/httplib.h"
#include <shellapi.h>
#include <shlobj.h>
#include <thread>
#include <future>
#include <atomic>
#include <fstream>
#include <iostream>
#include <array>
#include <algorithm>
#include <condition_variable>
#include <deque>
using namespace localstt;
using namespace std::chrono_literals;
namespace {
std::array<std::atomic<bool>,256> keys{},chord_keys{}; std::array<bool,256> swallowed{},captured{}; std::atomic<bool> cancel_requested=false,conversation_requested=false;
// The keys that asked for the cancel, for the log. Written by the hook, read by tick(): both on the UI thread.
std::string cancel_keys;
// Whether the conversation chord was complete at the last key event: one press, one toggle.
bool conversation_held=false;
bool is_modifier(unsigned vk){return vk==VK_CONTROL||vk==VK_LCONTROL||vk==VK_RCONTROL||vk==VK_SHIFT||vk==VK_LSHIFT||vk==VK_RSHIFT||vk==VK_MENU||vk==VK_LMENU||vk==VK_RMENU;}
// Read by the hook and tick(), which both run on the UI thread; delivery workers only
// read chord_keys.
Bindings bindings;
KeyChord held(){KeyChord result;for(unsigned i=0;i<keys.size();++i)if(keys[i])if(auto name=key_name(i))result.insert(*name);return result;}
// Delivery waits for these: typing while a chord key is still down would mix the two.
bool chord_held(){for(size_t i=0;i<keys.size();++i)if(keys[i]&&chord_keys[i])return true;return false;}
LRESULT CALLBACK keyboard(int code,WPARAM wp,LPARAM lp){
    if(code==HC_ACTION){auto* k=reinterpret_cast<KBDLLHOOKSTRUCT*>(lp);
        // Only LocalSTT's own SendInput is skipped, as localstt does it: injected input
        // from other tools (remappers, remote desktop) can still use the hotkeys.
        const bool own=(k->flags&LLKHF_INJECTED)&&k->dwExtraInfo==input_marker;
        if(!own&&k->vkCode<keys.size()){
        const auto vk=k->vkCode;bool down=wp==WM_KEYDOWN||wp==WM_SYSKEYDOWN;bool was_down=keys[vk];keys[vk]=down;
        // A settings field is recording a chord: the keys are its, not ours or the
        // focused window's. Releases are swallowed only for presses that were.
        HWND recorder=capture_window();
        if(!down&&captured[vk]){captured[vk]=false;if(recorder)PostMessageW(recorder,capture_message,vk,0);return 1;}
        if(recorder&&GetForegroundWindow()==GetAncestor(recorder,GA_ROOT)){PostMessageW(recorder,capture_message,vk,down);if(down){captured[vk]=true;return 1;}}
        else if(!recorder){
            if(down&&!was_down&&bindings.cancel_press(held(),key_name(vk))){cancel_requested=true;cancel_keys=chord_label(held());}
            // The conversation chord toggles once per press. The key that completes it is kept
            // from the focused window, so Ctrl+Alt+Shift+R does not also reach the app.
            const bool conversation=bindings.toggles_conversation(held()),completes=conversation&&!conversation_held&&down&&!was_down;conversation_held=conversation;
            if(completes)conversation_requested=true;
            // Win completing a binding must not reach the shell, or releasing it opens Start.
            if(vk==VK_LWIN||vk==VK_RWIN){if(down){if(!was_down){auto keys_held=held();auto mode=bindings.match(keys_held);swallowed[vk]=completes;if(mode)for(auto& [name,chord]:bindings.modes)if(name==*mode)swallowed[vk]=swallowed[vk]||chord.contains("win");}if(swallowed[vk])return 1;}else{bool suppress=swallowed[vk];swallowed[vk]=false;if(suppress)return 1;}}
            else if(!is_modifier(vk)){if(down){if(completes)swallowed[vk]=true;if(swallowed[vk])return 1;}else if(swallowed[vk]){swallowed[vk]=false;return 1;}}
        }
    }}return CallNextHookEx(nullptr,code,wp,lp);
}
// A live window from samples just captured, with how long the speaker has been silent at the
// end of what has been heard so far (the pause flag is LiveDictation::pause_seconds of it).
AudioWindow live_window(std::vector<float> samples,bool reached_tail,double silence_rms){
    const double silence=reached_tail?tail_silence(samples.data(),samples.size(),silence_rms,LiveDictation::long_pause_seconds+.1):0;
    return {std::move(samples),16000,silence>=LiveDictation::pause_seconds,reached_tail,silence,silence_rms};
}
struct LiveStats{double processing=0;int decodes=0;Json metadata;};
// Recognition for live dictation, shared by the tray session and --simulate-live so that the
// simulation measures what the app runs. The committed text is the decoder's context, and a
// language detected once stays for the rest of the dictation.
void live_recognition(LiveIO& io,Service& service,LiveDictation& live,std::string language,std::atomic<bool>* cancel,std::shared_ptr<LiveStats> stats){
    auto chosen=std::make_shared<std::string>(std::move(language));
    io.recognize=[&service,&live,cancel,stats,chosen](const AudioWindow& a){
        const auto& committed=live.text();size_t begin=committed.size()>2000?committed.size()-2000:0;
        if(begin<committed.size()&&committed[begin]>=0xDC00&&committed[begin]<=0xDFFF)++begin;
        auto context=utf8(std::wstring_view(committed).substr(begin));auto& language=*chosen;
        auto r=service.transcribe(a.mono,language,LiveDictation::beam,true,false,cancel,context,true);
        if((language.empty()||language=="auto")&&!r.hypothesis.text.empty())language=r.json.value("language",language);
        stats->processing+=r.json.value("processing_time",0.0);++stats->decodes;stats->metadata=r.json;return r.hypothesis;
    };
    io.correct=[&service](std::wstring text){return service.engine.correct(std::move(text));};
}
// Typing waits until every modifier and hotkey key is up (at most 2 s): a character typed
// while Ctrl, Alt or Win is still held becomes a shortcut. False if they stayed down.
bool keys_released(std::atomic<bool>* cancelled){for(int i=0;i<100&&(modifiers_down()||chord_held());++i){if(cancelled&&*cancelled)return false;Sleep(20);}return !modifiers_down()&&!chord_held();}
// Types the whole text in chunks, as delivery does; returns how much of it went out. Shared by
// dictation delivery and localstt-cli --type, which tests typing into a window.
size_t type_all(Target target,std::wstring_view text,const Json& cfg,std::atomic<bool>* cancelled,size_t burst=128){
    size_t pos=0;while(pos<text.size()&&(!cancelled||!cancelled->load())){auto n=std::min(size_t(512),text.size()-pos);if(n&&text[pos+n-1]>=0xd800&&text[pos+n-1]<=0xdbff&&pos+n<text.size())++n;auto count=type_text(target,text.substr(pos,n),cfg.value("typewrite_interval_seconds",.001),burst);pos+=count;if(count<n)break;}
    return pos;
}
// A long recording, a piece at a time (five minutes by default), each piece ending in the
// quietest half second near its end and decoded with the text so far as context. Dictation can
// run between pieces. channel: 0 or 1 for one track of a stereo recording, -1 for the downmix.
// With words set, each piece's text also becomes timed segments of `speaker`.
struct LongTranscript{std::wstring text;std::vector<Segment> segments;int pieces=0;double processing=0;};
size_t pieces_in(unsigned long long frames,double piece_seconds){const auto piece=static_cast<unsigned long long>(std::max(10.0,piece_seconds)*conversation_rate);return static_cast<size_t>(std::max<unsigned long long>(1,(frames+piece-1)/piece));}
LongTranscript transcribe_long(Service& service,const fs::path& wav,const Json& cfg,std::atomic<bool>* cancel,std::atomic<int>* done=nullptr,double piece_seconds=300,int channel=-1,bool words=false,int speaker=0){
    const auto total=wav_shape(wav).frames;const size_t piece=static_cast<size_t>(std::max(10.0,piece_seconds)*conversation_rate),search=std::min(piece/2,size_t(30*conversation_rate));
    LongTranscript out;unsigned long long position=0;
    while(position<total&&!(cancel&&*cancel)){
        auto audio=read_wav(wav,position,static_cast<size_t>(std::min<unsigned long long>(total-position,piece)),channel);if(audio.empty())break;
        if(position+audio.size()<total)audio.resize(quiet_cut(audio.data(),audio.size(),piece-search,piece));
        const double offset=double(position)/conversation_rate;
        position+=audio.size();normalize_peak(audio,cfg.value("input_normalize_peak",.35),cfg.value("input_max_gain",25.0));
        size_t from=out.text.size()>1000?out.text.size()-1000:0;if(from<out.text.size()&&out.text[from]>=0xDC00&&out.text[from]<=0xDFFF)++from;
        auto r=service.transcribe(audio,cfg.value("language","auto"),0,words,false,cancel,utf8(std::wstring_view(out.text).substr(from)));
        if(cancel&&*cancel)break;r.finalize_text();out.processing+=r.json.value("processing_time",0.0);
        if(!r.hypothesis.text.empty()){if(!out.text.empty())out.text+=L' ';out.text+=r.hypothesis.text;
            if(words){
                // The word alignment should carry the whole text; if it lost a good part of it,
                // the piece's text stays in one segment rather than losing words.
                auto timed=segments_from_words(r.hypothesis.words,speaker,offset);size_t aligned=0;for(const auto& t:timed)aligned+=word_count(t.text);
                if(aligned*10>=word_count(r.hypothesis.text)*9)out.segments.insert(out.segments.end(),timed.begin(),timed.end());
                else{const double begin=r.hypothesis.words.empty()?offset:offset+r.hypothesis.words.front().start;out.segments.push_back({speaker,begin,std::max(begin,offset+double(audio.size())/conversation_rate),r.hypothesis.text});
                    log("conversation: word times covered "+std::to_string(aligned)+" of "+std::to_string(word_count(r.hypothesis.text))+" words; the piece stays one segment");}
            }}
        ++out.pieces;if(done)++*done;
    }
    return out;
}
// A conversation recording to text. A stereo recording (left the microphone, right the computer)
// with speaker labels on is transcribed track by track and merged into a dialogue; the
// microphone's echo of the other side is dropped and the other side's voices are told apart.
// Otherwise both are transcribed together, as one block. A failed track does not lose the
// other: its error is returned in `partial`.
struct ConversationText{std::wstring saved,pasted;int pieces=0;double processing=0;size_t turns=0,echoes=0;std::string partial;Json tracks=Json::array();int remote_speakers=1;std::string diarization;double diarization_seconds=0,diarization_cpu_seconds=0,remote_speech_seconds=0;};
ConversationText transcribe_conversation_file(Service& service,const fs::path& wav,const Json& cfg,std::atomic<bool>* cancel,std::atomic<int>* done=nullptr,std::atomic<int>* total=nullptr,double piece_seconds=300){
    const auto shape=wav_shape(wav);ConversationText out;
    if(!cfg.value("conversation_speaker_labels",true)||shape.channels!=2){
        if(total)*total=static_cast<int>(pieces_in(shape.frames,piece_seconds));
        auto r=transcribe_long(service,wav,cfg,cancel,done,piece_seconds);out.saved=out.pasted=r.text;out.pieces=r.pieces;out.processing=r.processing;return out;
    }
    if(total)*total=static_cast<int>(2*pieces_in(shape.frames,piece_seconds));
    LongTranscript tracks[2];std::string errors[2];const char* names[2]={"microphone","computer sound"};
    for(int i=0;i<2;++i){try{tracks[i]=transcribe_long(service,wav,cfg,cancel,done,piece_seconds,i,true,i);}catch(const std::exception&e){errors[i]=e.what();log(std::string("conversation: the ")+names[i]+" track failed: "+e.what());}if(cancel&&*cancel)return out;}
    if(!errors[0].empty()&&!errors[1].empty())throw std::runtime_error(errors[0]);
    for(int i=0;i<2;++i)if(!errors[i].empty())out.partial=std::string("the ")+names[i]+" track was not transcribed ("+errors[i]+")";
    // Echo needs both levels over a span; read from the file only for segments that need it.
    TrackLevels levels=[&](double from,double to){const auto first=static_cast<unsigned long long>(std::max(0.0,from)*conversation_rate);const auto count=static_cast<size_t>(std::max(0.0,to-from)*conversation_rate);
        auto rms=[&](int channel){auto x=read_wav(wav,first,count,channel);double sum=0;for(float v:x)sum+=double(v)*v;return x.empty()?0.0:std::sqrt(sum/x.size());};return std::pair{rms(0),rms(1)};};
    // The other side, told apart by voice. Only where it speaks is diarized, joined into one
    // shorter signal; without the diarizer, or when it fails, the other side is one speaker.
    const int wanted=remote_speakers_setting(cfg.value("conversation_remote_speakers",std::string("auto")));
    if(wanted==1)out.diarization="off";
    else if(errors[1].empty()&&!tracks[1].segments.empty())try{
        const auto map=speech_regions(tracks[1].segments,double(shape.frames)/conversation_rate);
        std::vector<float> joined(static_cast<size_t>(map.joined_length()*conversation_rate)+1,0.f);
        for(const auto& p:map.pieces){const auto at=std::min(joined.size(),static_cast<size_t>(p.joined*conversation_rate));auto x=read_wav(wav,static_cast<unsigned long long>(p.source*conversation_rate),static_cast<size_t>(p.length*conversation_rate),1);std::copy_n(x.begin(),std::min(x.size(),joined.size()-at),joined.begin()+static_cast<std::ptrdiff_t>(at));}
        std::vector<std::pair<double,double>> sentences;for(const auto& g:tracks[1].segments)sentences.push_back({map.to_joined(g.start),map.to_joined(g.end)});
        const auto d=diarize(joined,wanted,executable_dir(),sentences,cancel);
        // By overlap with the diarizer's turns, then by each sentence's own sound where it is
        // clearly another of the voices.
        assign_speakers(tracks[1].segments,map.to_source(d.turns),1);
        for(size_t i=0;i<d.votes.size()&&i<tracks[1].segments.size();++i)if(d.votes[i]>=0)tracks[1].segments[i].speaker=1+d.votes[i];
        out.remote_speakers=std::max(1,d.speakers);out.diarization_seconds=d.seconds;out.diarization_cpu_seconds=d.cpu_seconds;out.remote_speech_seconds=map.joined_length();
        out.diarization=wanted?"fixed at "+std::to_string(wanted):"auto: found "+std::to_string(d.found)+", kept "+std::to_string(out.remote_speakers);
        log("conversation: other participants "+out.diarization+" ("+std::to_string(map.joined_length())+" s of speech in "+std::to_string(d.seconds)+" s)");
    }catch(const std::exception&e){
        out.remote_speakers=1;for(auto& g:tracks[1].segments)g.speaker=1;out.diarization=std::string("not used: ")+e.what();
        log("conversation: speakers on the computer's side not told apart: "+std::string(e.what()));
    }
    if(cancel&&*cancel)return out;
    for(int i=0;i<2;++i){Json rows=Json::array();for(const auto& g:tracks[i].segments)rows.push_back({{"start",g.start},{"end",g.end},{"speaker",g.speaker},{"text",utf8(g.text)}});out.tracks.push_back({{"track",names[i]},{"segments",rows},{"text",utf8(tracks[i].text)}});}
    auto mine=drop_echo(tracks[0].segments,tracks[1].segments,levels,&out.echoes);
    auto turns=merge_dialogue(std::move(mine),tracks[1].segments);
    for(auto& turn:turns)turn.text=normalize_ellipses(service.engine.correct(turn.text));
    std::erase_if(turns,[](const Segment& t){return trim(t.text).empty();});
    auto label=[&](const char* key,const wchar_t* fallback){auto text=trim(wide(cfg.value(key,std::string())));return text.empty()?std::wstring(fallback):text;};
    const auto labels=speaker_labels(label("conversation_label_me",L"Я"),label("conversation_label_other",L"Собеседник"),out.remote_speakers);
    out.saved=format_dialogue(turns,labels,true);out.pasted=format_dialogue(turns,labels,false);out.turns=turns.size();
    out.pieces=tracks[0].pieces+tracks[1].pieces;out.processing=tracks[0].processing+tracks[1].processing;
    if(out.echoes)log("conversation: dropped "+std::to_string(out.echoes)+" microphone segments that repeated the other side");
    return out;
}
class Api {
    httplib::Server server_;std::thread thread_;Service& service_;std::atomic<bool>& ready_;
public:
    Api(Service& s,std::atomic<bool>& ready):service_(s),ready_(ready){
        server_.set_payload_max_length(128*1024*1024);server_.set_read_timeout(30);server_.set_write_timeout(30);
        server_.new_task_queue=[](){return new httplib::ThreadPool(3);};
        server_.Get("/health",[this](const auto&,auto& res){if(!ready_){res.status=503;res.set_content(Json({{"status","loading"},{"python_required",false}}).dump(),"application/json");return;}res.set_content(service_.engine.health().dump(),"application/json");});
        server_.Get("/metrics",[this](const auto&,auto& res){res.set_content(service_.metrics().dump(),"application/json");});
        server_.Post("/v1/audio/transcriptions",[this](const httplib::Request& req,httplib::Response& res){
            auto error=[&](int status,std::string msg){res.status=status;res.set_content(Json({{"error",msg}}).dump(),"application/json");};
            if(!ready_){error(503,"Model is not ready");return;}
            auto field=[&](const char* name,std::string fallback=""){return req.has_file(name)?req.get_file_value(name).content:req.has_param(name)?req.get_param_value(name):fallback;};
            auto format=field("response_format","json");if(format!="json"&&format!="text"){error(400,"unsupported response_format: "+format);return;}
            if(!req.has_file("file")){error(422,"Missing audio file");return;}
            auto file=req.get_file_value("file");if(file.content.empty()){error(400,"Empty audio file");return;}
            wchar_t dir[MAX_PATH],tmp[MAX_PATH];if(!GetTempPathW(MAX_PATH,dir)||!GetTempFileNameW(dir,L"lst",0,tmp)){error(500,"Cannot create temporary audio file");return;}
            struct Temp{fs::path p;~Temp(){std::error_code ec;fs::remove(p,ec);}} temp{tmp};
            try{ {std::ofstream f(temp.p,std::ios::binary|std::ios::trunc);f.write(file.content.data(),file.content.size());if(!f)throw std::runtime_error("Cannot save upload");}
                auto audio=decode_audio(temp.p);if(audio.empty()){error(400,"Audio contains no samples");return;}
                auto r=service_.transcribe(audio,field("language"));
                res.set_content(format=="text"?r.json["text"].get<std::string>():r.json.dump(),format=="text"?"text/plain; charset=utf-8":"application/json");
            }catch(const std::exception&e){error(400,e.what());}
        });
        server_.set_exception_handler([](const auto&,auto& res,std::exception_ptr e){try{if(e)std::rethrow_exception(e);}catch(const std::exception& ex){log(ex.what());}res.status=500;res.set_content("{\"error\":\"Internal service error\"}","application/json");});
    }
    bool start(const Json& cfg){if(!server_.bind_to_port(cfg.value("api_host","127.0.0.1"),cfg.value("api_port",7777)))return false;thread_=std::thread([this]{server_.listen_after_bind();});return true;}
    ~Api(){server_.stop();if(thread_.joinable())thread_.join();}
};
// One dictation, cleanup or command: its recording, then its turn at transcription and
// delivery. Recordings never wait for one another; their turns come in recording order.
struct Session {
    Recorder recorder;std::atomic<bool> stop=false,cancel=false,done=false,processing=false;std::atomic<Phase> phase=Phase::recording;std::uint64_t ticket=0;std::mutex mutex;std::condition_variable changed;
    std::unique_ptr<LiveDictation> live=std::make_unique<LiveDictation>();std::thread worker;Target target;Json config;std::string mode;bool focus_lost=false,mode_ready=false;
    // A cancelled recording being recovered from the tray: its audio instead of the recorder's.
    std::optional<CancelledSlot::Taken> recovered;bool delivered=false;
    ~Session(){if(worker.joinable())worker.join();}
    void finish(bool cancelled){if(cancelled)cancel=true;recorder.stop();{std::lock_guard lock(mutex);stop=true;}if(live){if(cancelled)live->cancel();else live->stop();}changed.notify_all();}
};
// A conversation recording: captured until it is stopped, then transcribed whole in the
// background while dictation stays available.
struct Conversation {
    ConversationRecorder recorder;fs::path wav,text;Json config;Target target;double seconds=0;std::thread worker;
    std::atomic<bool> transcribing=false,done=false,cancel=false;std::atomic<int> piece=0,pieces=0;
    ~Conversation(){cancel=true;recorder.stop();if(worker.joinable())worker.join();}
};
class App {
    Config& cfg_;Service service_;Commands commands_;std::atomic<bool> ready_=false;Api api_;Ui ui_;
    // session_ is the recording being made, if any; finishing_ the earlier ones still being
    // transcribed, cleaned up or delivered, oldest first. Both only on the UI thread.
    std::shared_ptr<Session> session_;std::deque<std::shared_ptr<Session>> finishing_;TurnQueue turns_;std::shared_ptr<Conversation> conversation_;std::future<void> init_,maintenance_;std::atomic<bool> quitting_=false;
    std::mutex status_mutex_,text_mutex_;Json status_={{"state","loading"},{"ready",false}};std::wstring last_;
    std::unique_ptr<Glow> glow_;double glow_failure_until_=0;
    // The last cancelled recording, kept for the tray's "Transcribe the cancelled recording".
    CancelledSlot cancelled_{cfg_.state_dir/L"cancelled"};double cancelled_checked_=0;
    ChordTracker chords_;std::optional<Release> update_;bool bindings_logged_=false;const std::chrono::steady_clock::time_point began_=std::chrono::steady_clock::now();
    bool pending_=false;std::string pending_mode_;Target pending_target_{};bool restart_=false;
    std::chrono::steady_clock::time_point history_pruned_{};std::optional<std::string> history_keep_;
    // Dictation history older than history_keep is deleted on the first tick, hourly after
    // that, and as soon as the setting changes. It runs whether history is on or off, so
    // rows kept while it was on still expire. A few kilobytes of reading once an hour.
    void prune_old_history(const Json& cfg){
        auto keep=cfg.value("history_keep",std::string("7d"));auto now=std::chrono::steady_clock::now();
        if(history_keep_==keep&&now-history_pruned_<std::chrono::hours(1))return;
        history_keep_=keep;history_pruned_=now;
        try{auto days=history_keep_days(cfg);if(!days)return;auto cutoff=history_cutoff(*days);auto r=prune_history(cfg_.state_dir/L"history.jsonl",cutoff);
            if(r.removed){log("History: deleted "+std::to_string(r.removed)+" entries ("+std::to_string(r.bytes)+" bytes) older than "+cutoff+", kept "+std::to_string(r.kept));ui_.refresh_settings();}
        }catch(const std::exception&e){log(std::string("History cleanup: ")+e.what());}
    }
    void state(std::string value){std::lock_guard lock(status_mutex_);status_["state"]=value;status_["ready"]=ready_.load();}
    // Windows already writes "LocalSTT" across the top of the toast, so a title would
    // only repeat it. Errors keep one, because it changes how the line below is read.
    void notify(std::string text){ui_.notify("",std::move(text));}
    void notify_error(std::string text){ui_.notify("Error",std::move(text));}
    void check_updates(bool forced){
        auto cfg=cfg_.snapshot();
        if(!forced&&(!cfg.value("update_check_enabled",true)||!check_due(cfg,cfg_.state_dir,unix_now())))return;
        auto release=check_for_update(cfg,cfg_.state_dir);
        {std::lock_guard lock(status_mutex_);if(release)status_["update"]={{"version",release->version},{"url",release->url},{"published",release->published},{"label",release->label()}};else if(forced)status_.erase("update");}
        // Only the automatic check announces itself; "Check now" answers in Settings.
        if(release&&!forced)notify(release->label()+". Open the tray menu to get it.");
    }
    static JobView view(const Session& s){return {s.done?Phase::done:s.phase.load(),s.stop.load(),s.cancel.load(),s.mode};}
    bool recording_now() const{return session_&&is_recording(view(*session_));}
    // A stopped or cancelled recording steps aside at once, so the next press can start a new
    // one while it is transcribed; finished ones are joined.
    void retire(){
        if(session_&&!is_recording(view(*session_))){finishing_.push_back(std::move(session_));session_.reset();}
        std::erase_if(finishing_,[](const std::shared_ptr<Session>& s){if(!s->done)return false;if(s->worker.joinable())s->worker.join();return true;});
    }
    std::string dictation_state_now() const{
        std::optional<JobView> active;if(session_)active=view(*session_);std::vector<JobView> behind;for(const auto& s:finishing_)behind.push_back(view(*s));
        return dictation_state(active,behind);
    }
    double seconds_since_start() const{return std::chrono::duration<double>(std::chrono::steady_clock::now()-began_).count();}
    // The edge glow follows the recordings themselves on every tick, so however a recording
    // ends (stopped, cancelled, discarded, failed, auto-stopped) the glow ends with it. It is
    // only created once something is to be shown.
    void update_glow(const Json& cfg){
        const auto choice=choose_glow({cfg.value("glow_enabled",true),cfg.value("glow_conversation",true),recording_now(),conversation_&&!conversation_->done&&!conversation_->transcribing,seconds_since_start(),glow_failure_until_});
        if(!choice.show&&!glow_)return;
        if(!glow_)glow_=std::make_unique<Glow>();
        Glow::Request r;r.show=choice.show;r.peak=choice.peak;r.monitors=cfg.value("glow_monitors",std::string("primary"));r.hide_fullscreen=cfg.value("glow_hide_fullscreen",true);
        r.color=choice.failure?GlowColor{0xe5,0x48,0x4d}:parse_glow_color(cfg.value("glow_color",std::string())).value_or(GlowColor{});
        glow_->update(r);
    }
    // Esc cancels the recording being made; with none, the latest one still being worked on.
    // `by` says what asked for it, for the log.
    void cancel_session(const std::string& by){
        if(recording_now()){const double length=session_->recorder.duration();log(by+" cancels "+session_->mode+" after "+elapsed_label(length));session_->finish(true);notify(length>=kept_min_seconds?"Recording cancelled · kept: transcribe it from the tray menu":"Recording cancelled");return;}
        for(auto it=finishing_.rbegin();it!=finishing_.rend();++it)if(!(*it)->done&&!(*it)->cancel){(*it)->finish(true);log("dictation: "+by+" cancelled it while "+std::string((*it)->phase==Phase::cleanup?"cleaning up":"transcribing"));notify((*it)->recovered||(*it)->recorder.duration()>=kept_min_seconds?"Transcription cancelled · the recording is kept in the tray menu":"Transcription cancelled");return;}
    }
    void log_bindings(const char* headline,const Json& cfg){
        log(std::string(headline)+": "+chord_label(cfg.value("hotkey_dictation",std::string()))+"=dictation, "+chord_label(cfg.value("hotkey_cleanup",std::string()))+"=cleanup, "+chord_label(cfg.value("hotkey_command",std::string()))+"=command; any of them stops the active recording, "+chord_label(bindings.cancel)+" cancels it; "+chord_label(bindings.conversation)+" starts or stops a conversation recording");
    }
    // Conversation recording. conversation_ is only touched on the UI thread (hotkeys, the
    // tray menu, tick and the status the tray reads); the worker owns the transcription.
    Json conversation_status(){
        if(!conversation_||conversation_->done)return nullptr;auto& c=*conversation_;
        if(c.transcribing)return {{"state","transcribing"},{"seconds",c.seconds},{"piece",c.piece.load()},{"pieces",c.pieces.load()}};
        return {{"state","recording"},{"seconds",c.recorder.seconds()}};
    }
    void toggle_conversation(Target target){
        if(conversation_&&conversation_->done)conversation_.reset();
        if(!conversation_){start_conversation();return;}
        if(conversation_->transcribing){notify("The last conversation is still being transcribed");return;}
        stop_conversation(target,"");
    }
    void start_conversation(){
        if(!ready_){notify("Model is not ready yet");return;}
        auto c=std::make_shared<Conversation>();c->config=cfg_.snapshot();
        const auto dir=cfg_.state_dir/L"conversations";std::error_code ec;fs::create_directories(dir,ec);
        // Named after the moment it began; a second one in the same second gets a suffix.
        const auto base=conversation_name(std::time(nullptr));auto name=base;
        for(int i=2;fs::exists(dir/wide(name+".wav"),ec)||fs::exists(dir/wide(name+".txt"),ec);++i)name=base+"-"+std::to_string(i);
        c->wav=dir/wide(name+".wav");c->text=dir/wide(name+".txt");
        try{c->recorder.start(c->config,c->wav);}catch(const std::exception&e){fs::remove(c->wav,ec);log(std::string("conversation: ")+e.what());notify_error(std::string("Conversation not recorded: ")+e.what());return;}
        conversation_=c;log("conversation: recording to "+utf8(c->wav.wstring()));
        const auto chord=parse_chord(c->config.value("hotkey_conversation",std::string()));const auto warning=c->recorder.warning();
        notify((warning.empty()?std::string("Recording the conversation: computer sound and microphone."):warning+".")+(chord.empty()?" Stop it from the tray menu.":" "+chord_label(chord)+" again stops it and pastes the text."));
    }
    // target: where the text is pasted; none (an automatic stop) leaves it on the clipboard only.
    void stop_conversation(Target target,const std::string& reason){
        auto c=conversation_;if(!c||c->transcribing||c->done)return;
        c->recorder.stop();c->seconds=c->recorder.seconds();c->target=target;c->transcribing=true;
        log("conversation: stopped after "+elapsed_label(c->seconds)+(reason.empty()?std::string():" ("+reason+")")+"; "+c->recorder.stats().dump());
        notify((reason.empty()?std::string():reason+". ")+"Transcribing the conversation ("+elapsed_label(c->seconds)+")…");
        // A plain pointer: conversation_ owns it, and its destructor joins this thread.
        c->worker=std::thread([this,conversation=c.get()]{transcribe_conversation(*conversation);conversation->done=true;});
    }
    void discard_conversation(){
        auto c=conversation_;if(!c||c->transcribing||c->done)return;
        c->recorder.stop();std::error_code ec;fs::remove(c->wav,ec);c->done=true;
        log("conversation: discarded after "+elapsed_label(c->recorder.seconds()));notify("Conversation recording discarded");
    }
    void transcribe_conversation(Conversation& c){
        const auto& cfg=c.config;const auto where=utf8(c.wav.wstring());
        try{
            const auto result=transcribe_conversation_file(service_,c.wav,cfg,&c.cancel,&c.piece,&c.pieces);const auto& text=result.pasted;
            if(c.cancel){log("conversation: transcription interrupted; the recording is kept in "+where);return;}
            log("conversation: "+std::to_string(result.pieces)+" pieces, "+std::to_string(result.turns)+" turns, "+std::to_string(text.size())+" characters, "+std::to_string(result.processing)+" s of recognition");
            if(trim(text).empty()){notify("No speech was recognised in the conversation. The recording is kept in "+where);return;}
            {std::ofstream f(c.text,std::ios::binary|std::ios::trunc);f<<utf8(result.saved);if(!f)throw std::runtime_error("Cannot save "+utf8(c.text.wstring()));}
            remember(text);clipboard_text(text);
            // Pasted only where the recording was stopped, if that window still has focus.
            DWORD owner=0;if(c.target.window)GetWindowThreadProcessId(c.target.window,&owner);
            const bool pasted=c.target.window&&owner!=GetCurrentProcessId()&&keys_released(&c.cancel)&&target_matches(c.target)&&!modifiers_down()&&paste_text(c.target,text,false,0);
            // A track that failed keeps the audio, whatever the setting, so it can be done again.
            if(!result.partial.empty()){notify_error("Conversation partly transcribed: "+result.partial+". The text is "+(pasted?"pasted, ":"")+"copied and saved to "+utf8(c.text.wstring())+"; the recording is kept in "+where);return;}
            if(!cfg.value("conversation_keep_audio",false)){std::error_code ec;fs::remove(c.wav,ec);}
            notify("Conversation transcribed ("+elapsed_label(c.seconds)+"): "+(pasted?"pasted, ":"")+"copied to the clipboard and saved to "+utf8(c.text.wstring()));
        }catch(const std::exception&e){log(std::string("conversation: ")+e.what());notify_error("Conversation not transcribed: "+std::string(e.what())+". The recording is kept in "+where);}
    }
    void remember(std::wstring text){std::lock_guard lock(text_mutex_);last_=std::move(text);std::ofstream f(cfg_.state_dir/L"last-transcript.txt",std::ios::binary|std::ios::trunc);f<<utf8(last_);}
    void deliver(Target target,std::wstring text,const Json& cfg,std::atomic<bool>* cancelled=nullptr){
        keys_released(cancelled);
        if(cancelled&&*cancelled)return;
        bool sent=false;
        // Paste borrows the clipboard and gives the old contents back unless the
        // transcript is meant to stay there; typing touches it only in that case.
        const bool keep=cfg.value("copy_to_clipboard",false);
        if(target_matches(target)&&!modifiers_down()&&!chord_held()){
            if(cfg.value("delivery_method","typewrite")=="paste")sent=paste_text(target,text,!keep,cfg.value("paste_restore_delay_seconds",0.8));
            else {sent=type_all(target,text,cfg,cancelled)==text.size();if(sent&&keep)clipboard_text(text);}
        }
        if(!sent&&(!cancelled||!cancelled->load())){clipboard_text(text);notify("Focus changed or input blocked. Transcript copied to clipboard.");}
    }
    CommandOutcome app_command(const Json& command,const std::string&,Target target){
        auto action=command.value("action","");auto name=command.value("name","");auto value=command.value("value","");
        if(action=="language"){auto allowed=cfg_.snapshot()["allowed_languages"];if(std::find(allowed.begin(),allowed.end(),value)==allowed.end())return {false,"Language not allowed",name};cfg_.update({{"language",value}});return {true,"Language: "+value,name};}
        if(action=="delivery"&&(value=="paste"||value=="typewrite")){cfg_.update({{"delivery_method",value}});return {true,"Delivery: "+value,name};}
        if(action=="repeat"){std::wstring text;{std::lock_guard lock(text_mutex_);text=last_;}deliver(target,text,cfg_.snapshot());return {!text.empty(),text.empty()?"No previous text":"Repeated last text",name};}
        return {false,"Unsupported LocalSTT action",name};
    }
    // Settings -> Evaluation: the audio recognition was given, with what came out of it and how.
    // After delivery, so it never delays typing; a failure is logged and nothing else happens.
    void keep_for_evaluation(const Session& s,const std::vector<float>& audio,const Result& result,const std::wstring& recognised,bool live,const Json& extra={}){
        const auto& c=s.config;if(!c.value("eval_recording",false)||audio.size()<8000)return;
        try{Json info={{"mode",s.mode},{"live",live},{"text",utf8(recognised)},{"language",result.json.value("language",c.value("language","auto"))},{"language_setting",c.value("language","auto")},
                {"model",result.json.value("model",c.value("model",""))},{"backend",result.json.value("backend","")},{"compute_type",result.json.value("compute_type",c.value("compute_type",""))},
                {"beam_size",c.value("beam_size",5)},{"vad_filter",c.value("vad_filter",true)},{"duration",double(audio.size())/16000},{"processing_time",result.json.value("processing_time",0.0)},{"app_version",version}};
            if(result.hypothesis.text!=recognised)info["delivered"]=utf8(result.hypothesis.text);if(extra.is_object())info.update(extra);
            save_evaluation(evaluation_dir(cfg_.state_dir),audio,std::move(info),c.value("eval_keep",50));
        }catch(const std::exception&e){log(std::string("Evaluation recording not saved: ")+e.what());}
    }
    void run_session(std::shared_ptr<Session> s){
        try{
            Result result;
            if(s->mode=="dictation"&&s->config.value("live_dictation",false)&&!s->recovered){
                // Typing waits for the dictations before it; the recording does not.
                if(turns_.serving()!=s->ticket)log("dictation: live typing waits for the earlier dictations");
                if(!turns_.wait(s->ticket,s->cancel))return;
                auto stats=std::make_shared<LiveStats>();stats->metadata=service_.engine.health();
                LiveIO io;const double rms=s->config.value("command_silence_rms",.008);
                io.capture=[s,rms](double offset,double maximum){auto samples=s->recorder.snapshot(offset,maximum);bool tail=samples.size()<size_t(maximum*16000);return live_window(std::move(samples),tail,rms);};
                live_recognition(io,service_,*s->live,s->config.value("language","auto"),&s->cancel,stats);
                io.deliver=[s](std::wstring_view text)->size_t{if(s->cancel)return 0;if(!target_matches(s->target)){s->focus_lost=true;return 0;}if(s->focus_lost||modifiers_down()||chord_held())return 0;
                    auto n=std::min(size_t(128),text.size());if(n<text.size()&&text[n-1]>=0xd800&&text[n-1]<=0xdbff)++n;return type_text(s->target,text.substr(0,n),s->config.value("typewrite_interval_seconds",.001));};
                s->live->run(io);if(s->cancel)return;
                log("live dictation: "+std::to_string(s->live->delivered())+" of "+std::to_string(s->live->text().size())+" characters typed live"+(s->focus_lost?"; focus moved to another window":""));
                result.json=stats->metadata;result.hypothesis.text=s->live->text();result.json["text"]=utf8(result.hypothesis.text);result.json["duration"]=s->recorder.duration();result.json["processing_time"]=stats->processing;
                if(s->live->delivered()<result.hypothesis.text.size()){
                    if(s->focus_lost){clipboard_text(result.hypothesis.text);notify("Focus changed. Full transcript copied to clipboard.");}
                    else deliver(s->target,result.hypothesis.text.substr(s->live->delivered()),s->config,&s->cancel);
                }else if(s->config.value("copy_to_clipboard",false)&&!result.hypothesis.text.empty())clipboard_text(result.hypothesis.text);
                if(!s->cancel)keep_for_evaluation(*s,s->recorder.snapshot(),result,result.hypothesis.text,true,{{"live_decodes",stats->decodes}});
            }else{
                std::optional<CommandMatch> match;
                if(s->mode=="command"&&s->config.value("command_auto_stop",true)){
                    while(!s->stop&&!s->cancel){
                        std::unique_lock lock(s->mutex);s->changed.wait_for(lock,std::chrono::duration<double>(s->config.value("command_poll_seconds",.9)),[&]{return s->stop.load()||s->cancel.load();});lock.unlock();if(s->stop||s->cancel)break;
                        double duration=s->recorder.duration();double silence=s->recorder.tail_silence(s->config.value("command_silence_rms",.008),30);
                        if(duration>=s->config.value("command_min_audio_seconds",.7)){
                            result=service_.transcribe(s->recorder.snapshot(),s->config.value("language","auto"),1,false,false,&s->cancel);if(s->cancel)break;
                            match=commands_.match(result.json.value("text",""));
                            if(match&&(match->capture.empty()||silence>=s->config.value("command_capture_silence_seconds",.9))){s->finish(false);break;}match.reset();
                        }
                        if(duration>=s->config.value("command_listen_timeout_seconds",15.0)||silence>=s->config.value("command_silence_timeout_seconds",2.5)){s->finish(false);break;}
                    }
                }else{std::unique_lock lock(s->mutex);s->changed.wait(lock,[&]{return s->stop.load()||s->cancel.load();});}
                if(s->cancel)return;s->phase=Phase::queued;
                if(!turns_.wait(s->ticket,s->cancel))return;
                s->processing=true;s->phase=Phase::transcribing;
                std::vector<float> audio;if(!match){audio=s->recovered?s->recovered->recording.samples:s->recorder.snapshot();result=service_.transcribe(audio,s->config.value("language","auto"),0,false,false,&s->cancel);}
                if(s->cancel)return;
                if(s->mode=="command"){
                    if(!match)match=commands_.match(result.json.value("text",""));
                    if(match){auto out=commands_.execute(result.json.value("text",""),*match,[&](const Json& c,const std::string& capture){return app_command(c,capture,s->target);},[&]{return s->cancel.load();});notify(out.message);}
                    else {append_json(cfg_.state_dir/L"command-history.jsonl",{{"ts",timestamp()},{"text",result.json.value("text","")},{"matched",nullptr},{"executed",false},{"message","No command matched"}});notify("No command matched");}
                    return;
                }
                const auto recognised=normalize_ellipses(result.hypothesis.text);
                if(s->mode=="cleanup"){s->phase=Phase::cleanup;result.hypothesis.text=wide(service_.cleanup(result.json.value("text","")));}
                result.finalize_text();
                if(s->cancel)return;deliver(s->target,result.hypothesis.text,s->config,&s->cancel);
                if(!s->cancel)keep_for_evaluation(*s,audio,result,recognised,false);
            }
            if(!s->cancel){remember(result.hypothesis.text);service_.record(result);s->delivered=true;}
        }catch(const std::exception&e){log(e.what());notify_error(e.what());}
    }
    static std::string clock_label(std::int64_t when){std::time_t t=static_cast<std::time_t>(when);std::tm local{};if(localtime_s(&local,&t))return "";char text[8];std::strftime(text,sizeof(text),"%H:%M",&local);return text;}
    static std::int64_t now_seconds(){return static_cast<std::int64_t>(unix_now());}
    // On the job's own thread, after it ended: a cancelled recording is kept for the tray (and
    // written to disk here, never on the hotkey path); a recovered one is forgotten once its
    // text was delivered, and kept again if it was not.
    void after_job_done(Session& s){
        try{
            switch(after_job(s.recovered.has_value(),s.delivered,s.cancel)){
            case AfterJob::nothing:return;
            case AfterJob::forget:cancelled_.forget(s.recovered->generation);log("dictation: the cancelled "+s.recovered->recording.mode+" from "+clock_label(s.recovered->recording.when)+" was recovered; its kept copy is deleted");return;
            case AfterJob::restore:{auto when=clock_label(s.recovered->recording.when);cancelled_.restore(std::move(*s.recovered));s.recovered.reset();log("dictation: recovering the cancelled recording from "+when+" did not finish; it stays kept");return;}
            case AfterJob::keep:{
                const auto now=now_seconds();if(cancelled_.expire(now))log("dictation: the kept cancelled recording expired (older than a day) and is deleted");
                auto audio=s.recorder.snapshot();const double length=double(audio.size())/16000;
                if(cancelled_.keep(s.mode,std::move(audio),now))log("dictation: cancelled "+s.mode+" kept ("+kept_length_label(length)+") in "+utf8(cancelled_.wav().wstring())+"; the tray menu can transcribe it");
                else if(length>0)log("dictation: cancelled "+s.mode+" not kept: "+kept_length_label(length)+" is under a second");
                return;}
            }
        }catch(const std::exception&e){log(std::string("dictation: cancelled recording not kept on disk: ")+e.what());}
    }
    // Tray -> "Transcribe the cancelled recording": a new job in the queue, after the
    // dictations already made, in the recording's mode (a command becomes plain dictation).
    // It is pasted where the cursor is now, left on the clipboard and saved to history.
    void recover_cancelled(Target target){
        retire();if(!ready_){notify("Model is not ready yet");return;}
        if(cancelled_.expire(now_seconds()))log("dictation: the kept cancelled recording expired (older than a day) and is deleted");
        auto job=recover(cancelled_,turns_);if(!job){notify("No cancelled recording to transcribe");return;}
        auto s=std::make_shared<Session>();s->mode=job->mode;s->config=cfg_.snapshot();s->config["copy_to_clipboard"]=true;s->target=target;
        s->ticket=job->ticket;s->mode_ready=true;s->stop=true;s->phase=Phase::queued;
        const auto length=kept_length_label(job->taken.recording.seconds()),when=clock_label(job->taken.recording.when),original=job->taken.recording.mode;
        s->recovered=std::move(job->taken);
        log("dictation: recovering the cancelled "+original+" from "+when+" ("+length+") as "+s->mode+(finishing_.empty()?"":" after "+std::to_string(finishing_.size())+" earlier "+(finishing_.size()==1?"one":"ones")));
        notify("Transcribing the cancelled recording ("+length+")");
        finishing_.push_back(s);
        s->worker=std::thread([this,s]{Turn turn(turns_,s->ticket);run_session(s);after_job_done(*s);s->done=true;});
    }
    void load_cancelled(){
        try{switch(cancelled_.load(now_seconds())){
            case CancelledSlot::Loaded::kept:{auto info=cancelled_.info();if(info)log("dictation: a cancelled "+info->mode+" from "+clock_label(info->when)+" ("+kept_length_label(info->seconds)+") is kept; the tray menu can transcribe it");break;}
            case CancelledSlot::Loaded::expired:log("dictation: the kept cancelled recording expired (older than a day) and is deleted");break;
            case CancelledSlot::Loaded::damaged:log("dictation: the kept cancelled recording could not be read and is deleted");break;
            case CancelledSlot::Loaded::none:break;}
        }catch(const std::exception&e){log(std::string("dictation: kept cancelled recording: ")+e.what());}
    }
    Json cancelled_status() const{auto info=cancelled_.info();if(!info)return nullptr;return {{"seconds",info->seconds},{"length",kept_length_label(info->seconds)},{"time",clock_label(info->when)},{"mode",info->mode}};}
    // A press that does not start a recording is never silent: it is logged with the reason,
    // and unless a recording is already running (the glow shows that one) the edges flash red
    // and Windows plays its error sound.
    bool refuse(const std::string& mode,const std::string& why,bool error){
        log("dictation: "+mode+" not started: "+why);
        if(why!="a recording is already running"){glow_failure_until_=seconds_since_start()+failure_glow_seconds;MessageBeep(MB_ICONHAND);}
        auto text=why;if(!text.empty())text[0]=static_cast<char>(std::toupper(static_cast<unsigned char>(text[0])));
        if(error)notify_error("Recording did not start: "+why);else notify(text);
        return false;
    }
    bool start(std::string mode,Target target,bool grace=false){
        retire();auto cfg=cfg_.snapshot();
        if(auto why=start_refusal(ready_,recording_now(),cfg.value("commands_enabled",true),mode))return refuse(mode,*why,false);
        auto s=std::make_shared<Session>();s->mode=mode;s->config=cfg;s->target=target;
        try{s->recorder.start(cfg);}catch(const std::exception&e){return refuse(mode,e.what(),true);}
        s->ticket=turns_.take();session_=s;notify("Recording started ("+mode+")");
        if(!finishing_.empty())log("dictation: "+mode+" started while "+std::to_string(finishing_.size())+" earlier "+(finishing_.size()==1?"one is":"ones are")+" still finishing");
        s->worker=std::thread([this,s,grace]{
            // The turn passes on however this ends, so later dictations never wait forever.
            Turn turn(turns_,s->ticket);
            {std::unique_lock lock(s->mutex);if(grace)s->changed.wait_for(lock,std::chrono::duration<double>(s->config.value("hotkey_mode_grace_seconds",.2)),[&]{return s->stop.load()||s->cancel.load();});s->mode_ready=true;}
            if(!s->cancel)run_session(s);try{s->recorder.stop();}catch(const std::exception&e){log(e.what());notify_error(e.what());}after_job_done(*s);s->done=true;});
        return true;
    }
    void maintain(std::string action){
        if(maintenance_.valid()&&maintenance_.wait_for(0s)!=std::future_status::ready){notify("Maintenance task is already running");return;}
        maintenance_=std::async(std::launch::async,[this,action]{try{
            if(action=="selftest"){service_.preflight();notify("Self-test saved");}
            if(action=="rebuild-index"){commands_.rebuild_index();notify("Application index rebuilt");}
            if(action=="pull-model"){service_.pull_cleanup();notify("Cleanup model downloaded");}
            if(action=="check-updates"){check_updates(true);ui_.refresh_settings();}
            auto commands=commands_.statuses();auto rec=service_.cleanup_recommendation();std::lock_guard lock(status_mutex_);status_["commands"]=commands;status_["cleanup_recommendation"]=rec;
        }catch(const std::exception&e){notify_error(e.what());log(e.what());}});
    }
    void action(std::string action){
        if(action=="start"||action=="cleanup"||action=="command")start(action=="start"?"dictation":action,capture_target());
        else if(action=="cancel")cancel_session("tray menu");
        else if(action=="recover")recover_cancelled(capture_target());
        else if(action=="stop"){if(recording_now()){log("tray menu stops "+session_->mode);session_->finish(false);}}
        else if(action=="conversation")toggle_conversation(capture_target());
        else if(action=="conversation-discard")discard_conversation();
        else if(action=="repeat") {if(recording_now())return;auto target=capture_target();std::wstring text;{std::lock_guard lock(text_mutex_);text=last_;}if(!text.empty()){if(maintenance_.valid()&&maintenance_.wait_for(0s)!=std::future_status::ready)return;maintenance_=std::async(std::launch::async,[this,target,text]{deliver(target,text,cfg_.snapshot());});}}
        else if(action=="quit"||action=="restart"){quitting_=true;if(action=="restart")restart_=true;if(session_&&!session_->done)session_->finish(true);for(auto& f:finishing_)if(!f->done)f->finish(true);if(action=="restart")PostMessageW(FindWindowW(L"LocalSTT.Native.Host",nullptr),WM_CLOSE,0,0);}
        else maintain(action);
    }
    void tick(){
        if(quitting_)return;retire();
        auto cfg=cfg_.snapshot();prune_old_history(cfg);
        if(const double t=seconds_since_start();t-cancelled_checked_>=60){cancelled_checked_=t;if(cancelled_.expire(now_seconds()))log("dictation: the kept cancelled recording expired (older than a day) and is deleted");}
        if(conversation_&&conversation_->done&&conversation_->worker.joinable())conversation_->worker.join();
        if(conversation_&&conversation_->done)conversation_.reset();
        update_glow(cfg);
        // A recording that failed (the disk filled up) or reached its limit is transcribed as
        // far as it got. Nobody pressed anything, so the text is not pasted anywhere.
        if(conversation_&&!conversation_->transcribing){
            const int limit=cfg.value("conversation_max_minutes",180);
            if(auto error=conversation_->recorder.error();!error.empty())stop_conversation({},"Recording stopped: "+error);
            else if(conversation_->recorder.seconds()>=limit*60.0)stop_conversation({},"Reached the "+elapsed_label(limit*60.0)+" limit");
        }
        // Bindings follow config.json on every tick, so an edit applies without a restart.
        if(auto next=Bindings::from_config(cfg);!(next==bindings)||!bindings_logged_){
            bindings=std::move(next);auto chord=bindings.keys();for(unsigned i=0;i<chord_keys.size();++i){auto name=key_name(i);chord_keys[i]=name&&chord.contains(*name);}
            log_bindings(bindings_logged_?"hotkeys rebound":"global hotkeys ready",cfg);bindings_logged_=true;
        }
        // A settings field is recording a chord; nothing pressed meanwhile is a hotkey.
        if(capture_window()){chords_.reset();cancel_requested=false;conversation_requested=false;return;}
        if(conversation_requested.exchange(false)){log("hotkeys: "+chord_label(bindings.conversation)+" toggles the conversation recording");toggle_conversation(capture_target());}
        // Taken now, acted on after the chord step: a press that stops or starts a dictation is
        // never also a cancel (cancel_applies).
        const bool cancel=cancel_requested.exchange(false);
        // The hook can miss a release (a key let go over an elevated window, or while the screen
        // was locked); a key it still thinks is down turned Ctrl+Win into Ctrl+Alt+Win, a voice
        // command. Windows' own key state settles it. A Win press the hook swallowed never
        // reached Windows, so it is not asked about.
        for(unsigned i:stale_keys(static_cast<unsigned>(keys.size()),[](unsigned k){return keys[k].load();},[](unsigned k){return swallowed[k]||captured[k];},[](unsigned k){return (GetAsyncKeyState(int(k))&0x8000)!=0;})){keys[i]=false;log("hotkeys: "+key_name(i).value_or(std::to_string(i))+" was still marked as held; released");}
        auto keys_held=held();const double now=std::chrono::duration<double>(std::chrono::steady_clock::now()-began_).count();
        retire();const auto session=recording_now()?ChordTracker::Session::recording:ChordTracker::Session::idle;
        auto step=chords_.tick(bindings,keys_held,now,session,session_&&!session_->mode_ready,cfg.value("hotkey_tap_seconds",.45));
        if(step.stop&&recording_now()){log("hotkeys: "+chord_label(keys_held)+" stops "+session_->mode+" after "+elapsed_label(session_->recorder.duration()));session_->finish(false);pending_=false;}
        if(cancel_applies(cancel,step)){pending_=false;cancel_session("hotkeys: "+cancel_keys);}
        else if(cancel)log("hotkeys: "+cancel_keys+" ignored: the same press "+(step.stop?"stops":"starts")+" a dictation");
        if(step.ignored)log("hotkeys: "+chord_label(keys_held)+" ("+*step.ignored+") ignored while a recording was finishing");
        if(step.start){log("hotkeys: "+chord_label(keys_held)+" starts "+*step.start);start(*step.start,capture_target(),true);}
        if(step.mode&&session_){std::lock_guard lock(session_->mutex);if(!session_->mode_ready){session_->mode=*step.mode;log("hotkeys: "+chord_label(keys_held)+" makes it "+*step.mode);}}
    }
public:
    App(Config& c):cfg_(c),service_(c),commands_(c),api_(service_,ready_),ui_(c,{[this]{tick();},[this](std::string a){action(std::move(a));},[this]{Json s;{std::lock_guard lock(status_mutex_);s=status_;}if(auto d=dictation_state_now();!d.empty())s["state"]=d;if(auto c=conversation_status();!c.is_null())s["conversation"]=c;if(auto k=cancelled_status();!k.is_null())s["cancelled"]=k;return s;}}){}
    int run(){
        std::ifstream last(cfg_.state_dir/L"last-transcript.txt",std::ios::binary);if(last){std::string text((std::istreambuf_iterator<char>(last)),{});last_=wide(text);}
        init_=std::async(std::launch::async,[this]{load_cancelled();try{service_.engine.load();ready_=true;auto health=service_.engine.health();auto devices=Recorder::devices();auto commands=commands_.statuses();auto rec=service_.cleanup_recommendation();{
                std::lock_guard lock(status_mutex_);status_=health;status_["ready"]=true;status_["state"]="ready";status_["microphones"]=devices;status_["commands"]=commands;status_["cleanup_recommendation"]=rec;
            }if(!api_.start(cfg_.snapshot()))notify("API port is busy. Dictation is available; choose a free port in Settings.");
            service_.preflight();auto dictate=parse_chord(cfg_.snapshot().value("hotkey_dictation",std::string()));notify(dictate.empty()?"Ready":"Ready: "+chord_label(dictate)+" to dictate");
            // After the app is usable, never before: a slow network must not delay the
            // first dictation, and being offline must not look like a failed start.
            try{check_updates(false);}catch(const std::exception&e){log(e.what());}
        }catch(const std::exception&e){state("error");notify_error(e.what());log(e.what());}});
        for(size_t i=0;i<keys.size();++i)keys[i]=(GetAsyncKeyState(int(i))&0x8000)!=0;
        keys[VK_CONTROL]=false;keys[VK_SHIFT]=false;keys[VK_MENU]=false;
        HHOOK hook=SetWindowsHookExW(WH_KEYBOARD_LL,keyboard,GetModuleHandleW(nullptr),0);if(!hook)notify_error("Global hotkeys unavailable; use tray controls");
        int code=ui_.run();if(hook)UnhookWindowsHookEx(hook);quitting_=true;glow_.reset();service_.shutdown();
        // Closing mid-conversation keeps the audio: it can be transcribed later from the file.
        if(conversation_&&!conversation_->done){if(!conversation_->transcribing)log("conversation: LocalSTT closed while recording; the recording is kept in "+utf8(conversation_->wav.wstring()));conversation_.reset();}if(session_){session_->finish(true);finishing_.push_back(std::move(session_));session_.reset();}for(auto& f:finishing_){f->finish(true);if(f->worker.joinable())f->worker.join();}finishing_.clear();if(init_.valid())init_.wait();if(maintenance_.valid())maintenance_.wait();return restart_?42:code;
    }
};
fs::path default_state(){PWSTR p=nullptr;if(FAILED(SHGetKnownFolderPath(FOLDERID_RoamingAppData,0,nullptr,&p)))throw std::runtime_error("Cannot find AppData");fs::path path=fs::path(p)/L"LocalSTT";CoTaskMemFree(p);return path;}
int entry(int argc,wchar_t** argv){
    std::map<std::wstring,std::wstring> options;for(int i=1;i<argc;++i){std::wstring key=argv[i];if(!key.starts_with(L"--"))throw std::runtime_error("Unknown argument");options[key]=(i+1<argc&&!std::wstring(argv[i+1]).starts_with(L"--"))?argv[++i]:L"";}
    if(options.contains(L"--help")){std::cout<<"LocalSTT native\n--transcribe FILE [--language ru|en|auto] [--output JSON] [--cleanup]\n--simulate-live FILE [--language ru|en|auto] [--output JSON]\n--transcribe-list LIST.json [--output JSON]  (benchmarks: model loaded once, no history)\n--type FILE --window HWND [--burst N]\n--serve [--port 7777] [--serve-seconds N]\n--self-test | --devices | --microphone-test | --version\n--record-conversation SECONDS [--output WAV]  (computer sound + microphone, no model)\n--glow-test SECONDS [--conversation|--failure] [--monitors primary|other|all|cursor]  (the recording glow, no model)\n--transcribe-conversation WAV [--piece-seconds N] [--segments] [--remote-speakers auto|1|2|3|4]  (as the tray does after a conversation)\n--cleanup-model [NAME] [--pull] [--apply] [--timeout SECONDS]\n--state-dir DIR --root DIR --model NAME --live-model NAME --compute-type TYPE --model-path GGML_FILE --beam-size N\nWithout options: tray application.\n";return 0;}
    if(options.contains(L"--version")){std::cout<<"LocalSTT "<<version<<" (native, CTranslate2 4.8.2; no Python)\n";return 0;}
    fs::path state=options.contains(L"--state-dir")?fs::path(options[L"--state-dir"]):default_state();
    fs::path root=options.contains(L"--root")?fs::path(options[L"--root"]):executable_dir();fs::create_directories(state);set_log_dir(state/L"logs");Config cfg(state,root);
    Json override=Json::object();if(options.contains(L"--port"))override["api_port"]=std::stoi(options[L"--port"]);if(options.contains(L"--language"))override["language"]=utf8(options[L"--language"]);if(options.contains(L"--model-path"))override["native_model_path"]=utf8(options[L"--model-path"]);if(options.contains(L"--beam-size"))override["beam_size"]=std::stoi(options[L"--beam-size"]);
    if(options.contains(L"--model"))override["model"]=utf8(options[L"--model"]);if(options.contains(L"--compute-type"))override["compute_type"]=utf8(options[L"--compute-type"]);if(options.contains(L"--live-model"))override["live_model"]=utf8(options[L"--live-model"]);
    // A one-off run (a benchmark, a test) uses its options without saving them into config.json;
    // only the tray application keeps them, as before.
    const bool one_off=std::ranges::any_of(std::array{L"--transcribe",L"--transcribe-list",L"--simulate-live",L"--serve",L"--self-test",L"--type",L"--devices",L"--microphone-test",L"--record-conversation",L"--transcribe-conversation",L"--glow-test"},[&](const wchar_t* o){return options.contains(o);});
    if(!override.empty()){if(one_off)cfg.override_for_run(override);else cfg.update(override);}
    if(options.contains(L"--type")){
        // Types a UTF-8 file into a window the caller names, the way dictation delivery types,
        // for testing delivery. It types only if that window is in front, and stops if it is
        // not any more (type_text checks before every burst).
        auto text=read_text(fs::path(options[L"--type"]));if(!text)throw std::runtime_error("Cannot read the text to type");
        const auto window=reinterpret_cast<HWND>(static_cast<uintptr_t>(std::stoull(options[L"--window"])));
        if(GetForegroundWindow()!=window){std::cout<<Json({{"error","the window to type into is not in front"}}).dump()<<'\n';return 2;}
        const auto target=capture_target();const auto wide_text=wide(*text);const auto began=std::chrono::steady_clock::now();
        const bool released=keys_released(nullptr);const size_t burst=options.contains(L"--burst")?std::stoul(options[L"--burst"]):128;size_t sent=released?type_all(target,wide_text,cfg.snapshot(),nullptr,burst):0;
        std::cout<<Json({{"sent",sent},{"total",wide_text.size()},{"keys_released",released},{"seconds",std::chrono::duration<double>(std::chrono::steady_clock::now()-began).count()},{"interval",cfg.snapshot().value("typewrite_interval_seconds",.001)},{"burst",burst}}).dump()<<'\n';
        return sent==wide_text.size()?0:1;
    }
    if(options.contains(L"--devices")){std::cout<<Recorder::devices().dump(2)<<'\n';return 0;}
    if(options.contains(L"--glow-test")){
        // Shows the recording glow for SECONDS as the tray does (--conversation: its half
        // strength; --failure: the red flash) and reports whether it took the foreground.
        SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
        const double seconds=std::stod(options[L"--glow-test"]);if(!(seconds>0&&seconds<=60))throw std::runtime_error("--glow-test takes up to 60 seconds");
        const auto c=cfg.snapshot();const bool failure=options.contains(L"--failure"),conversation=options.contains(L"--conversation");
        Glow glow;Glow::Request r;r.show=true;r.peak=failure?failure_glow_peak:conversation?conversation_glow_peak:glow_peak;r.monitors=options.contains(L"--monitors")?utf8(options[L"--monitors"]):c.value("glow_monitors",std::string("primary"));r.hide_fullscreen=c.value("glow_hide_fullscreen",true);
        r.color=failure?GlowColor{0xe5,0x48,0x4d}:parse_glow_color(c.value("glow_color",std::string())).value_or(GlowColor{});
        const HWND before=GetForegroundWindow();bool stole=false;int windows=0;bool shown=false,excluded=false;
        auto pump=[&]{MSG m;while(PeekMessageW(&m,nullptr,0,0,PM_REMOVE)){TranslateMessage(&m);DispatchMessageW(&m);}};
        const auto began=std::chrono::steady_clock::now();
        while(std::chrono::duration<double>(std::chrono::steady_clock::now()-began).count()<seconds){glow.update(r);pump();windows=std::max(windows,glow.windows());shown=shown||glow.visible();excluded=excluded||glow.capture_excluded();stole=stole||GetForegroundWindow()!=before;Sleep(25);}
        r.show=false;const auto hiding=std::chrono::steady_clock::now();
        while(glow.visible()&&std::chrono::duration<double>(std::chrono::steady_clock::now()-hiding).count()<2){glow.update(r);pump();Sleep(25);}
        std::cout<<Json({{"windows",windows},{"shown",shown},{"capture_excluded",excluded},{"hidden_after",!glow.visible()},{"hide_seconds",std::chrono::duration<double>(std::chrono::steady_clock::now()-hiding).count()},{"foreground_changed",stole||GetForegroundWindow()!=before},{"failed",glow.failed()},{"foreground",Glow::foreground()}}).dump(2)<<'\n';
        return glow.failed()?1:0;
    }
    if(options.contains(L"--record-conversation")){
        // Records the computer's sound and the microphone for SECONDS into a WAV, as the tray's
        // conversation recording does, and prints what each source delivered. No model is loaded.
        const double seconds=std::stod(options[L"--record-conversation"]);if(!(seconds>0&&seconds<=3600))throw std::runtime_error("--record-conversation takes 1 to 3600 seconds");
        const fs::path out=options.contains(L"--output")?fs::path(options[L"--output"]):fs::temp_directory_path()/L"localstt-conversation-test.wav";
        ConversationRecorder recorder;recorder.start(cfg.snapshot(),out);const auto warning=recorder.warning();Sleep(static_cast<DWORD>(seconds*1000));recorder.stop();
        auto report=recorder.stats();report["file"]=utf8(out.wstring());report["wall_seconds"]=recorder.seconds();if(!warning.empty())report["warning"]=warning;if(!recorder.error().empty())report["error"]=recorder.error();
        std::cout<<report.dump(2)<<'\n';return recorder.error().empty()?0:1;
    }
    if(options.contains(L"--microphone-test")){Recorder recorder;recorder.start(cfg.snapshot());Sleep(500);recorder.stop();double seconds=recorder.duration();std::cout<<Json({{"microphone_ok",seconds>.1},{"captured_seconds",seconds}}).dump()<<'\n';return seconds>.1?0:1;}
    if(options.contains(L"--simulate-live")||options.contains(L"--transcribe")||options.contains(L"--transcribe-conversation")||options.contains(L"--transcribe-list")||options.contains(L"--serve")||options.contains(L"--self-test")||options.contains(L"--cleanup-model")){
        Service s(cfg);s.engine.load();
        if(options.contains(L"--cleanup-model")){auto rec=s.cleanup_recommendation();std::string model=utf8(options[L"--cleanup-model"]);if(model.empty())model=rec["best_installed"].is_string()?rec["best_installed"].get<std::string>():rec.value("pull","");if(model.empty())throw std::runtime_error("No cleanup model could be selected");if(options.contains(L"--pull")||options.contains(L"--apply")){Json change={{"ollama_model",model}};if(options.contains(L"--timeout"))change["ollama_timeout_seconds"]=std::stod(options[L"--timeout"]);if(options.contains(L"--pull"))s.pull_cleanup(model);cfg.update(change);}rec["selected"]=model;std::cout<<rec.dump(2)<<'\n';return 0;}
        if(options.contains(L"--simulate-live")){
            // Live dictation on a recording played at real speed: the same LiveDictation and
            // recognition as the tray app, on this GPU, with typing replaced by a log of what
            // would be typed and when. For judging live mode against --transcribe.
            const auto audio=decode_audio(options[L"--simulate-live"]);const double seconds=double(audio.size())/16000,rms=cfg.snapshot().value("command_silence_rms",.008);
            LiveDictation live;auto stats=std::make_shared<LiveStats>();LiveIO io;live_recognition(io,s,live,cfg.snapshot().value("language","auto"),nullptr,stats);
            const auto began=std::chrono::steady_clock::now();auto elapsed=[&]{return std::chrono::duration<double>(std::chrono::steady_clock::now()-began).count();};
            auto heard=[&]{return std::min(audio.size(),size_t(elapsed()*16000));};
            io.capture=[&](double offset,double maximum){const size_t available=heard(),from=std::min(available,size_t(offset*16000)),to=std::min(available,from+size_t(maximum*16000));
                return live_window(std::vector<float>(audio.begin()+from,audio.begin()+to),to==available,rms);};
            Json typed=Json::array();io.deliver=[&](std::wstring_view text){typed.push_back({{"at",elapsed()},{"heard",double(heard())/16000},{"committed_to",live.offset()},{"spoken_to",live.spoken()},{"text",utf8(text)}});return text.size();};
            std::thread speaker([&]{while(elapsed()<seconds)Sleep(10);live.stop();});
            live.run(io);speaker.join();
            Json out={{"file",utf8(options[L"--simulate-live"])},{"audio_seconds",seconds},{"finished_at",elapsed()},{"text",utf8(live.text())},{"typed",typed},{"decodes",stats->decodes},{"processing_seconds",stats->processing},{"beam",LiveDictation::beam}};
            auto text=out.dump(2);if(options.contains(L"--output")){std::ofstream f(fs::path(options[L"--output"]),std::ios::binary);f<<text;if(!f)throw std::runtime_error("Cannot write output");}std::cout<<text<<'\n';return 0;
        }
        if(options.contains(L"--transcribe-list")){
            // Many recordings with the model loaded once, for benchmarks: LIST is a JSON array of
            // {"file": path, "language": "ru"|"en"|"auto"}; one result per entry, in order.
            // Nothing is added to history or performance.json.
            auto list=read_json(fs::path(options[L"--transcribe-list"]),Json::array());if(!list.is_array())throw std::runtime_error("--transcribe-list expects a JSON array");
            Json results=Json::array();
            for(const auto& item:list){const auto file=item.is_string()?item.get<std::string>():item.value("file",std::string());Json row={{"file",file}};
                try{auto r=s.transcribe(decode_audio(fs::path(wide(file))),item.is_object()?item.value("language",std::string()):std::string(),0,false,false);r.finalize_text();
                    row.update(r.json);row["beam_size"]=cfg.snapshot().value("beam_size",5);}catch(const std::exception&e){row["error"]=e.what();}
                std::cerr<<file<<": "<<row.value("processing_time",0.0)<<" s\n";results.push_back(std::move(row));}
            auto text=results.dump(2);if(options.contains(L"--output")){std::ofstream f(fs::path(options[L"--output"]),std::ios::binary);f<<text;if(!f)throw std::runtime_error("Cannot write output");}else std::cout<<text<<'\n';return 0;
        }
        if(options.contains(L"--transcribe-conversation")){
            // A conversation WAV transcribed exactly as the tray does after a recording, without
            // pasting or saving anything. --piece-seconds shortens the pieces to test the cuts.
            const auto began=std::chrono::steady_clock::now();const double piece=options.contains(L"--piece-seconds")?std::stod(options[L"--piece-seconds"]):300;
            auto settings=cfg.snapshot();if(options.contains(L"--remote-speakers"))settings["conversation_remote_speakers"]=utf8(options[L"--remote-speakers"]);
            auto r=transcribe_conversation_file(s,fs::path(options[L"--transcribe-conversation"]),settings,nullptr,nullptr,nullptr,piece);
            Json report={{"saved",utf8(r.saved)},{"pasted",utf8(r.pasted)},{"turns",r.turns},{"echoes_dropped",r.echoes},{"pieces",r.pieces},{"processing_seconds",r.processing},{"remote_speakers",r.remote_speakers},{"diarization",r.diarization},{"diarization_seconds",r.diarization_seconds},{"diarization_cpu_seconds",r.diarization_cpu_seconds},{"remote_speech_seconds",r.remote_speech_seconds},{"seconds",std::chrono::duration<double>(std::chrono::steady_clock::now()-began).count()}};
            if(!r.partial.empty())report["partial"]=r.partial;if(options.contains(L"--segments"))report["tracks"]=r.tracks;std::cout<<report.dump(2)<<'\n';return 0;
        }
        if(options.contains(L"--transcribe")){auto r=s.transcribe(decode_audio(options[L"--transcribe"]));if(options.contains(L"--cleanup")){r.hypothesis.text=wide(s.cleanup(r.json.value("text","")));r.finalize_text();}auto text=r.json.dump(2);if(options.contains(L"--output")){std::ofstream f(fs::path(options[L"--output"]),std::ios::binary);f<<text;if(!f)throw std::runtime_error("Cannot write output");}std::cout<<text<<'\n';return 0;}
        if(options.contains(L"--self-test")){auto r=s.preflight();Commands commands(cfg);r["commands"]=commands.statuses();write_json(state/L"preflight.json",r);std::cout<<r.dump(2)<<'\n';return r.value("ok",false)?0:1;}
        std::atomic<bool> ready=true;Api api(s,ready);if(!api.start(cfg.snapshot()))throw std::runtime_error("API port is busy");std::cout<<s.engine.health().dump()<<std::endl;
        int seconds=options.contains(L"--serve-seconds")?std::stoi(options[L"--serve-seconds"]):INT_MAX;for(int i=0;i<seconds;++i)Sleep(1000);return 0;
    }
    HANDLE singleton=CreateMutexW(nullptr,FALSE,L"LocalSTT.Native.Tray");if(!singleton)throw std::runtime_error("Cannot create app mutex");if(GetLastError()==ERROR_ALREADY_EXISTS){CloseHandle(singleton);return 0;}
    // Before any window exists: the shell reads the AppUserModelID as one is created.
    {auto icon=executable_dir()/L"localstt.ico";std::error_code ec;apply_shell_identity(fs::exists(icon,ec)?icon:state/L"localstt.ico");}
    int result;{App app(cfg);result=app.run();}CloseHandle(singleton);
    if(result==42){std::wstring exe=(executable_dir()/L"LocalSTT.exe").wstring();std::wstring args=L"--root \""+fs::absolute(root).wstring()+L"\" --state-dir \""+fs::absolute(state).wstring()+L"\"";ShellExecuteW(nullptr,L"open",exe.c_str(),args.c_str(),executable_dir().c_str(),SW_SHOWNORMAL);}return 0;
}
}
int wmain(int argc,wchar_t** argv){try{SetConsoleOutputCP(CP_UTF8);return entry(argc,argv);}catch(const std::exception&e){std::cerr<<e.what()<<'\n';log(e.what());return 1;}}
int WINAPI wWinMain(HINSTANCE,HINSTANCE,PWSTR,int){int argc;auto argv=CommandLineToArgvW(GetCommandLineW(),&argc);int rc=0;try{rc=entry(argc,argv);}catch(const std::exception&e){log(e.what());MessageBoxW(nullptr,wide(e.what()).c_str(),L"LocalSTT",MB_ICONERROR);rc=1;}LocalFree(argv);return rc;}
