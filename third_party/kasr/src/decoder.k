namespace decoder;
import std;
import math;
import src.model;
import src.hotwords;

fn sigmoid(v:f32)->f32 { return 1.0/(1.0+exp(-v)); }

fn predict(m:model::Model&,last:i64,id:i64,h:f32[:],cell:f32[:])->f32[>..] {

    let conv=model::tensor(m,778);
    var now:f32[512]=[0.0;512];
    var prev:f32[512]=[0.0;512];
    model::embedding(m,id,now[..]);
    model::embedding(m,last,prev[..]);
    let a=model::project(m,779,781,now[..]);
    let b=model::project(m,780,782,h[..]);
    for j in 0..512 {
        let input=sigmoid(a[j]+b[j]);
        let forget=sigmoid(a[512+j]+b[512+j]);
        let update=tanh(a[1024+j]+b[1024+j]);
        let gate=sigmoid(a[1536+j]+b[1536+j]);
        cell[j]=forget*cell[j]+input*update;
        h[j]=gate*tanh(cell[j]);
    }
    var y=model::project(m,783,-1,h[..]);
    let scale=model::tensor(m,784)[0];
    let lang=model::tensor(m,794);
    for j in 0..512 {
        var v:f32=0.0;
        for k in 0..4 {
            let c=j/4*4+k;
            v+=conv[j*8+2*k]*prev[c]+conv[j*8+2*k+1]*now[c];
        }
        y[j]=max(v,0.0)+scale*y[j]+lang[j];
    }
    return model::linear(m,788,y[..]);
}

fn best(x:const f32[:],start:i64)->i64 {
    var j=start;
    for i in start+1..x.len { if x[i]>x[j] { j=i; } }
    return j;
}

// A blank must consume audio. Bound consecutive zero-duration labels too.
fn advance(duration:i64,blank:bool,run:i64)->i64
    requires duration>=0 && duration<=4 && run>=0 && run<=4
    ensures bounds: result>=0 && result<=4
    ensures progress: !(blank || run==4) || result>0
    ensures preserve: duration==0 || result==duration
    ensures same_frame: result!=0 || (!blank && run<4)
{
    if duration==0 && (blank || run==4) { return 1; }
    return duration;
}

fn piece(out:u8[>..]&,token:const u8[:]) {
    if token.len==0 || token[0]==60 { return; }
    if token.len>=3 && token[..3]=="▁" {
        if out.len>0 && out[out.len-1]!=32 { out.push(32); }
        out.append(token[3..]);
    } else { out.append(token); }
}

struct State {
    h:f32[512]=[0.0;512],
    cell:f32[512]=[0.0;512],
    prediction:f32[512]=[0.0;512],
    ready:bool=false,
    skip:i64=0,
    prev:i64=0,
}

fn consume(m:model::Model&,encoded:const f32[:],st:State&,words:const u8[:],out:u8[>..]&) {
    consume_frames(m,encoded,st,words,out,false,false);
}

fn consume_frames(m:model::Model&,encoded:const f32[:],st:State&,words:const u8[:],out:u8[>..]&,preview_only:bool,terminal:bool) {
    let enc=model::linear(m,786,encoded);
    if !st.ready {
        let initial=predict(m,0,0,st.h[..],st.cell[..]);
        for j in 0..512 { st.prediction[j]=initial[j]; }
        st.ready=true;
    }
    var joint=model::zeros(512);
    var frame=st.skip;
    var run:i64=0;
    while frame<enc.len/512 {
        for j in 0..512 { joint[j]=tanh(enc[frame*512+j]+st.prediction[j]); }
        let logits=model::linear(m,790,joint[..]);
        let durations=model::linear(m,792,joint[..]);
        let id=hotwords::select_token(m,logits[..],best(logits[..],0),words,out[..]);
        let skip=advance(best(durations[..],if id==0 { 1 } else { 0 }),id==0,run);
        if id!=0 {
            piece(out,m.text[m.tokens[id]..m.tokens[id+1]]);
            if preview_only && out.len>0 {
                var runner:f32= -1.0e20;
                for j in 3..logits.len { if j!=id { runner=max(runner,logits[j]); } }
                // Abstain on close alternatives in the padded prefix.
                let score=logits[id]+hotwords::boundary_score(out[..],"",false);
                if score-runner<1.125 { out.resize(0); }
                return;
            }
            // Final duration exhausted the utterance. No future frame
            // can use a new predictor state.
            if terminal && frame+skip>=enc.len/512 { return; }
            let pred=predict(m,st.prev,id,st.h[..],st.cell[..]);
            for j in 0..512 { st.prediction[j]=pred[j]; }
            st.prev=id;
        }
        frame+=skip;
        run=if skip>0 { 0 } else { run+1 };
    }
    st.skip=frame-enc.len/512;
}

fn prefix(m:model::Model&,encoded:const f32[:])->u8[>..] {
    var st=State{};
    var out:u8[>..]=[];
    consume_frames(m,encoded,st,"",out,true,false);
    return out;
}

fn decode(m:model::Model&,encoded:const f32[:])->u8[>..] {
    var st=State{};
    var out:u8[>..]=[];
    consume(m,encoded,st,"",out);
    return out;
}
