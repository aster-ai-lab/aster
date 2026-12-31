namespace encoder;
import std;
import math;
import src.model;

// Identical trailing input windows (typically zero padding) produce the
// same convolution row. Compare the entire receptive field, not its energy.
fn kept_rows(rows:i64,duplicates:i64)->i64
    requires rows>0 && rows<=12000 && duplicates>=0 && duplicates<rows
    ensures exact: result+duplicates==rows
    ensures nonempty: result>=1 && result<=rows
    ensures singleton: rows!=1 || result==1
{
    return rows-duplicates;
}

fn distinct_rows(x:const f32[:],stride:i64,step:i64,rows:i64)->i64 {
    assert(stride>0 && step>0 && rows>0 && ((rows-1)*step+3)*stride<=x.len);
    var duplicates:i64=0;
    var n=rows;
    while n>1
        invariant 1<=n && n<=rows
        decreases n
    {
        let a=(n-2)*step*stride;
        let b=a+step*stride;
        if x[a..a+3*stride]!=x[b..b+3*stride] { break; }
        n-=1;
        duplicates+=1;
    }
    return kept_rows(rows,duplicates);
}

// Flatten patches in channel, time, frequency order (the weight file layout).
fn conv(m:model::Model&,id:i64,x:const f32[:],freq:i64,channels:i64,st:i64,sf:i64,edge:i64)->f32[>..] {
    let total=(x.len/(freq*channels)-3)/st+1;
    let rows=distinct_rows(x,freq*channels,st,total);
    let width=(freq+2*edge-3)/sf+1;
    var patches=model::zeros(rows*width*channels*9);
    for i in 0..rows {
        for j in 0..width {
            for a in 0..3 {
                for b in 0..3 {
                    let col=j*sf+b-edge;
                    if col>=0 && col<freq {
                        let src=((i*st+a)*freq+col)*channels;
                        let dst=(i*width+j)*channels*9+a*3+b;
                        for k in 0..channels { patches[dst+9*k]=x[src+k]; }
                    }
                }
            }
        }
    }
    var out=model::linear(m,id,patches[..]);
    model::swoosh(out[..],true);
    if rows<total {
        let size=out.len/rows;
        out.resize(total*size,0.0);
        for r in rows..total {
            for j in 0..size { out[r*size+j]=out[(rows-1)*size+j]; }
        }
    }
    return out;
}

fn embed(m:model::Model&,mel:const f32[:],context:f32[>..]&,stream:bool)->f32[>..] {
    let a=conv(m,1,mel,80,1,1,1,1);
    let b=conv(m,3,a[..],80,8,2,2,0);
    let raw=conv(m,5,b[..],39,32,1,2,0);
    let offset:i64=if stream { 3 } else { 0 };
    let t=raw.len/2432-offset;
    var x:f32[>..]=[];
    if stream {
        if context.len==0 { context.resize(7296,0.0); }
        x.append(context[..]);
        context.resize(0);
        context.append(raw[(t-3)*2432..t*2432]);
    }
    x.append(raw[..]);
    let taps=m.embed_taps[..];
    let bias=model::tensor(m,6);
    var y=model::zeros(t*2432);
    for i in 0..t {
        for f in 0..19 {
            let dst=(i*19+f)*128;
            let row=y[dst..dst+128];
            for j in 0..128 { row[j]=bias[j]; }
            for u in max(0,3-i-offset)..min(7,t+3+offset-i) {
                for z in max(0,3-f)..min(7,22-f) {
                    let src=((i+offset+u-3)*19+f+z-3)*128;
                    let tap=(u*7+z)*128;
                    let input=x[src..src+128];
                    let weight=taps[tap..tap+128];
                    for j in 0..128 { row[j]+=input[j]*weight[j]; }
                }
            }
        }
    }
    var h=model::linear(m,9,y[..]);
    model::swoosh(h[..],false);
    var z=model::linear(m,11,h[..]);
    for i in 0..z.len { z[i]+=x[offset*2432+i]; }
    for i in 0..t { for j in 0..2432 { y[i*2432+(j%128)*19+j/128]=z[i*2432+j]; } }
    var out=model::linear(m,13,y[..]);
    model::norm(m,14,out[..]);
    let lang=model::tensor(m,793);
    for i in 0..out.len { out[i]+=lang[i%192]; }
    return out;
}

fn softmax(x:f32[:]) {
    var peak=x[0];
    for i in 1..x.len { peak=max(peak,x[i]); }
    var sum:f32=0.0;
    for i in 0..x.len {
        x[i]=exp(x[i]-peak);
        sum+=x[i];
    }
    for i in 0..x.len { x[i]/=sum; }
}

fn positions(t:i64,left:i64)->f32[>..] {
    var p=model::zeros((2*t-1+left)*48);
    let root:f32=6.92820323;
    for i in 0..2*t-1+left {
        let v:f32=i-t+1-left;
        let sign:f32=if v<0.0 { -1.0 } else { 1.0 };
        let angle=atan(sign*root*log(1.0+abs(v)/root)*0.1308996939);
        for j in 0..24 {
            p[i*48+j*2]=cos(angle*(j+1));
            p[i*48+j*2+1]=sin(angle*(j+1));
        }
        p[i*48+47]=1.0;
    }
    return p;
}

// Context units here are 50 Hz encoder rows, before stage subsampling.
fn retained(processed:i64)->i64
    requires processed>=0
    ensures bounded: result>=0 && result<=128
    ensures exact: processed>128 || result==processed
    ensures capped: processed<=128 || result==128
{
    if processed>128 { return 128; }
    return processed;
}

// History is serialized in layer order. Each operation consumes exactly
// its previous rows and writes a bounded suffix for the next chunk.
struct Cursor {
    pos:i64=0,
    left:i64=0,
    keep:i64=0,
    stream:bool=false,
    retain:bool=true,
}
fn history(cur:Cursor&,old:const f32[:],next:f32[>..]&,fresh:const f32[:],width:i64,causal:i64)->f32[>..] {
    var joined:f32[>..]=[];
    if cur.stream {
        let n=if causal>0 { causal } else { cur.left };
        if old.len==0 { joined.resize(n*width,0.0); }
        else {
            joined.append(old[cur.pos..cur.pos+n*width]);
            cur.pos+=n*width;
        }
    }
    joined.append(fresh);
    if cur.stream && cur.retain {
        let n=if causal>0 { causal } else { cur.keep };
        next.append(joined[joined.len-n*width..]);
    }
    return joined;
}

// Each layer shares one attention map across three value projections.
fn scores(m:model::Model&,base:i64,x:const f32[:],t:i64,pe:const f32[:],cur:Cursor&,old:const f32[:],next:f32[>..]&)->f32[>..] {
    let a=model::linear(m,base+4,x);
    let pos=model::project(m,base+5,-1,pe);
    let d=a.len/t;
    let heads=d/68;
    let len_k=t+cur.left;
    var keys=model::zeros(heads*32*t);
    for i in 0..t {
        for j in 0..heads*32 { keys[i*heads*32+j]=a[i*d+heads*32+j]; }
    }
    let all_keys=history(cur,old,next,keys[..],heads*32,0);
    var weights=model::zeros(heads*t*len_k);
    for h in 0..heads {
        for i in 0..t {
            let row=(h*t+i)*len_k;
            let q=i*d+h*32;
            let r=i*d+heads*64+h*4;
            for j in 0..len_k {
                let k=j*heads*32+h*32;
                let p=((t-1-i+j)*heads+h)*4;
                weights[row+j]=model::dot(a[q..q+32],all_keys[k..k+32])+model::dot(a[r..r+4],pos[p..p+4]);
            }
            softmax(weights[row..row+len_k]);
        }
    }
    return weights;
}

fn residual(m:model::Model&,id:i64,x:f32[:],h:const f32[:]) {
    let y=model::linear(m,id,h);
    assert(x.len==y.len);
    for j in 0..x.len { x[j]+=y[j]; }
}
fn feed(m:model::Model&,id:i64,x:f32[:]) {
    var h=model::linear(m,id,x[..]);
    model::swoosh(h[..],false);
    residual(m,id+2,x[..],h[..]);
}
fn attend(m:model::Model&,id:i64,x:f32[:],t:i64,w:const f32[:],gated:bool,cur:Cursor&,old:const f32[:],next:f32[>..]&) {
    let z=model::linear(m,id,x[..]);
    let d=if gated { z.len/(3*t) } else { z.len/t };
    let width=if gated { d } else { 12 };
    var values=model::zeros(t*d);
    var out=model::zeros(t*d);
    for i in 0..t {
        for c in 0..d {
            if gated {
                let p=i*3*d+c;
                values[i*d+c]=tanh(z[p])*z[p+d];
            } else { values[i*d+c]=z[i*d+c]; }
        }
    }
    let all_values=history(cur,old,next,values[..],d,0);
    let len_k=t+cur.left;
    for h in 0..d/width {
        for i in 0..t {
            for j in 0..len_k {
                let v=w[(h*t+i)*len_k+j];
                for c in h*width..(h+1)*width { out[i*d+c]+=v*all_values[j*d+c]; }
            }
        }
    }
    if gated {
        for i in 0..t {
            for c in 0..d { out[i*d+c]*=z[(3*i+2)*d+c]; }
        }
    }
    residual(m,id+2,x[..],out[..]);
}

fn temporal(m:model::Model&,id:i64,x:f32[:],t:i64,cur:Cursor&,old:const f32[:],next:f32[>..]&) {
    let d=x.len/t;
    let z=model::linear(m,id,x[..]);
    var g=model::zeros(x.len);
    var y=model::zeros(x.len);
    for i in 0..t {
        for j in 0..d {
            let p=i*2*d+j;
            g[i*d+j]=z[p]/(1.0+exp(-z[p+d]));
        }
    }
    let edge=model::tensor(m,id+1);
    let cb=model::tensor(m,id+2);
    let cw=model::tensor(m,id+3);
    let fb=model::tensor(m,id+4);
    let fw=model::tensor(m,id+5);
    let k=fw.len/d;
    let l=k/2;
    let past=history(cur,old,next,g[..],d,l);
    let back=if cur.stream { l } else { 0 };
    for i in 0..t {
        for j in 0..d {
            var a=cb[j];
            var b=fb[j];
            var gain:f32=1.0;
            if i<k { gain+=edge[j*k+i]; }
            if i+k>=t { gain+=edge[(d+j)*k+i+k-t]; }
            for u in max(0,l-i)..min(k,t+l-i) {
                let v=g[(i+u-l)*d+j];

                b+=v*fw[j*k+u];
            }
            for u in max(0,l-i-back)..l+1 { a+=past[(i+u+back-l)*d+j]*cw[j*(l+1)+u]; }
            y[i*d+j]=a+gain*b;
        }
    }
    model::swoosh(y[..],true);
    residual(m,id+7,x[..],y[..]);
}

fn blend(x:f32[:],orig:const f32[:],weight:const f32[:]) {
    for i in 0..x.len { x[i]=orig[i]+(x[i]-orig[i])*weight[i%weight.len]; }
}
fn layer(m:model::Model&,base:i64,x:f32[:],t:i64,pe:const f32[:],cur:Cursor&,old:const f32[:],next:f32[>..]&) {
    var orig:f32[>..]=[];
    orig.append(x[..]);
    let w=scores(m,base,x[..],t,pe,cur,old,next);
    feed(m,base+15,x[..]);
    attend(m,base+27,x[..],t,w[..],true,cur,old,next);
    attend(m,base+7,x[..],t,w[..],false,cur,old,next);
    temporal(m,base+31,x[..],t,cur,old,next);
    feed(m,base+19,x[..]);
    blend(x[..],orig[..],model::tensor(m,base+2));
    attend(m,base+11,x[..],t,w[..],false,cur,old,next);
    temporal(m,base+40,x[..],t,cur,old,next);
    feed(m,base+23,x[..]);
    model::norm(m,base+48,x[..]);
    blend(x[..],orig[..],model::tensor(m,base+1));
}

fn pool(x:const f32[:],t:i64,bias:const f32[:])->f32[>..] {
    let d=x.len/t;
    let n=bias.len;
    let rows=(t+n-1)/n;
    var w:f32[>..]=[];
    w.append(bias);
    softmax(w[..]);
    var out=model::zeros(rows*d);
    for i in 0..rows {
        for a in 0..n {
            let row=min(i*n+a,t-1);
            for j in 0..d { out[i*d+j]+=w[a]*x[row*d+j]; }
        }
    }
    return out;
}

fn encode(m:model::Model&,mel:const f32[:])->f32[>..] {
    var context:f32[>..]=[];
    var next:f32[>..]=[];
    var empty:f32[>..]=[];
    return chunk(m,mel,context,empty[..],next,-1);
}

fn chunk(m:model::Model&,mel:const f32[:],context:f32[>..]&,old:const f32[:],next:f32[>..]&,processed:i64)->f32[>..] {
    return run_chunk(m,mel,context,old,next,processed,true);
}

fn run_chunk(m:model::Model&,mel:const f32[:],context:f32[>..]&,old:const f32[:],next:f32[>..]&,processed:i64,retain:bool)->f32[>..] {
    let start=embed(m,mel,context,processed>=0);
    var cur=Cursor{stream:processed>=0,retain:retain};
    let t=start.len/192;
    let first:i64[6]=[16,117,219,371,523,675];
    let count:i64[6]=[2,2,3,3,3,2];
    let width:i64[6]=[192,256,384,512,384,256];
    var full=model::zeros(t*512);
    for i in 0..t { for j in 0..192 { full[i*512+j]=start[i*192+j]; } }
    // Retain high channels from wider stages while refining low channels.
    for s in 0..6 {
        let d=width[s];
        let base=first[s];
        var x=model::zeros(t*d);
        for i in 0..t { for j in 0..d { x[i*d+j]=full[i*512+j]; } }
        var y:f32[>..]=[];
        if s==0 { y.append(x[..]); }
        else { y=pool(x[..],t,model::tensor(m,base-1)); }
        let rows=y.len/d;
        if cur.stream {
            let factor=t/rows;
            cur.left=retained(processed)/factor;
            cur.keep=retained(processed+t)/factor;
        }
        let pe=positions(rows,cur.left);
        for l in 0..count[s] { layer(m,base+l*50,y[..],rows,pe[..],cur,old,next); }
        if s==0 { x=copy(y); }
        else {
            let ds=m.weights[base-1].rows;
            let gate=model::tensor(m,base+50*count[s]);
            for i in 0..t {
                for j in 0..d {
                    let a=x[i*d+j];
                    x[i*d+j]=a+(y[(i/ds)*d+j]-a)*gate[j];
                }
            }
        }
        for i in 0..t { for j in 0..d { full[i*512+j]=x[i*d+j]; } }
    }
    assert(cur.pos==old.len);
    return pool(full[..],t,model::tensor(m,776));
}
