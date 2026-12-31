namespace kasr;
import std;
import binary;
import src.model;
import src.audio;
import src.encoder;
import src.decoder;
import src.hotwords;

// Caller owns one session per utterance. Push mono signed PCM16LE on a worker.
// Committed text is append-only, previews replace the previous preview.
const FRAME_BYTES:i64=640;
const SEGMENT_BYTES:i64=256000;
root struct Session {
    pending:u8[>..]=[],
    mel:f32[>..]=[],
    history:f32[>..]=[],
    scratch:f32[>..]=[],
    alternate:bool=false,
    context:f32[>..]=[],
    partial:u8[>..]=[],
    aliases:u8[>..]=[],
    hints:u8[>..]=[],
    state:decoder::State=decoder::State{},
    processed:i64=0,
    streaming:bool=true,
    previewed:bool=false,
    sampled:bool=false,
    refined:bool=false,
    draft:u8[>..]=[],
    done:bool=false,
    quiet:i64=0,
    voiced:bool=false,
}
fn endpoint(bytes:i64,quiet:i64)->bool
    requires bytes>=0 && bytes<=256000 && quiet>=0 && quiet<=400
    ensures limit: bytes<256000 || result
    ensures pause: quiet<20 || result
    ensures short: bytes>=128000 || quiet>=20 || !result
    ensures boundary: result==(bytes==256000 || quiet>=20 || (bytes>=128000 && quiet>=6))
{
    return bytes==SEGMENT_BYTES || quiet>=20 || (bytes>=128000 && quiet>=6);
}

// Mid-length streaming phrases can commit on a 200 ms speech gap.
// The full-context file path keeps the original segmentation policy.
fn phrase_end(bytes:i64,quiet:i64)->bool
    requires bytes>=0 && bytes<=256000 && quiet>=0 && quiet<=400
    ensures gap: result==(bytes>=64000 && quiet>=10)
    ensures minimum: !result || (bytes>=64000 && quiet>=10)
{ return bytes>=64000 && quiet>=10; }

fn active(frame:const u8[:])->bool {
    var total:i64=0;
    for j in 0..frame.len/2 {
        let v:i64=audio::sample(binary::u16le(frame,j*2));
        total+=v*v;
    }
    return total>frame.len/2*64*64;
}

fn set_hotwords(s:Session&,words:const u8[:])->bool {
    if s.done || s.pending.len!=0 || !hotwords::valid(words) { return false; }
    hotwords::vocabulary(words,s.hints);
    s.aliases.resize(0);
    if s.hints.len!=words.len { s.aliases.append(words); }
    return true;
}

// A short opening block reduces latency. Subsequent blocks match training.
fn block_frames(processed:i64)->i64
    requires processed>=0 && processed<=416
    ensures choices: result==16 || result==32
    ensures opening: (processed<32)==(result==16)
{
    if processed<32 { return 16; }
    return 32;
}

fn window_end(processed:i64,rows:i64)->i64
    requires processed>=0 && processed<=416 && rows>=8 && rows<=48
    ensures overlap: result==2*processed+2*rows+13
    ensures bounded: result>=29 && result<=941
{ return 2*(processed+rows)+13; }

fn step(m:model::Model&,s:Session&,rows:i64,retain:bool) {
    let limit=window_end(s.processed,rows);
    let extra=audio::range_features_cached(s.pending[..],s.mel.len/80,limit,m.feature_cache);
    s.mel.append(extra[..]);
    var enc:f32[>..]=[];
    if s.alternate {
        s.history.resize(0);
        enc=encoder::run_chunk(m,s.mel[s.processed*160..limit*80],s.context,s.scratch[..],s.history,s.processed,retain);
    } else {
        s.scratch.resize(0);
        enc=encoder::run_chunk(m,s.mel[s.processed*160..limit*80],s.context,s.history[..],s.scratch,s.processed,retain);
    }
    s.alternate=!s.alternate;
    decoder::consume_frames(m,enc[..],s.state,s.hints[..],s.partial,false,!retain);
    s.processed+=rows;
}

fn reset(s:Session&) {
    s.pending.resize(0);
    s.processed=0;
    s.history.resize(0);
    s.scratch.resize(0);
    s.alternate=false;
    s.context.resize(0);
    s.mel.resize(0);
    s.partial.resize(0);
    s.draft.resize(0);
    s.previewed=false;
    s.sampled=false;
    s.refined=false;
    s.state=decoder::State{};
    s.quiet=0;
    s.voiced=false;
}

// Round to the deepest stage stride. Keep at most one partial stride
// of lookahead and permit a larger final block to avoid a second pass.
fn tail_rows(remaining:i64)->i64
    requires remaining>0 && remaining<=408
    ensures progress: result>=8 && result<=48
    ensures complete: remaining>48 || (result>=remaining && result<remaining+8)
    ensures bounded: remaining<=48 || result==48
{
    if remaining>48 { return 48; }
    return (remaining+7)/8*8;
}

fn flush(m:model::Model&,s:Session&,out:u8[>..]&) {
    if s.voiced && s.pending.len>=4960 {
        if s.streaming {
            let target=audio::frame_count(s.pending.len/2)/2+8;
            while s.processed<target {
                let rows=tail_rows(target-s.processed);
                let size=window_end(s.processed,rows)*320+320;
                if size>s.pending.len { s.pending.resize(size,0); }
                step(m,s,rows,s.processed+rows<target);
            }
        } else {
            let mel=audio::features(s.pending[..]);
            let encoded=encoder::encode(m,mel[..]);
            decoder::consume(m,encoded[..],s.state,s.hints[..],s.partial);
        }
        hotwords::restore_case(s.partial[..],s.hints[..]);
        if s.aliases.len==0 { out.append(s.partial[..]); }
        else { hotwords::render(s.partial[..],s.aliases[..],out); }
    }
    reset(s);
}

// Accept any whole-sample chunk, keeping only the unfinished segment.
fn push(m:model::Model&,s:Session&,chunk:const u8[:],out:u8[>..]&)->bool {
    if s.done || chunk.len%2!=0 || m.weights.len!=795 { return false; }
    var p:i64=0;
    let count=chunk.len/2;
    while p<count
        invariant 0<=p && p<=count
        decreases count-p
    {
        s.pending.push(chunk[2*p]);
        s.pending.push(chunk[2*p+1]);
        p+=1;
        if s.pending.len%FRAME_BYTES==0 {
            if active(s.pending[s.pending.len-FRAME_BYTES..]) {
                s.voiced=true;
                s.quiet=0;
            } else { s.quiet+=1; }
            if endpoint(s.pending.len,s.quiet) || (s.streaming && phrase_end(s.pending.len,s.quiet)) {
                // Provide a 60 ms silent left margin after a detected gap.
                // Never replay speech or extend a forced mid-word split.
                let margin=s.streaming && s.voiced && s.quiet>=10;
                flush(m,s,out);
                if margin { s.pending.resize(3*FRAME_BYTES,0); }
            }
            else if s.streaming && s.voiced {
                let rows=block_frames(s.processed);
                if s.pending.len>=window_end(s.processed,rows)*320+240 {
                    step(m,s,rows,true);
                }
            }
        }
    }
    return true;
}

// Each preview window runs at most once per segment. Do not advance the real
// predictor, causal convolution, or attention history with synthetic frames.
fn draft_ready(rows:i64,bytes:i64)->bool
    requires rows>=0 && rows<=416 && bytes>=0 && bytes<=256000
    ensures window: result==(rows==16 && bytes>=9600 && bytes<24960)
    ensures padding: !result || (24960-bytes>0 && 24960-bytes<=15360)
{ return rows==16 && bytes>=9600 && bytes<24960; }

fn early_window(bytes:i64)->bool
    requires bytes>=0 && bytes<=256000
    ensures start: result==(bytes>=8320 && bytes<14720)
    ensures padding: !result || (19840-bytes>0 && 19840-bytes<=11520)
{ return bytes>=8320 && bytes<14720; }

fn sample_due(bytes:i64,sampled:bool,refined:bool)->bool
    requires bytes>=0 && bytes<=256000
    ensures limit: !result || (!refined && bytes>=8320 && bytes<14720)
    ensures retry: !result || !sampled || bytes>=10240
    ensures exact: result==(!refined && bytes>=8320 && bytes<14720 && (!sampled || bytes>=10240))
{ return !refined && early_window(bytes) && (!sampled || bytes>=10240); }

// A command prior can turn a short qing sound into 请 even in 晴天.
// After the first attempt, wait for real audio to settle such a prefix.
fn accept_draft(rows:i64,refined:bool,command:bool)->bool
    requires rows==0 || rows==16
    ensures unboosted: command || result
    ensures initial: rows!=0 || refined || result
    ensures retry: !command || (rows==0 && !refined) || !result
{ return !command || (rows==0 && !refined); }

fn filter_draft(s:Session&) {
    let command=hotwords::boundary_score(s.draft[..],"",false)>0.0;
    if !accept_draft(s.processed,s.refined,command) { s.draft.resize(0); }
}

fn preview(m:model::Model&,s:Session&,out:u8[>..]&)->bool {
    if s.done || m.weights.len!=795 { return false; }
    out.resize(0);
    if s.streaming && s.voiced && !s.previewed && s.processed==0 && sample_due(s.pending.len,s.sampled,s.refined) {
        s.sampled=true;
        s.refined=s.pending.len>=10240;
        var pcm=copy(s.pending);
        pcm.resize(19840,0);
        let mel=audio::range_features_cached(pcm[..],0,61,m.feature_cache);
        var context:f32[>..]=[];
        var history:f32[>..]=[];
        let encoded=encoder::run_chunk(m,mel[..],context,history[..],s.history,0,false);
        s.history.resize(0);
        s.draft=decoder::prefix(m,encoded[..]);
        filter_draft(s);
        s.previewed=s.draft.len>0;
    }
    if s.partial.len==0 && (s.previewed || draft_ready(s.processed,s.pending.len)) {
        if !s.previewed {
            s.previewed=true;
            assert(s.alternate && s.history.len==0 && s.mel.len==45*80);
            var pcm=copy(s.pending);
            pcm.resize(24960,0);
            let tail=audio::range_features_cached(pcm[..],45,77,m.feature_cache);
            var mel:f32[>..]=[];
            mel.append(s.mel[32*80..]);
            mel.append(tail[..]);
            var context=copy(s.context);
            var state=s.state;
            let encoded=encoder::run_chunk(m,mel[..],context,s.scratch[..],s.history,16,false);
            s.history.resize(0);
            // Avoid pushing an unrelated name into a short acoustic prefix.
            decoder::consume_frames(m,encoded[..],state,"",s.draft,true,false);
            filter_draft(s);
        }
        // Isolated da lacks the following syllable needed to disambiguate
        // 大 and 打. Wait for the regular decoder in either case.
        if s.draft[..]!="大" && s.draft[..]!="打" { out.append(s.draft[..]); }
    } else { out.append(s.partial[..]); }
    return true;
}
fn finish(m:model::Model&,s:Session&,out:u8[>..]&)->bool {
    if s.done || m.weights.len!=795 { return false; }
    flush(m,s,out);
    s.done=true;
    return true;
}
fn cancel(s:Session&) {
    reset(s);
    s.hints.resize(0);
    s.aliases.resize(0);
    s.done=true;
}
