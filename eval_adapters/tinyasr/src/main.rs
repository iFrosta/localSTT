//! tinyasr-eval: recognise WAV files with tinyasr's full-context file pass, one JSON line per file.
//!
//!     tinyasr-eval --asr en-ru-uk.tzf --vad silero_vad.onnx [--lang ru] [--beam 4] [--threads 8]
//!                  [--phrases terms.txt] [--para tinypar.tpar] FILE.wav...
//!
//! Prints {"file", "text", "seconds"} (or {"file", "error", "seconds"}) per file, in order. "seconds" is
//! recognition time only, the model is loaded once. WAV: PCM 16-bit or float 32-bit, any channels
//! (averaged), 16 kHz. --phrases: one hotword phrase per line, used for context biasing.
use std::time::Instant;

fn read_wav(path: &str) -> Result<Vec<f32>, String> {
    let data = std::fs::read(path).map_err(|e| e.to_string())?;
    if data.len() < 12 || &data[0..4] != b"RIFF" || &data[8..12] != b"WAVE" {
        return Err("not a RIFF/WAVE file".into());
    }
    let (mut pos, mut fmt, mut channels, mut rate, mut bits) = (12usize, 0u16, 0u16, 0u32, 0u16);
    while pos + 8 <= data.len() {
        let id = &data[pos..pos + 4];
        let size = u32::from_le_bytes(data[pos + 4..pos + 8].try_into().unwrap()) as usize;
        let body = &data[pos + 8..(pos + 8 + size).min(data.len())];
        if id == b"fmt " && body.len() >= 16 {
            fmt = u16::from_le_bytes([body[0], body[1]]);
            channels = u16::from_le_bytes([body[2], body[3]]);
            rate = u32::from_le_bytes(body[4..8].try_into().unwrap());
            bits = u16::from_le_bytes([body[14], body[15]]);
            if fmt == 0xFFFE && body.len() >= 26 {
                fmt = u16::from_le_bytes([body[24], body[25]]);
            }
        } else if id == b"data" {
            if rate != 16000 {
                return Err(format!("sample rate {rate}, need 16000"));
            }
            let ch = channels.max(1) as usize;
            let samples: Vec<f32> = match (fmt, bits) {
                (1, 16) => body.chunks_exact(2).map(|b| i16::from_le_bytes([b[0], b[1]]) as f32 / 32768.0).collect(),
                (3, 32) => body.chunks_exact(4).map(|b| f32::from_le_bytes([b[0], b[1], b[2], b[3]])).collect(),
                _ => return Err(format!("unsupported WAV format {fmt}/{bits} bit")),
            };
            return Ok(samples.chunks_exact(ch).map(|f| f.iter().sum::<f32>() / ch as f32).collect());
        }
        pos += 8 + size + (size & 1);
    }
    Err("no data chunk".into())
}

fn json_str(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('"');
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

fn words_to_text(words: &[tinyasr::Word], text: &mut String) {
    for w in words {
        if w.text == "\n" || w.text == "\n\n" {
            text.push_str(&w.text);
            continue;
        }
        if !w.join && !text.is_empty() && !text.ends_with('\n') {
            text.push(' ');
        }
        text.push_str(&w.text);
    }
}

fn main() {
    let mut args = std::env::args().skip(1);
    let (mut asr, mut vad, mut para, mut phrases) = (None, None, None, None);
    let (mut lang, mut beam, mut threads) = ("ru".to_string(), tinyasr::DEFAULT_BEAM, 8usize);
    let mut files = Vec::new();
    while let Some(a) = args.next() {
        let mut value = || args.next().unwrap_or_else(|| panic!("{a} needs a value"));
        match a.as_str() {
            "--asr" => asr = Some(value()),
            "--vad" => vad = Some(value()),
            "--para" => para = Some(value()),
            "--phrases" => phrases = Some(value()),
            "--lang" => lang = value(),
            "--beam" => beam = value().parse().expect("--beam: a number"),
            "--threads" => threads = value().parse().expect("--threads: a number"),
            _ => files.push(a),
        }
    }
    let (Some(asr), Some(vad)) = (asr, vad) else {
        eprintln!("usage: tinyasr-eval --asr MODEL.tzf --vad silero_vad.onnx [--lang ru] [--beam 4] [--threads 8] [--phrases FILE] [--para FILE.tpar] FILE.wav...");
        std::process::exit(2);
    };
    let began = Instant::now();
    let mut models = tinyasr::Models::load_file(&asr, &vad).unwrap_or_else(|e| {
        eprintln!("tinyasr: cannot load models: {e}");
        std::process::exit(1)
    });
    if let Some(p) = para {
        models.set_para_file(Some(std::path::Path::new(&p))).expect("tinypar");
    }
    models.set_threads(threads);
    let phrase_list: Vec<String> = phrases
        .map(|p| std::fs::read_to_string(p).expect("--phrases").lines().map(str::trim).filter(|l| !l.is_empty()).map(String::from).collect())
        .unwrap_or_default();
    let phrase_refs: Vec<&str> = phrase_list.iter().map(String::as_str).collect();
    eprintln!(
        "tinyasr v{} langs {:?}, lang {lang}, beam {beam}, threads {threads}, {} phrases, loaded in {:.2} s",
        tinyasr::version(), models.langs(), phrase_refs.len(), began.elapsed().as_secs_f64()
    );
    for file in &files {
        let began = Instant::now();
        let result = read_wav(file).and_then(|pcm| {
            let mut t = tinyasr::Transcription::new(&models, &lang, beam)?;
            if !phrase_refs.is_empty() {
                t.set_context_phrases(&phrase_refs, 0.0);
            }
            for chunk in pcm.chunks(16000) {
                t.push(chunk);
            }
            t.finish();
            let mut text = String::new();
            for piece in &mut t {
                words_to_text(&piece, &mut text);
            }
            Ok(text.trim().to_string())
        });
        let seconds = began.elapsed().as_secs_f64();
        match result {
            Ok(text) => println!("{{\"file\":{},\"text\":{},\"seconds\":{seconds:.4}}}", json_str(file), json_str(&text)),
            Err(e) => println!("{{\"file\":{},\"error\":{},\"seconds\":{seconds:.4}}}", json_str(file), json_str(&e)),
        }
    }
}
