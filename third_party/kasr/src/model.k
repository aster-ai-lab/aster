namespace model;
import std;
import binary;
import crypto;
import math;

const WEIGHT_BYTES = 49852403;

struct Tensor {
    width: i64,
    rows: i64,
    start: i64,
    packed: i64 = -1,
}
root struct Model {
    weights: Tensor[>..]=[],
    data: f32[>..]=[],
    codes: u8[>..]=[],
    tokens: i64[>..]=[],
    text: u8[>..]=[],
    embed_taps: f32[>..]=[],
    feature_cache: f32[>..]=[],
}

fn nibble(code:i32)->i32
    requires code >= 0 && code <= 15
    ensures bounds: result >= -8 && result <= 7
    ensures offset: result == code - 8
{ return code - 8; }

fn half(h:u16)->f32 {
    let e=(h >> 10) & 31;
    let m=h & 1023;
    let sign:f32=if h>=32768 { -1.0 } else { 1.0 };
    if e==0 { return sign*m/16777216.0; }
    return sign*binary::f32_of_bits(((e as u32 + 112)<<23) | (m as u32 << 13));
}

fn skip_string(b:const u8[:],p:i64)->i64 {
    return p+2+binary::u16le(b,p);
}

// Ordinals below apply only to this exact TZF6 artifact. Authenticate layout
// before reading any dimension, tensor length or token offset.
fn load(m:Model&,b:const u8[:])->bool {
    if m.weights.len!=0 || b.len!=WEIGHT_BYTES || b[..4]!="TZF6" { return false; }
    var hash:u8[>..]=[];
    crypto::sha256_hex(b,hash);
    if hash[..]!="77e634e6b16298862169df056b9f279dc9d4fd13f982eccc4f690c86a35e1bdd" { return false; }
    var p:i64=8;
    for i in 0..66 { p=skip_string(b,p)+4; }
    let nt:i64=binary::u32le(b,p);
    p+=4;
    // A bilingual vocabulary also contains pieces reserved for zh-Hant.
    var excluded:u8[>..]=[];
    excluded.resize(1114112,0);
    for i in 0..nt {
        let value=skip_string(b,p);
        let end=skip_string(b,value);
        let key=b[p+2..value];
        if key=="lang.1.own" {
            each_utf8(b[value+2..end]) { if excluded[it]==0 { excluded[it]=1; } }
        }
        if key=="lang.0.own" {
            each_utf8(b[value+2..end]) { excluded[it]=2; }
        }
        p=end;
    }
    assert(binary::u32le(b,p)==795);
    p+=4;
    for id in 0..795 {
        p=skip_string(b,p);
        let q=b[p];
        let rank:i64=b[p+1];
        p+=2;
        var rows:i64=1;
        var cols:i64=1;
        for j in 0..rank {
            let dim:i64=binary::u32le(b,p);
            if j==0 { rows=dim; } else { cols*=dim; }
            p+=4;
        }
        var w=Tensor{width:cols,rows:rows,start:m.data.len};
        // Only the first language block is used for zh-Hans.
        if id==777 || id==790 { w.rows=7200; }
        // Keep the large, single-use encoder projections in packed INT4.
        let packed=q==1 && b[p]==4 && rows>=32 && cols>=48 && id<776;
        if !packed && id!=777 { m.data.resize(w.start+w.rows*cols,0.0); }
        if q==0 {
            p=(p+3)/4*4;
            for i in 0..w.rows*cols { m.data[w.start+i]=binary::f32_of_bits(binary::u32le(b,p+4*i)); }
            p+=4*rows*cols;
        } else {
            let bits:i64=b[p];
            let g:i64=binary::u32le(b,p+1);
            let step:i64=if b[p+5]==1 { 2 } else { 4 };
            p=(p+9)/4*4;
            let stride=(cols+g-1)/g*g;
            let scales=(p+(stride*rows*bits+7)/8+3)/4*4;
            // Decoder lookups touch only two vocabulary rows per label.
            if id==777 {
                assert(g==512 && bits==8 && step==4);
                w.packed=m.codes.len;
                m.codes.append(b[p..p+w.rows*512]);
                for i in 0..w.rows {
                    m.data.push(binary::f32_of_bits(binary::u32le(b,scales+4*i)));
                }
                p=scales+rows*4;
                m.weights.push(w);
                continue;
            }
            if packed {
                assert(g==64 && step==2);
                w.packed=m.codes.len;
                m.codes.append(b[p..p+stride*rows/2]);
                for i in 0..stride*rows/g {
                    m.data.push(half(binary::u16le(b,scales+2*i)));
                }
                p=scales+step*(stride/g)*rows;
                m.weights.push(w);
                continue;
            }
            for r in 0..w.rows {
                for j in 0..stride/g {
                    let base=r*stride+j*g;
                    let a=scales+step*(base/g);
                    let scale=if step==2 { half(binary::u16le(b,a)) } else { binary::f32_of_bits(binary::u32le(b,a)) };
                    let n=min(g,cols-j*g);
                    for k in 0..n {
                        let i=base+k;
                        var v:i32=0;
                        if bits==4 {
                            let pair:i32=b[p+i/2];
                            v=nibble(if i%2==0 { pair%16 } else { pair/16 });
                        } else {
                            v=b[p+i];
                            if v>=128 { v-=256; }
                        }
                        m.data[w.start+r*cols+j*g+k]=scale*v;
                    }
                }
            }
            p=scales+step*(stride/g)*rows;
        }
        m.weights.push(w);
    }
    assert(p==49743968);
    p+=4;
    for i in 0..7200 {
        let end=skip_string(b,p);
        var blocked=false;
        each_utf8(b[p+2..end]) { if excluded[it]==1 { blocked=true; } }
        if blocked { m.data[m.weights[789].start+i]=-1.0e20; }
        m.tokens.push(m.text.len);
        m.text.append(b[p+2..end]);
        p=end;
    }
    m.tokens.push(m.text.len);
    let tapw=m.weights[7];
    assert(tapw.width==49 && tapw.rows==128 && tapw.packed<0);
    m.embed_taps.resize(49*128,0.0);
    for j in 0..128 { for a in 0..49 { m.embed_taps[a*128+j]=m.data[tapw.start+j*49+a]; } }
    return true;
}

fn tensor(m:Model&,id:i64)->const f32[:] {
    let w=m.weights[id];
    assert(w.packed<0);
    return m.data[w.start..w.start+w.rows*w.width];
}

fn zeros(n:i64)->f32[>..] {
    var y:f32[>..]=[];
    y.resize(n,0.0);
    return y;
}

fn dot(x:const f32[:],y:const f32[:])->f32
    requires x.len==y.len
{
    assert(x.len==y.len);
    var sum:f32=0.0;
    for i in 0..x.len { sum+=x[i]*y[i]; }
    return sum;
}

fn embedding(m:Model&,id:i64,out:f32[:]) {
    let w=m.weights[777];
    assert(id>=0 && id<w.rows && out.len==512);
    let base=w.packed+id*512;
    let scale=m.data[w.start+id];
    for j in 0..512 {
        let v:i32=m.codes[base+j];
        out[j]=(if v<128 { v } else { v-256 })*scale;
    }
}

// Pass exact-size slices so the compiler can vectorize unpacking.
fn expand_group(codes:const u8[:],out:f32[:],scale:f32) {
    assert(codes.len==32 && out.len==64);
    for i in 0..32 {
        let v:i32=codes[i];
        out[2*i]=nibble(v & 15)*scale;
        out[2*i+1]=nibble(v >> 4)*scale;
    }
}

// The remainder loop handles exactly the rows outside the four-row tiles.
fn tiled_rows(rows:i64)->i64
    requires rows>=0 && rows<=960000
    ensures bounded: result>=0 && result<=rows && rows-result<4
    ensures aligned: result%4==0
    ensures complete: result==rows/4*4
{ return rows/4*4; }

fn project_row(x:const f32[:],temp:const f32[:],out:f32[:],offset:f32,t:i64,d:i64,n:i64,r:i64,tiled:i64) {
    for group in 0..tiled/4 {
        let i=group*4;
        let a=x[i*d..(i+1)*d];
        let b=x[(i+1)*d..(i+2)*d];
        let c=x[(i+2)*d..(i+3)*d];
        let e=x[(i+3)*d..(i+4)*d];
        var sa:f32=0.0;
        var sb:f32=0.0;
        var sc:f32=0.0;
        var se:f32=0.0;
        assert(a.len==d && b.len==d && c.len==d && e.len==d && temp.len==d);
        for j in 0..d {
            let v=temp[j];
            sa+=v*a[j];
            sb+=v*b[j];
            sc+=v*c[j];
            se+=v*e[j];
        }
        out[i*n+r]=sa+offset;
        out[(i+1)*n+r]=sb+offset;
        out[(i+2)*n+r]=sc+offset;
        out[(i+3)*n+r]=se+offset;
    }
    for i in tiled..t {
        out[i*n+r]=dot(x[i*d..(i+1)*d],temp[..])+offset;
    }
}

// Only dispatch complete four-by-four tiles. The existing row kernel
// handles every other shape, including the last partial time block.
fn use_tile4(t:i64,n:i64)->bool
    requires t>=0 && t<=960000 && n>=0 && n<=960000
    ensures complete: result==(t>=4 && n>=4 && t%4==0 && n%4==0)
    ensures coverage: !result || (t/4*4==t && n/4*4==n)
    ensures last: !result || ((n/4-1)*4+3==n-1 && (t/4-1)*4+3==t-1)
{ return t>=4 && n>=4 && t%4==0 && n%4==0; }

// Compute four output channels together to reuse each input load.
// Keep scalar accumulators independent for vectorization by the K backend.
fn tile4(x:const f32[:],weights:const f32[:],out:f32[:],bias:const f32[:],d:i64,n:i64,r:i64,tiled:i64) {
    let w0=weights[..d];
    let w1=weights[d..2*d];
    let w2=weights[2*d..3*d];
    let w3=weights[3*d..4*d];
    for group in 0..tiled/4 {
        let i=4*group;
        let a0=x[i*d..(i+1)*d];
        let a1=x[(i+1)*d..(i+2)*d];
        let a2=x[(i+2)*d..(i+3)*d];
        let a3=x[(i+3)*d..(i+4)*d];
        assert(a0.len==d && w0.len==d && a1.len==d && w1.len==d && a2.len==d && w2.len==d && a3.len==d && w3.len==d);
        var s00:f32=0.0;
        var s01:f32=0.0;
        var s02:f32=0.0;
        var s03:f32=0.0;
        var s10:f32=0.0;
        var s11:f32=0.0;
        var s12:f32=0.0;
        var s13:f32=0.0;
        var s20:f32=0.0;
        var s21:f32=0.0;
        var s22:f32=0.0;
        var s23:f32=0.0;
        var s30:f32=0.0;
        var s31:f32=0.0;
        var s32:f32=0.0;
        var s33:f32=0.0;
        for j in 0..d {
            s00+=w0[j]*a0[j];
            s01+=w1[j]*a0[j];
            s02+=w2[j]*a0[j];
            s03+=w3[j]*a0[j];
            s10+=w0[j]*a1[j];
            s11+=w1[j]*a1[j];
            s12+=w2[j]*a1[j];
            s13+=w3[j]*a1[j];
            s20+=w0[j]*a2[j];
            s21+=w1[j]*a2[j];
            s22+=w2[j]*a2[j];
            s23+=w3[j]*a2[j];
            s30+=w0[j]*a3[j];
            s31+=w1[j]*a3[j];
            s32+=w2[j]*a3[j];
            s33+=w3[j]*a3[j];
        }
        out[(i+0)*n+r]=s00+bias[0];
        out[(i+0)*n+r+1]=s01+bias[1];
        out[(i+0)*n+r+2]=s02+bias[2];
        out[(i+0)*n+r+3]=s03+bias[3];
        out[(i+1)*n+r]=s10+bias[0];
        out[(i+1)*n+r+1]=s11+bias[1];
        out[(i+1)*n+r+2]=s12+bias[2];
        out[(i+1)*n+r+3]=s13+bias[3];
        out[(i+2)*n+r]=s20+bias[0];
        out[(i+2)*n+r+1]=s21+bias[1];
        out[(i+2)*n+r+2]=s22+bias[2];
        out[(i+2)*n+r+3]=s23+bias[3];
        out[(i+3)*n+r]=s30+bias[0];
        out[(i+3)*n+r+1]=s31+bias[1];
        out[(i+3)*n+r+2]=s32+bias[2];
        out[(i+3)*n+r+3]=s33+bias[3];
    }
}

fn project(m:Model&,id:i64,bias:i64,x:const f32[:])->f32[>..] {
    let w=m.weights[id];
    let d=w.width;
    let n=w.rows;
    let t=x.len/d;
    assert(t*d==x.len);
    if w.packed>=0 {
        let groups=(d+63)/64;
        // Keep at most four unpacked rows live across all time steps.
        let tiled=tiled_rows(t);
        let wide=use_tile4(t,n);
        var temp=zeros(if wide { 4*d } else { d });
        var offsets:f32[4]=[0.0;4];
        var out=zeros(n*t);
        let biases=tensor(m,max(0,bias));
        for r in 0..n {
            let slot=if wide { r%4*d } else { 0 };
            for g in 0..groups {
                let index=r*groups+g;
                let scale=m.data[w.start+index];
                let dst=64*g+slot;
                let src=w.packed+32*index;
                if 64*g+64<=d {
                    expand_group(m.codes[src..src+32],temp[dst..dst+64],scale);
                } else {
                    for k in 0..(d-64*g)/2 {
                        let pair:i32=m.codes[src+k];
                        temp[dst+2*k]=nibble(pair & 15)*scale;
                        temp[dst+2*k+1]=nibble(pair >> 4)*scale;
                    }
                }
            }
            let offset:f32=if bias>=0 { biases[r] } else { 0.0 };
            if wide {
                offsets[r%4]=offset;
                if r%4==3 { tile4(x,temp[..],out[..],offsets[..],d,n,r-3,tiled); }
            } else { project_row(x,temp[..],out[..],offset,t,d,n,r,tiled); }
        }
        return out;
    }
    if id==790 && bias==789 && t==1 {
        let weights=tensor(m,id);
        let offsets=tensor(m,bias);
        var out=zeros(n);
        for j in 0..n {
            out[j]=offsets[j];
            if offsets[j]!= -1.0e20 { out[j]+=dot(x,weights[j*d..(j+1)*d]); }
        }
        return out;
    }
    return multiply(x,tensor(m,id),tensor(m,max(0,bias)),bias>=0,t,d,n);
}

fn multiply(x:const f32[:],weights:const f32[:],b:const f32[:],use_bias:bool,t:i64,d:i64,n:i64)->f32[>..] {

    var y=zeros(n*t);
    if t>=4 && d>=64 {
        let tiled=tiled_rows(t);
        if use_tile4(t,n) {
            let zero:f32[4]=[0.0;4];
            for tile in 0..n/4 {
                let r=tile*4;
                let offsets=if use_bias { b[r..r+4] } else { zero[..] };
                tile4(x,weights[r*d..(r+4)*d],y[..],offsets,d,n,r,tiled);
            }
            return y;
        }
        for r in 0..n {
            let offset:f32=if use_bias { b[r] } else { 0.0 };
            project_row(x,weights[r*d..(r+1)*d],y[..],offset,t,d,n,r,tiled);
        }
        return y;
    }
    for i in 0..t {
        let row=x[i*d..(i+1)*d];
        for j in 0..n {
            var a=dot(row,weights[j*d..(j+1)*d]);
            if use_bias { a+=b[j]; }
            y[i*n+j]=a;
        }
    }
    return y;
}
fn linear(m:Model&,id:i64,x:const f32[:])->f32[>..] {
    return project(m,id,id-1,x);
}
fn swoosh(x:f32[:],right:bool) {
    let shift:f32=if right { 1.0 } else { 4.0 };
    let offset:f32=if right { 0.3132617 } else { 0.035 };
    for i in 0..x.len {
        let v=x[i]-shift;
        x[i]=max(v,0.0)+log(1.0+exp(-abs(v)))-0.08*x[i]-offset;
    }
}
fn norm(m:Model&,id:i64,x:f32[:]) {
    let b=tensor(m,id+1);
    let k=exp(tensor(m,id)[0]);
    let d=b.len;
    for i in 0..x.len/d {
        var ss:f32=0.0;
        for j in 0..d {
            let v=x[i*d+j]-b[j];
            ss+=v*v;
        }
        let scale=k/sqrt(ss/d);
        for j in 0..d { x[i*d+j]*=scale; }
    }
}
