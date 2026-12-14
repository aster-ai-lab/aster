use std::collections::VecDeque;

use crate::event::{sys::unix::parse::parse_event, InternalEvent};
#[cfg(feature = "bracketed-paste")]
use crate::event::{Event, MAX_BRACKETED_PASTE_BYTES};

#[cfg(feature = "bracketed-paste")]
const PASTE_START: &[u8] = b"\x1b[200~";
#[cfg(feature = "bracketed-paste")]
const PASTE_END: &[u8] = b"\x1b[201~";

pub(super) struct Parser {
    buffer: Vec<u8>,
    events: VecDeque<InternalEvent>,
    #[cfg(feature = "bracketed-paste")]
    paste: Option<BracketedPaste>,
}

impl Default for Parser {
    fn default() -> Self {
        Self {
            buffer: Vec::with_capacity(256),
            events: VecDeque::with_capacity(128),
            #[cfg(feature = "bracketed-paste")]
            paste: None,
        }
    }
}

impl Parser {
    pub(super) fn advance(&mut self, bytes: &[u8], more: bool) {
        for (idx, &byte) in bytes.iter().enumerate() {
            #[cfg(feature = "bracketed-paste")]
            if let Some(paste) = self.paste.as_mut() {
                if paste.push(byte) {
                    if let Some(paste) = self.paste.take() {
                        self.events.push_back(paste.finish());
                    }
                }
                continue;
            }

            self.buffer.push(byte);
            #[cfg(feature = "bracketed-paste")]
            if self.buffer == PASTE_START {
                self.buffer.clear();
                self.paste = Some(BracketedPaste::new());
                continue;
            }

            match parse_event(&self.buffer, idx + 1 < bytes.len() || more) {
                Ok(Some(event)) => {
                    self.events.push_back(event);
                    self.buffer.clear();
                }
                Ok(None) => {}
                Err(_) => self.buffer.clear(),
            }
        }
    }
}

impl Iterator for Parser {
    type Item = InternalEvent;

    fn next(&mut self) -> Option<Self::Item> {
        self.events.pop_front()
    }
}

#[cfg(feature = "bracketed-paste")]
struct BracketedPaste {
    // An oversized payload is dropped immediately. Only delimiter matching survives until the frame closes.
    bytes: Option<Vec<u8>>,
    end_prefix: usize,
}

#[cfg(feature = "bracketed-paste")]
impl BracketedPaste {
    fn new() -> Self {
        Self {
            bytes: Some(Vec::with_capacity(256)),
            end_prefix: 0,
        }
    }

    /// Return true once the closing delimiter has been consumed.
    fn push(&mut self, byte: u8) -> bool {
        if byte == PASTE_END[self.end_prefix] {
            self.end_prefix += 1;
            return self.end_prefix == PASTE_END.len();
        }

        // ESC is the only byte that can start a new match. Any earlier partial match is payload.
        let next_prefix = usize::from(byte == PASTE_END[0]);
        if let Some(bytes) = self.bytes.as_mut() {
            if bytes.len() + self.end_prefix + 1 - next_prefix > MAX_BRACKETED_PASTE_BYTES {
                self.bytes = None;
            } else {
                bytes.extend_from_slice(&PASTE_END[..self.end_prefix]);
                if next_prefix == 0 {
                    bytes.push(byte);
                }
            }
        }
        self.end_prefix = next_prefix;
        false
    }

    fn finish(self) -> InternalEvent {
        match self.bytes {
            Some(bytes) => {
                let text = String::from_utf8(bytes)
                    .unwrap_or_else(|error| String::from_utf8_lossy(error.as_bytes()).into_owned());
                InternalEvent::Event(Event::Paste(text))
            }
            None => InternalEvent::PasteLimitExceeded,
        }
    }
}

#[cfg(all(test, feature = "bracketed-paste"))]
#[path = "parser_tests.rs"]
mod tests;
