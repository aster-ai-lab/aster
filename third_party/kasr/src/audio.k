namespace audio;
import std;
import math;
import binary;
import src.model;

fn sample(raw:i32)->i32
    requires raw>=0 && raw<=65535
    ensures signed: result>=-32768 && result<=32767
    ensures positive: raw>32767 || result==raw
    ensures negative: raw<=32767 || result==raw-65536
{
    if raw>32767 { return raw-65536; }
    return raw;
}
fn frame_count(n:i64)->i64
    requires n>=0 && n<=960000
    ensures bounded: result>=0 && result<=6000
    ensures nearest: result*160<=n+80 && result*160>n-80
{ return (n+80)/160; }

// RIFF chunks can include padding and non-audio metadata.
fn wav(b:const u8[:])->const u8[:] {
    if b.len<12 || b[..4]!="RIFF" || b[8..12]!="WAVE" || (binary::u32le(b,4) as i64)+8!=b.len { return b[..0]; }
    var p:i64=12;
    var format=false;
    while p+8<=b.len {
        let size:i64=binary::u32le(b,p+4);
        let name=b[p..p+4];
        p+=8;
        if size>b.len-p { return b[..0]; }
        if name=="fmt " {
            if size<16 || binary::u16le(b,p)!=1 || binary::u16le(b,p+2)!=1 ||
               binary::u32le(b,p+4)!=16000 || binary::u32le(b,p+8)!=32000 ||
               binary::u16le(b,p+12)!=2 || binary::u16le(b,p+14)!=16 { return b[..0]; }
            format=true;
        }
        if name=="data" && format && size%2==0 { return b[p..p+size]; }
        p+=size+size%2;
    }
    return b[..0];
}

fn spectrum(re:f32[:],im:f32[:],cosine:const f32[:],sine:const f32[:]) {
    var j:i64=0;
    for i in 1..512 {
        var bit:i64=256;
        while j>=bit { j-=bit; bit/=2; }
        j+=bit;
        if i<j {
            let z=re[i];
            re[i]=re[j];
            re[j]=z;
        }
    }
    var half:i64=1;
    while half<=256 {
        let step=256/half;
        for group in 0..step {
            for k in 0..half {
                let i=2*half*group+k;
                let r=i+half;
                let c=cosine[k*step];
                let s=sine[k*step];
                let a=c*re[r]-s*im[r];
                let b=s*re[r]+c*im[r];
                re[r]=re[i]-a;
                im[r]=im[i]-b;
                re[i]+=a;
                im[i]+=b;
            }
        }
        half*=2;
    }
    for i in 0..256 { re[i]=re[i]*re[i]+im[i]*im[i]; }
}

// 25 ms Povey windows, 10 ms hop, reflected endpoints, 80 mel bands.
fn features(pcm:const u8[:])->f32[>..] {
    return range_features(pcm,0,frame_count(pcm.len/2));
}
fn prepare_tables(cache:f32[>..]&){
    if cache.len!=0 { return; }
    cache.resize(400+256+256+80*256,0.0);
    let tau:f64=6.283185307179586; let low:f64=log(720.0/700.0); let delta=(log(8300.0/700.0)-low)/81.0;
    for j in 0..400 { cache[j]=pow(0.5-0.5*cos(tau*j/399.0),0.85) as! f32; }
    for i in 0..256 { cache[400+i]=cos(tau*i/512.0) as! f32; cache[656+i]=-sin(tau*i/512.0) as! f32; let m=(log(1.0+i*31.25/700.0)-low)/delta; for j in 0..80 { cache[912+j*256+i]=max(0.0,1.0-abs(m-j-1.0)) as! f32; } }
}
fn range_features(pcm:const u8[:],first:i64,limit:i64)->f32[>..] { var cache:f32[>..]=[]; return range_features_cached(pcm,first,limit,cache); }
fn range_features_cached(pcm:const u8[:],first:i64,limit:i64,cache:f32[>..]&)->f32[>..] {
    let n=pcm.len/2; assert(n>=2480 && n<=960000 && first>=0 && first<=limit && limit<=frame_count(n)); prepare_tables(cache);
    let window=cache[..400]; let cosine=cache[400..656]; let sine=cache[656..912]; let bank=cache[912..];
    var out=model::zeros((limit-first)*80);
    for r in first..limit {
        var re:f32[512]=[0.0;512]; var im:f32[512]=[0.0;512]; var mean:f32=0.0;
        for j in 0..400 { var p=r*160-120+j; if p<0 { p=-1-p; } if p>=n { p=2*n-1-p; } re[j]=sample(binary::u16le(pcm,2*p))/32768.0; mean+=re[j]; }
        if mean==0.0 { var silent=true; for j in 0..400 { if re[j]!=0.0 { silent=false; break; } } if silent { let floor_energy:f32=0.00000011920928955; let floor_log=log(floor_energy); for j in 0..80 { out[(r-first)*80+j]=floor_log; } continue; } }
        mean/=400.0; var prev=re[0]-mean;
        for j in 0..400 { let x=re[j]-mean; re[j]=(x-0.97*prev)*window[j]; prev=x; }
        spectrum(re[..],im[..],cosine[..],sine[..]);
        for j in 0..80 { let e=model::dot(re[..256],bank[j*256..(j+1)*256]); out[(r-first)*80+j]=log(max(e,0.00000011920928955)); }
    }
    return out;
}
