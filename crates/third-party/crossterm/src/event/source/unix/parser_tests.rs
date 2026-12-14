use super::{Parser, PASTE_END, PASTE_START};
use crate::event::{Event, InternalEvent, KeyCode, MAX_BRACKETED_PASTE_BYTES};

#[test]
fn accepts_exact_paste_limit_with_fragmented_delimiters() {
    let mut parser = Parser::default();
    for byte in PASTE_START.chunks(1) {
        parser.advance(byte, true);
    }
    let chunk = [b'x'; 1024];
    for _ in 0..(MAX_BRACKETED_PASTE_BYTES / chunk.len()) {
        parser.advance(&chunk, false);
    }
    assert_eq!(parser.next(), None);
    for byte in PASTE_END.chunks(1) {
        parser.advance(byte, false);
    }
    let Some(InternalEvent::Event(Event::Paste(text))) = parser.next() else {
        panic!("expected one paste at the exact byte limit");
    };
    assert_eq!(text.len(), MAX_BRACKETED_PASTE_BYTES);
    assert!(text.bytes().all(|byte| byte == b'x'));
    assert_eq!(parser.next(), None);
}

#[test]
fn discards_oversized_paste_and_preserves_the_following_events() {
    let mut parser = Parser::default();
    parser.advance(PASTE_START, false);
    let chunk = [b'x'; 1024];
    for _ in 0..(MAX_BRACKETED_PASTE_BYTES / chunk.len()) {
        parser.advance(&chunk, false);
    }
    // The near match crosses the limit. Control and newline bytes still belong to the rejected paste.
    parser.advance(b"\x1b[201x\r/quit\r\x1b[20", false);
    assert!(parser.paste.as_ref().unwrap().bytes.is_none());
    assert_eq!(parser.next(), None);
    parser.advance(b"1~a\x1b[200~b\x1b[2Dc\x1b[201~", false);
    assert_eq!(parser.next(), Some(InternalEvent::PasteLimitExceeded));
    assert_eq!(
        parser.next(),
        Some(InternalEvent::Event(Event::Key(KeyCode::Char('a').into())))
    );
    assert_eq!(
        parser.next(),
        Some(InternalEvent::Event(Event::Paste("b\x1b[2Dc".to_string())))
    );
    assert_eq!(parser.next(), None);
}
