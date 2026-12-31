namespace hotwords;
import std;
import src.model;
import text.unicode;

// Optional TAB separates canonical spelling and a complete local alias.
// Require context for homophones. Single syllables are never rewritten.
fn alias_size(canonical:i64,alias:i64)->bool
    requires canonical>=0 && canonical<=4096 && alias>=0 && alias<=4096
    ensures limit: !result || (canonical>=3 && alias>=3 && canonical+alias<=95)
    ensures allowed: result==(canonical>=3 && alias>=3 && canonical+alias<=95)
{ return canonical>=3 && alias>=3 && canonical+alias<=95; }

fn contextual(term:const u8[:])->bool {
    var count:i64=0;
    each_utf8(term) {
        if (it>=0x4e00 && it<=0x9fff) || (it>=65 && it<=90) || (it>=97 && it<=122) || (it>=48 && it<=57) { count+=1; }
        else if it!=32 { return false; }
    }
    return count>=3 && term[0]!=32 && term[term.len-1]!=32;
}

fn valid(words:const u8[:])->bool {
    if words.len>4096 || !unicode::valid_utf8(words) { return false; }
    var start:i64=0;
    var tab:i64= -1;
    for i in 0..words.len+1 {
        if i==words.len || words[i]==10 || words[i]==13 {
            if i-start>96 { return false; }
            if tab>=0 {
                if !alias_size(tab-start,i-tab-1) { return false; }
                if !contextual(words[start..tab]) || !contextual(words[tab+1..i]) { return false; }
            }
            start=i+1;
            tab= -1;
        } else if words[i]==9 {
            if tab>=0 { return false; }
            tab=i;
        } else if words[i]<32 { return false; }
    }
    return true;
}

fn vocabulary(words:const u8[:],out:u8[>..]&) {
    out.resize(0);
    var alias=false;
    for i in 0..words.len {
        if words[i]==9 { alias=true; }
        if words[i]==10 || words[i]==13 { alias=false; }
        if !alias { out.push(words[i]); }
    }
}

fn fold(b:u8)->u8 {
    if b>=65 && b<=90 { return b+32; }
    return b;
}

fn same(a:const u8[:],b:const u8[:])->bool {
    if a.len!=b.len { return false; }
    for i in 0..a.len { if fold(a[i])!=fold(b[i]) { return false; } }
    return true;
}

// Compare the rendered piece against all possible continuations, allowing
// different tokenizations and never summing duplicate hints.
fn bonus(phrase:const u8[:],tail:const u8[:],part:const u8[:],space:bool)->f32 {
    if part.len==0 || part.len>phrase.len { return 0.0; }
    var score:f32=0.0;
    for p in 0..phrase.len-part.len+1 {
        if fold(phrase[p])!=fold(part[0]) { continue; }
        if !same(phrase[p..p+part.len],part) { continue; }
        if p==0 {
            if part[0]>=128 { score=max(score,7.0); }
            else if part.len>=2 && space { score=max(score,1.25); }
            else if space { score=max(score,0.45); }
        } else {
            var n=p;
            if space {
                if phrase[p-1]!=32 { continue; }
                n-=1;
            }
            if n>0 && n<=tail.len && same(phrase[..n],tail[tail.len-n..]) {
                let before=tail.len-n;
                if phrase[0]<128 && before>0 {
                    let c=fold(tail[before-1]);
                    if c>=97 && c<=122 { continue; }
                }
                // A single Chinese character is weak evidence. English
                // continuations must start at a word boundary.
                var boost:f32=if phrase[0]>=128 { 10.0 } else { 9.0 };
                if part[0]!=phrase[p] { boost-=0.3; }
                boost=min(12.0,boost+min(part.len,4)*0.6);
                score=max(score,boost);
            }
        }
    }
    return score;
}

// Weak Mandarin priors at utterance and code-switch boundaries only.
// Never override a blank or inject text after decoding.
fn boundary_score(part:const u8[:],tail:const u8[:],separator:bool)->f32 {
    if tail.len==0 {
        if part=="请" || part=="打" { return 3.5; }
    } else if separator && word_byte(tail[tail.len-1]) && part=="的" {
        return 4.0;
    }
    return 0.0;
}

// Weak preferences for a copula after an intensifier and a suitability
// predicate after a weather noun. Only compete with the confusable token.
fn mandarin_score(tail:const u8[:],winner:const u8[:],part:const u8[:])->f32 {
    if tail.len<6 { return 0.0; }
    let end=tail[tail.len-6..];
    if winner=="实" && part=="是" && tail[tail.len-3..]=="真" {
        if end=="天真" || end=="可真" || end=="还真" || end=="也真" { return 1.25; }
    }
    if winner=="是" && part=="适" {
        if end=="晴天" || end=="雨天" || end=="冬天" || end=="夏天" || end=="天气" { return 0.75; }
    }
    return 0.0;
}

fn select_token(m:model::Model&,logits:const f32[:],best:i64,words:const u8[:],tail:const u8[:])->i64 {
    if best==0 { return best; }
    let raw_best=m.text[m.tokens[best]..m.tokens[best+1]];
    let separator=raw_best=="▁";
    if words.len==0 && tail.len>0 && !separator && raw_best!="实" && raw_best!="是" { return best; }
    var winner=best;
    var high=logits[best];
    for id in 3..logits.len {
        if logits[id]+12.0<high { continue; }
        let raw=m.text[m.tokens[id]..m.tokens[id+1]];
        let space=raw.len>=3 && raw[..3]=="▁";
        let part=raw[if space { 3 } else { 0 }..];
        let adjusted=logits[id]+boundary_score(part,tail,separator)+mandarin_score(tail,raw_best,part);
        if adjusted>high { high=adjusted; winner=id; }
        var start:i64=0;
        for i in 0..words.len+1 {
            if i==words.len || words[i]==10 || words[i]==13 {
                let score=logits[id]+bonus(words[start..i],tail,part,space);
                if score>high { high=score; winner=id; }
                start=i+1;
            }
        }
    }
    return winner;
}

// Restore spelling only for complete matches. Never replace a near miss.
fn word_byte(c:u8)->bool {
    return (c>=65 && c<=90) || (c>=97 && c<=122) || (c>=48 && c<=57) || c==95;
}

fn restore_case(out:u8[:],words:const u8[:]) {
    var start:i64=0;
    for i in 0..words.len+1 {
        if i==words.len || words[i]==10 || words[i]==13 {
            let phrase=words[start..i];
            let n=phrase.len;
            if n>0 && n<=out.len {
                for pos in 0..out.len-n+1 {
                    if pos>0 && word_byte(out[pos-1]) { continue; }
                    if pos+n<out.len && word_byte(out[pos+n]) { continue; }
                    if same(phrase,out[pos..pos+n]) {
                        for k in 0..n { out[pos+k]=phrase[k]; }
                    }
                }
            }
            start=i+1;
        }
    }
}

// Longest complete alias wins. Never rescan generated text.
fn render(text:const u8[:],words:const u8[:],out:u8[>..]&) {
    var pos:i64=0;
    while pos<text.len {
        var used:i64=0;
        var left:i64=0;
        var right:i64=0;
        var start:i64=0;
        var tab:i64= -1;
        for i in 0..words.len+1 {
            if i==words.len || words[i]==10 || words[i]==13 {
                if tab>=0 {
                    let alias=words[tab+1..i];
                    let n=alias.len;
                    if n>used && n<=text.len-pos && same(alias,text[pos..pos+n]) {
                        let prefix=word_byte(alias[0]) && pos>0 && word_byte(text[pos-1]);
                        let suffix=word_byte(alias[n-1]) && pos+n<text.len && word_byte(text[pos+n]);
                        if !prefix && !suffix { used=n; left=start; right=tab; }
                    }
                }
                start=i+1;
                tab= -1;
            } else if words[i]==9 { tab=i; }
        }
        if used==0 { out.push(text[pos]); pos+=1; }
        else { out.append(words[left..right]); pos+=used; }
    }
}
