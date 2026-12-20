//! Full-text search over scrollback text, scanned on a background thread.
//!
//! [`ScrollbackSearchIndex`] caches each entry's [`searchable_text`], keyed by the scrollback's `content_generation`.
//! Unchanged markdown blocks share their rendered plain text across corpus snapshots.
//! Memory therefore tracks total searchable-text size rather than rendered-line count.
//!
//! The cache is shared as an `Arc<[IndexedEntry]>` so it can be handed to a background [`SearchDaemon`] without re-cloning the strings.
//! The UI compiles the matcher for highlighting and shares it with the daemon, which scans off the input thread.
//! Query mutations replace a single pending request and cancel scans of earlier requests.
//! An unchanged corpus is shared by pointer.
//! [`ScrollbackSearchState::poll`] picks up results once the scan completes.
//! This keeps per-keystroke typing responsive on long sessions where a synchronous scan would stall the input thread.
//!
//! [`searchable_text`]: super::block::RenderBlock::searchable_text

use std::ops::Range;
use std::sync::{
    Arc, Mutex,
    atomic::{AtomicU64, Ordering},
    mpsc::{Receiver, SyncSender, TrySendError, sync_channel},
};
use std::thread::{self, JoinHandle};

use crossterm::event::KeyEvent;

use super::block::RenderBlock;
use super::entry::EntryId;
use super::state::ScrollbackState;
use crate::input::line_editor::{LineEditOutcome, LineEditor};
use crate::search::{QueryKind, TextMatcher};

/// A located query match within the scrollback.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ScrollbackMatch {
    /// Entry the match was found in.
    pub entry_id: EntryId,
    /// Zero-based line index of the match within the entry's searchable text.
    pub line_in_entry: usize,
    /// Byte range within the entry's searchable text; distinguishes matches that share a `line_in_entry`.
    pub byte_range: Range<usize>,
}

/// Per-entry cache of searchable source text plus a query scan over it. `sync` rebuilds the cache only when
/// scrollback content changes. `find` scans the cache without touching the scrollback.
#[derive(Debug, Default)]
pub struct ScrollbackSearchIndex {
    entries: Arc<[IndexedEntry]>,
    /// `content_generation` the cache was built from; `None` before first sync.
    built_generation: Option<u64>,
}

#[derive(Debug)]
struct IndexedEntry {
    id: EntryId,
    text: SearchText,
}

#[derive(Debug)]
enum SearchText {
    Owned(String),
    Shared(Arc<String>),
}

impl SearchText {
    fn as_str(&self) -> &str {
        match self {
            Self::Owned(text) => text.as_str(),
            Self::Shared(text) => text.as_str(),
        }
    }
}

impl ScrollbackSearchIndex {
    pub fn new() -> Self {
        Self::default()
    }

    /// Rebuild the cached text when scrollback content changed since the last sync. A no-op when `content_generation`
    /// is unchanged, so scrolling and viewport changes never trigger work.
    pub fn sync(&mut self, state: &ScrollbackState) -> bool {
        if self.built_generation == Some(state.content_generation()) {
            return false;
        }
        self.entries = state
            .iter_entries()
            .filter_map(|(id, entry)| {
                let text = match &entry.block {
                    RenderBlock::AgentMessage(block) => {
                        block.content().shared_search_text().map(SearchText::Shared)
                    }
                    RenderBlock::Thinking(block) => {
                        block.content().shared_search_text().map(SearchText::Shared)
                    }
                    block => block.searchable_text().map(SearchText::Owned),
                }?;
                Some(IndexedEntry { id, text })
            })
            .collect::<Vec<_>>()
            .into();
        self.built_generation = Some(state.content_generation());
        true
    }

    /// A cheap pointer clone of the cached corpus, for handing to the daemon.
    fn entries_arc(&self) -> Arc<[IndexedEntry]> {
        self.entries.clone()
    }

    /// All matches for `matcher`, in scrollback order. Call `sync` first so the cache reflects current content. An
    /// empty query yields nothing (an empty pattern would otherwise match at every byte).
    pub fn find(&self, matcher: &TextMatcher) -> Vec<ScrollbackMatch> {
        scan_matches(&self.entries, matcher, || false).unwrap_or_default()
    }
}

/// Scan `entries` for every match of `matcher`, in scrollback order.
/// Shared by the synchronous [`ScrollbackSearchIndex::find`] and the background [`SearchDaemon`].
/// Returns no snapshot when superseded. Zero-width matches are skipped.
fn scan_matches(
    entries: &[IndexedEntry],
    matcher: &TextMatcher,
    mut is_superseded: impl FnMut() -> bool,
) -> Option<Vec<ScrollbackMatch>> {
    if matcher.query().is_empty() || matcher.is_error() {
        return (!is_superseded()).then(Vec::new);
    }
    let regex = matcher.compiled_regex();
    let mut matches = Vec::new();
    for entry in entries {
        if is_superseded() {
            return None;
        }
        let text = entry.text.as_str();
        // Matches arrive in ascending byte order, so walk newlines forward once per entry to label each match's line instead of rescanning
        let mut line = 0usize;
        let mut counted_to = 0usize;
        for (index, m) in regex.find_iter(text).enumerate() {
            // Check within dense entries too, including regex matches that have zero width.
            if (index + 1).is_multiple_of(256) && is_superseded() {
                return None;
            }
            if m.start() == m.end() {
                continue;
            }
            line += text
                .get(counted_to..m.start())
                .map_or(0, |chunk| chunk.matches('\n').count());
            counted_to = m.start();
            matches.push(ScrollbackMatch {
                entry_id: entry.id,
                line_in_entry: line,
                byte_range: m.range(),
            });
        }
    }
    (!is_superseded()).then_some(matches)
}

/// Latest scan results published by the daemon for the UI thread to pick up.
///
/// `request_generation` is assigned synchronously by the UI and identifies the exact query/corpus request that produced this snapshot.
#[derive(Clone, Default, Debug)]
struct SearchSnapshot {
    matches: Arc<[ScrollbackMatch]>,
    request_generation: u64,
    /// The query these matches were computed for.
    /// `poll` compares it against the live editor and drops results for a query the user typed past while the scan was in flight.
    /// The match count and cursor therefore never desync from the visible query.
    query: String,
}

/// The matcher and corpus must describe the same request regardless of which earlier requests were skipped.
#[derive(Debug)]
struct SearchRequest {
    corpus: Arc<[IndexedEntry]>,
    matcher: TextMatcher,
    request_generation: u64,
}

#[derive(Debug)]
struct SearchMailbox {
    work: Arc<SearchWork>,
    wake: SyncSender<()>,
}

#[derive(Debug, Default)]
struct SearchWork {
    pending: Mutex<Option<SearchRequest>>,
    /// Zero when idle before the first request or after the mailbox has closed.
    latest_generation: AtomicU64,
}

impl SearchWork {
    fn is_superseded(&self, request_generation: u64) -> bool {
        // The generation only signals cancellation. The mutex publishes the request itself.
        self.latest_generation.load(Ordering::Relaxed) != request_generation
    }
}

impl SearchMailbox {
    fn new() -> (Self, Receiver<()>) {
        let (wake, receiver) = sync_channel(1);
        (
            Self {
                work: Arc::default(),
                wake,
            },
            receiver,
        )
    }

    fn submit(&self, request: SearchRequest) {
        let superseded = {
            // Request swaps and takes do no fallible work while holding this lock.
            let mut pending = self.work.pending.lock().unwrap();
            self.work
                .latest_generation
                .store(request.request_generation, Ordering::Relaxed);
            pending.replace(request)
        };
        // A full channel already holds a wakeup. The daemon reads the newest request after it wakes.
        if let Err(TrySendError::Disconnected(())) = self.wake.try_send(()) {
            tracing::debug!("scrollback search daemon unavailable");
        }
        drop(superseded);
    }
}

impl Drop for SearchMailbox {
    fn drop(&mut self) {
        // Clear queued work and invalidate a claimed generation before closing the wake channel.
        let pending = {
            // The lock is held only for infallible request swaps and takes.
            let mut pending = self.work.pending.lock().unwrap();
            self.work.latest_generation.store(0, Ordering::Relaxed);
            pending.take()
        };
        drop(pending);
    }
}

/// Owns the background scan thread and the shared result snapshot.
#[derive(Debug)]
struct SearchDaemon {
    shared: Arc<Mutex<SearchSnapshot>>,
    mailbox: SearchMailbox,
    /// Deliberately detached, never joined: closing a search must not block the UI on an in-flight scan.
    /// Closing the mailbox wakes the worker, which owns its `Arc` clones until it exits.
    _handle: JoinHandle<()>,
}

impl SearchDaemon {
    fn new() -> Self {
        let shared = Arc::new(Mutex::new(SearchSnapshot::default()));
        let (mailbox, receiver) = SearchMailbox::new();
        let work = Arc::clone(&mailbox.work);
        let out = shared.clone();
        let handle = thread::spawn(move || {
            while receiver.recv().is_ok() {
                // The lock is held only for infallible request swaps and takes.
                let request = work.pending.lock().unwrap().take();
                let Some(SearchRequest {
                    corpus,
                    matcher,
                    request_generation,
                }) = request
                else {
                    continue;
                };

                let Some(matches) =
                    scan_matches(&corpus, &matcher, || work.is_superseded(request_generation))
                else {
                    continue;
                };
                let snapshot = SearchSnapshot {
                    matches: matches.into(),
                    request_generation,
                    query: matcher.query().to_owned(),
                };
                *out.lock().unwrap() = snapshot;
            }
        });

        Self {
            shared,
            mailbox,
            _handle: handle,
        }
    }
}

/// An interactive search session over the scrollback. `update_query` only enqueues the corpus and query for the
/// daemon. it never scans.
#[derive(Debug)]
pub struct ScrollbackSearchState {
    /// Canonical editable query and cursor.
    editor: LineEditor,
    /// Cached searchable text; re-synced lazily on content change, never per frame.
    /// Lives on the UI thread and is handed to the daemon as an `Arc`.
    index: ScrollbackSearchIndex,
    /// Compiled query derived from `editor` for highlighting and error state.
    matcher: TextMatcher,
    /// Latest matches from the daemon, in scrollback order.
    matches: Arc<[ScrollbackMatch]>,
    /// Cursor into `matches`; `None` when there are no matches.
    current: Option<usize>,
    /// `true` while the query is still being edited (search bar), `false` once accepted (browsing with `n` / `N`).
    composing: bool,
    /// Canceling an incremental preview should not strand a live session in history.
    pub(crate) resume_follow_on_cancel: bool,
    /// Background scan thread; dropped (and stopped) when the session closes.
    daemon: SearchDaemon,
    /// Snapshot request generation last observed by `poll`.
    last_seen_generation: u64,
    /// Monotonic UI-owned request generation, incremented only when enqueuing query/corpus work.
    request_generation: u64,
}

impl ScrollbackSearchState {
    /// Open an empty session in the composing phase.
    /// No matches exist until the first [`update_query`](Self::update_query) result is [`poll`](Self::poll)ed in.
    pub fn open() -> Self {
        Self {
            editor: LineEditor::default(),
            index: ScrollbackSearchIndex::new(),
            matcher: TextMatcher::new("", QueryKind::Regex),
            matches: Arc::from([]),
            current: None,
            composing: true,
            resume_follow_on_cancel: false,
            daemon: SearchDaemon::new(),
            last_seen_generation: 0,
            request_generation: 0,
        }
    }

    /// Replace the canonical query, recompile its derived matcher, and enqueue the latest corpus/query snapshot for the background scan.
    /// The index reuses the corpus until scrollback content changes.
    pub fn update_query(&mut self, query: &str, state: &ScrollbackState) {
        self.editor.set_text(query);
        self.update_derived_query(state);
    }

    fn update_derived_query(&mut self, state: &ScrollbackState) {
        self.matcher = TextMatcher::new(self.editor.text(), QueryKind::Regex);
        let searchable = !self.matcher.query().is_empty() && !self.matcher.is_error();
        // Keep the last settled result navigable while the next scan is in flight
        // Empty and malformed queries are known synchronously to have no matches, so those can clear immediately
        if !searchable {
            self.matches = Arc::from([]);
            self.current = None;
        }

        let Some(request_generation) = self.request_generation.checked_add(1) else {
            tracing::debug!("scrollback search request generation exhausted; dropping update");
            return;
        };
        let corpus = if searchable {
            self.index.sync(state);
            self.index.entries_arc()
        } else {
            Arc::from([])
        };
        self.request_generation = request_generation;
        self.daemon.mailbox.submit(SearchRequest {
            corpus,
            matcher: self.matcher.clone(),
            request_generation,
        });
    }

    pub(crate) fn apply_query_key(
        &mut self,
        key: &KeyEvent,
        state: &ScrollbackState,
    ) -> LineEditOutcome {
        let outcome = self.editor.handle_key(key);
        if outcome == LineEditOutcome::TextChanged {
            self.update_derived_query(state);
        }
        outcome
    }

    pub(crate) fn apply_query_paste(
        &mut self,
        text: &str,
        state: &ScrollbackState,
    ) -> LineEditOutcome {
        let outcome = self.editor.insert_paste(text);
        if outcome == LineEditOutcome::TextChanged {
            self.update_derived_query(state);
        }
        outcome
    }

    /// Apply one canonical query-edit key. Returns whether the key was consumed.
    pub fn handle_query_key(&mut self, key: &KeyEvent, state: &ScrollbackState) -> bool {
        self.apply_query_key(key, state) != LineEditOutcome::Unhandled
    }

    /// Pick up the latest scan results from the daemon.
    /// Returns `true` when the results changed (so the caller can redraw / reveal the new match).
    /// On a change the cursor parks on the first match, preserving the old "jump to the first match when the query changes" behavior.
    pub fn poll(&mut self) -> bool {
        // Hold the lock only for the cheap compares (and, on a real change, an Arc-pointer clone)
        // Never clone the whole snapshot: that would heap-allocate its `query: String` on every no-change tick at ~30 Hz
        let guard = self.daemon.shared.lock().unwrap();
        if guard.request_generation == self.last_seen_generation {
            return false;
        }
        self.last_seen_generation = guard.request_generation;
        // Drop a scan that finished for a superseded query
        // While it was in flight the user kept typing, so the editor and derived matcher have already moved on
        // Applying it would desync the match count and cursor from the visible query until the current query's scan lands
        if guard.request_generation != self.request_generation || guard.query != self.query() {
            return false;
        }
        let matches = guard.matches.clone();
        drop(guard);
        self.matches = matches;
        self.current = (!self.matches.is_empty()).then_some(0);
        true
    }

    /// Move the cursor to the next match, wrapping past the end.
    /// No-op when there are no matches.
    pub fn next(&mut self) {
        self.step(1);
    }

    /// Move the cursor to the previous match, wrapping past the front.
    /// No-op when there are no matches.
    pub fn prev(&mut self) {
        self.step(-1);
    }

    fn step(&mut self, delta: isize) {
        let len = self.matches.len();
        if len == 0 {
            self.current = None;
            return;
        }
        let from = self.current.unwrap_or(0) as isize;
        // `rem_euclid` keeps the index within `0..len` for either direction.
        self.current = Some((from + delta).rem_euclid(len as isize) as usize);
    }

    /// Freeze the query and switch from composing to browsing.
    /// The matcher and match list are retained so `n` / `N` can step through them.
    pub fn accept(&mut self) {
        self.composing = false;
    }

    /// The match under the cursor, if any.
    pub fn current(&self) -> Option<&ScrollbackMatch> {
        self.current.and_then(|i| self.matches.get(i))
    }

    /// Cursor position within the match list (0-based), if there are matches.
    pub fn current_index(&self) -> Option<usize> {
        self.current
    }

    /// Total number of matches for the current query.
    pub fn match_count(&self) -> usize {
        self.matches.len()
    }

    /// The raw query string being searched.
    pub fn query(&self) -> &str {
        self.editor.text()
    }

    pub fn query_viewport(&self, width: usize) -> aster_ratatui_textarea::SingleLineViewport {
        self.editor.viewport(width)
    }

    /// The compiled query regex for the highlight pass, or `None` when the query is empty or fails to compile (nothing to highlight).
    /// Decoupled from the index; the render layer re-runs it per visible row.
    pub fn highlight_regex(&self) -> Option<regex::Regex> {
        (!self.query().is_empty() && !self.matcher.is_error())
            .then(|| self.matcher.compiled_regex().clone())
    }

    /// Whether the current query is a malformed regex (so it matches nothing).
    pub fn has_error(&self) -> bool {
        self.matcher.is_error()
    }

    /// Settled matches remain navigable while the next query is being scanned.
    pub(crate) fn is_searching(&self) -> bool {
        !self.query().is_empty()
            && !self.has_error()
            && self.last_seen_generation != self.request_generation
    }

    /// Whether the query is still being edited (`true`) versus accepted and being browsed (`false`).
    pub fn is_composing(&self) -> bool {
        self.composing
    }
}

#[cfg(test)]
#[path = "search_query_tests.rs"]
mod query_tests;

#[cfg(test)]
mod tests {
    use super::*;
    use crate::search::QueryKind;
    use crossterm::event::{KeyCode, KeyModifiers};

    fn substring(query: &str) -> TextMatcher {
        TextMatcher::new(query, QueryKind::Substring)
    }

    #[test]
    fn find_locates_substring_matches_in_scrollback_order() {
        let mut state = ScrollbackState::new();
        let first = state.push_block(RenderBlock::user_prompt("foo bar"));
        let second = state.push_block(RenderBlock::user_prompt("baz foo"));

        let mut index = ScrollbackSearchIndex::new();
        index.sync(&state);
        let matches = index.find(&substring("foo"));

        assert_eq!(matches.len(), 2);
        let [a, b] = matches.as_slice() else {
            panic!("expected two matches: {matches:?}");
        };
        assert_eq!(a.entry_id, first);
        assert_eq!(a.line_in_entry, 0);
        assert_eq!(a.byte_range, 0..3);
        assert_eq!(b.entry_id, second);
        assert_eq!(b.line_in_entry, 0);
        assert_eq!(b.byte_range, 4..7);
    }

    #[test]
    fn find_reports_line_within_multiline_entry() {
        let mut state = ScrollbackState::new();
        let id = state.push_block(RenderBlock::user_prompt("alpha\nbravo\ncharlie\nbravo"));

        let mut index = ScrollbackSearchIndex::new();
        index.sync(&state);
        let matches = index.find(&substring("bravo"));

        assert_eq!(matches.len(), 2);
        let [a, b] = matches.as_slice() else {
            panic!("expected two matches: {matches:?}");
        };
        assert_eq!(a.entry_id, id);
        assert_eq!(a.line_in_entry, 1);
        assert_eq!(b.line_in_entry, 3);
    }

    #[test]
    fn find_matches_markdown_phrase_spanning_emphasis() {
        // Regression for "highlighted but no matches": the index searches the rendered text
        // A phrase that spans markdown emphasis is therefore found, matching what the on-screen highlight shows
        // Over the raw source `this is **really** important` the phrase would be missed
        let mut state = ScrollbackState::new();
        let id = state.push_block(RenderBlock::agent_message("this is **really** important"));

        let mut index = ScrollbackSearchIndex::new();
        index.sync(&state);
        let matches = index.find(&substring("is really important"));

        assert_eq!(matches.len(), 1);
        assert_eq!(matches.first().map(|m| m.entry_id), Some(id));
    }

    #[test]
    fn empty_query_finds_nothing() {
        let mut state = ScrollbackState::new();
        state.push_block(RenderBlock::user_prompt("anything"));

        let mut index = ScrollbackSearchIndex::new();
        index.sync(&state);

        assert!(index.find(&substring("")).is_empty());
    }

    #[test]
    fn zero_width_matches_are_skipped() {
        let mut state = ScrollbackState::new();
        state.push_block(RenderBlock::user_prompt("abc"));

        let mut index = ScrollbackSearchIndex::new();
        index.sync(&state);
        // `x*` matches the empty string at every position; all are zero-width.
        let matcher = TextMatcher::new("x*", QueryKind::Regex);

        assert!(!matcher.is_error());
        assert!(index.find(&matcher).is_empty());
    }

    #[test]
    fn invalid_regex_finds_nothing() {
        let mut state = ScrollbackState::new();
        state.push_block(RenderBlock::user_prompt("[invalid"));

        let mut index = ScrollbackSearchIndex::new();
        index.sync(&state);
        let matcher = TextMatcher::new("[invalid", QueryKind::Regex);

        assert!(matcher.is_error());
        assert!(index.find(&matcher).is_empty());
    }

    #[test]
    fn find_respects_smart_case() {
        let mut state = ScrollbackState::new();
        state.push_block(RenderBlock::user_prompt("Hello world"));

        let mut index = ScrollbackSearchIndex::new();
        index.sync(&state);

        // Lowercase query is case-insensitive; an uppercase letter makes it strict.
        assert_eq!(index.find(&substring("hello")).len(), 1);
        assert!(index.find(&substring("Hxllo")).is_empty());
        assert!(index.find(&substring("WORLD")).is_empty());
    }

    #[test]
    fn entries_without_searchable_text_are_skipped() {
        let mut state = ScrollbackState::new();
        state.push_block(RenderBlock::user_prompt(""));
        state.push_block(RenderBlock::user_prompt("foo"));

        let mut index = ScrollbackSearchIndex::new();
        index.sync(&state);

        assert_eq!(index.entries.len(), 1);
        assert_eq!(index.find(&substring("foo")).len(), 1);
    }

    #[test]
    fn sync_is_noop_when_content_generation_unchanged() {
        let mut state = ScrollbackState::new();
        state.push_block(RenderBlock::user_prompt("foo"));

        let mut index = ScrollbackSearchIndex::new();
        assert!(index.sync(&state), "first sync rebuilds the cache");
        let built = index.built_generation;

        // Scrolling and viewport changes bump `generation` but not content.
        state.scroll_up(1);
        state.prepare_layout(80, 10);
        assert!(
            !index.sync(&state),
            "sync must report no rebuild when content is unchanged"
        );

        assert_eq!(
            index.built_generation, built,
            "sync must not rebuild when content is unchanged"
        );
    }

    #[test]
    fn sync_rebuilds_after_content_change() {
        let mut state = ScrollbackState::new();
        state.push_block(RenderBlock::user_prompt("foo one"));

        let mut index = ScrollbackSearchIndex::new();
        assert!(index.sync(&state));
        assert_eq!(index.find(&substring("foo")).len(), 1);

        state.push_block(RenderBlock::user_prompt("foo two"));
        assert!(index.sync(&state), "content change triggers a rebuild");
        assert_eq!(
            index.find(&substring("foo")).len(),
            2,
            "rebuild picks up the appended entry"
        );

        state.clear();
        assert!(index.sync(&state), "clearing content triggers a rebuild");
        assert!(
            index.find(&substring("foo")).is_empty(),
            "rebuild drops removed entries"
        );
    }

    fn state_with(prompts: &[&str]) -> ScrollbackState {
        let mut state = ScrollbackState::new();
        for p in prompts {
            state.push_block(RenderBlock::user_prompt(*p));
        }
        state
    }

    /// Send a query and wait for the daemon to publish its result.
    /// One `update_query` is one atomic `Update`, so it yields exactly one snapshot bump; break on the first `poll` that observes it.
    /// Panics if the daemon never responds so a wedged daemon shows up here, not as a confusing downstream assertion.
    pub(super) fn update_and_wait(
        search: &mut ScrollbackSearchState,
        query: &str,
        state: &ScrollbackState,
    ) {
        search.update_query(query, state);
        for _ in 0..1000 {
            if search.poll() {
                return;
            }
            std::thread::sleep(std::time::Duration::from_millis(1));
        }
        panic!("scrollback search daemon did not publish a result for {query:?}");
    }

    #[test]
    fn open_starts_empty_and_composing() {
        let search = ScrollbackSearchState::open();
        assert!(search.is_composing());
        assert_eq!(search.match_count(), 0);
        assert_eq!(search.current_index(), None);
        assert!(search.current().is_none());
        assert_eq!(search.query(), "");
    }

    #[test]
    fn update_query_finds_matches_and_parks_on_first() {
        let state = state_with(&["foo bar", "baz foo"]);
        let mut search = ScrollbackSearchState::open();

        update_and_wait(&mut search, "foo", &state);

        assert_eq!(search.query(), "foo");
        assert_eq!(search.match_count(), 2);
        assert_eq!(search.current_index(), Some(0));
        assert_eq!(search.current().unwrap().byte_range, 0..3);
    }

    #[test]
    fn update_query_with_no_matches_clears_cursor() {
        let state = state_with(&["foo bar"]);
        let mut search = ScrollbackSearchState::open();

        // The daemon publishes an empty snapshot (with a bumped generation) even when nothing matches, so the no-match result still arrives via poll
        update_and_wait(&mut search, "nope", &state);

        assert_eq!(search.match_count(), 0);
        assert_eq!(search.current_index(), None);
        assert!(search.current().is_none());
    }

    #[test]
    fn update_query_back_to_empty_clears_matches() {
        let state = state_with(&["foo bar"]);
        let mut search = ScrollbackSearchState::open();
        update_and_wait(&mut search, "foo", &state);
        assert_eq!(search.match_count(), 1);

        // Deleting the query (as Backspace would) clears the cursor and matches.
        update_and_wait(&mut search, "", &state);
        assert_eq!(search.query(), "");
        assert_eq!(search.match_count(), 0);
        assert_eq!(search.current_index(), None);
    }

    #[test]
    fn update_query_with_invalid_regex_finds_nothing_but_keeps_query() {
        let state = state_with(&["[brackets]"]);
        let mut search = ScrollbackSearchState::open();

        // The query is always interpreted as a regex; a malformed one matches nothing but is still echoed back for the search bar to display
        update_and_wait(&mut search, "[invalid", &state);

        assert_eq!(search.query(), "[invalid");
        assert!(search.has_error());
        assert_eq!(search.match_count(), 0);
        assert_eq!(search.current_index(), None);
    }

    #[test]
    fn cursor_only_query_edits_do_not_enqueue_daemon_work() {
        let state = state_with(&["foo bar"]);
        let mut search = ScrollbackSearchState::open();
        update_and_wait(&mut search, "foo", &state);
        let generation = search.request_generation;

        let outcome =
            search.apply_query_key(&KeyEvent::new(KeyCode::Left, KeyModifiers::NONE), &state);
        assert_eq!(outcome, LineEditOutcome::CursorChanged);
        assert_eq!(search.query(), "foo");
        assert_eq!(search.request_generation, generation);
        assert_eq!(search.match_count(), 1);

        let outcome = search.apply_query_key(
            &KeyEvent::new(KeyCode::Char('x'), KeyModifiers::NONE),
            &state,
        );
        assert_eq!(outcome, LineEditOutcome::TextChanged);
        assert_eq!(search.query(), "foxo");
        assert_eq!(search.request_generation, generation + 1);
        assert_eq!(search.match_count(), 1);
        assert_eq!(search.current_index(), Some(0));
        search.next();
        assert_eq!(search.current_index(), Some(0));

        let mut settled = false;
        for _ in 0..1000 {
            if search.poll() {
                settled = true;
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(1));
        }
        assert!(settled, "daemon did not publish the text mutation");
        assert_eq!(search.match_count(), 0);
        assert_eq!(search.current_index(), None);
        assert_eq!(
            search.daemon.shared.lock().unwrap().request_generation,
            generation + 1
        );
    }

    #[test]
    fn paste_sanitizes_at_cursor_and_enqueues_only_text_mutation() {
        let state = state_with(&["alpha beta"]);
        let mut search = ScrollbackSearchState::open();
        search.update_query("ab", &state);
        let _ = search.editor.set_cursor_byte(1);
        let generation = search.request_generation;

        let outcome = search.apply_query_paste("中\r\n", &state);
        assert_eq!(outcome, LineEditOutcome::TextChanged);
        assert_eq!(search.query(), "a中b");
        assert_eq!(search.request_generation, generation + 1);

        let outcome = search.apply_query_paste("\r\n", &state);
        assert_eq!(outcome, LineEditOutcome::HandledNoChange);
        assert_eq!(search.query(), "a中b");
        assert_eq!(search.request_generation, generation + 1);
    }

    #[test]
    fn query_viewport_preserves_graphemes_and_actual_cursor() {
        let state = state_with(&["anything"]);
        let mut search = ScrollbackSearchState::open();
        let grapheme = "👩🏽\u{200d}💻";
        search.update_query(&format!("123456中e\u{301}{grapheme}z"), &state);
        let cursor_byte = search.query().len() - 1;
        let _ = search.editor.set_cursor_byte(cursor_byte);
        let viewport = search.query_viewport(10);
        let Some(visible) = search.query().get(viewport.visible_byte_range.clone()) else {
            panic!(
                "visible_byte_range out of bounds: {:?}",
                viewport.visible_byte_range
            );
        };
        assert!(visible.contains('中'));
        assert!(visible.contains("e\u{301}"));
        assert!(visible.contains(grapheme));
        assert!(viewport.cursor_display_column < 10);
    }

    #[test]
    fn update_query_picks_up_content_added_mid_session() {
        // Content appended while a session is open changes `content_generation`, so the next query re-syncs the corpus to the daemon and finds it
        let mut state = state_with(&["foo one"]);
        let mut search = ScrollbackSearchState::open();
        update_and_wait(&mut search, "foo", &state);
        assert_eq!(search.match_count(), 1);
        let generation = search.request_generation;

        state.push_block(RenderBlock::user_prompt("foo two"));
        update_and_wait(&mut search, "foo", &state);
        assert_eq!(search.request_generation, generation + 1);
        assert_eq!(search.match_count(), 2);
    }

    #[test]
    fn async_scan_delivers_results_and_navigation_wraps() {
        // End-to-end of the async path: open, enqueue a query, poll in results, then navigate synchronously over the delivered match list
        let state = state_with(&["foo bar", "baz foo"]);
        let mut search = ScrollbackSearchState::open();

        update_and_wait(&mut search, "foo", &state);
        assert_eq!(search.match_count(), 2);
        assert_eq!(search.current_index(), Some(0));

        search.next();
        assert_eq!(search.current_index(), Some(1));
        search.next();
        assert_eq!(search.current_index(), Some(0), "next wraps past the end");
    }

    #[test]
    fn next_and_prev_wrap_around_matches() {
        let mut state = ScrollbackState::new();
        let first = state.push_block(RenderBlock::user_prompt("foo"));
        let second = state.push_block(RenderBlock::user_prompt("foo"));
        let third = state.push_block(RenderBlock::user_prompt("foo"));
        let mut search = ScrollbackSearchState::open();
        update_and_wait(&mut search, "foo", &state);
        assert_eq!(search.current_index(), Some(0));
        // `current()` resolves to the match the cursor points at.
        assert_eq!(search.current().unwrap().entry_id, first);

        search.next();
        assert_eq!(search.current_index(), Some(1));
        assert_eq!(search.current().unwrap().entry_id, second);
        search.next();
        assert_eq!(search.current_index(), Some(2));
        assert_eq!(search.current().unwrap().entry_id, third);
        search.next();
        assert_eq!(search.current_index(), Some(0), "next wraps past the end");
        assert_eq!(search.current().unwrap().entry_id, first);

        search.prev();
        assert_eq!(search.current_index(), Some(2), "prev wraps past the front");
        assert_eq!(search.current().unwrap().entry_id, third);
        search.prev();
        assert_eq!(search.current_index(), Some(1));
    }

    #[test]
    fn next_and_prev_are_noop_without_matches() {
        let mut search = ScrollbackSearchState::open();

        search.next();
        assert_eq!(search.current_index(), None);
        search.prev();
        assert_eq!(search.current_index(), None);
    }

    #[test]
    fn accept_stops_composing_but_keeps_matches() {
        let state = state_with(&["foo", "foo"]);
        let mut search = ScrollbackSearchState::open();
        update_and_wait(&mut search, "foo", &state);
        search.next();

        search.accept();

        assert!(!search.is_composing());
        assert_eq!(search.query(), "foo");
        assert_eq!(search.match_count(), 2);
        assert_eq!(
            search.current_index(),
            Some(1),
            "accept preserves the cursor"
        );
        assert!(
            search.current().is_some(),
            "the cursor still resolves to a match after accept"
        );
    }

    #[test]
    fn update_query_refinds_against_cached_corpus() {
        // Changing the query without changing content re-scans the same corpus
        // No new corpus is sent (`Update.corpus` is `None`), so the daemon reuses the corpus it holds
        let state = state_with(&["alpha beta", "beta gamma"]);
        let mut search = ScrollbackSearchState::open();

        update_and_wait(&mut search, "alpha", &state);
        assert_eq!(search.match_count(), 1);

        update_and_wait(&mut search, "beta", &state);
        assert_eq!(search.match_count(), 2);
        assert_eq!(search.current_index(), Some(0));
    }

    pub(super) fn corpus_of(prompts: &[&str]) -> Arc<[IndexedEntry]> {
        let mut index = ScrollbackSearchIndex::new();
        index.sync(&state_with(prompts));
        index.entries_arc()
    }

    #[test]
    fn stalled_worker_keeps_one_pending_corpus_and_wakeup() {
        let (mailbox, receiver) = SearchMailbox::new();
        let mut corpora = Vec::new();
        for generation in 1..=64 {
            let query = format!("query-{generation}");
            let corpus = corpus_of(&[&query]);
            corpora.push(Arc::downgrade(&corpus));
            mailbox.submit(SearchRequest {
                corpus,
                matcher: TextMatcher::new(query, QueryKind::Regex),
                request_generation: generation,
            });
        }

        assert_eq!(
            corpora
                .iter()
                .filter(|corpus| corpus.strong_count() > 0)
                .count(),
            1
        );
        assert_eq!(receiver.try_recv(), Ok(()));
        assert_eq!(
            receiver.try_recv(),
            Err(std::sync::mpsc::TryRecvError::Empty)
        );
        let latest = mailbox.work.pending.lock().unwrap().take().unwrap();
        assert_eq!(latest.matcher.query(), "query-64");
        assert_eq!(latest.request_generation, 64);
        assert_eq!(latest.corpus[0].text.as_str(), latest.matcher.query());
    }

    #[test]
    fn dropping_mailbox_releases_pending_work_before_disconnect() {
        let (mailbox, receiver) = SearchMailbox::new();
        let work = Arc::clone(&mailbox.work);
        let corpus = corpus_of(&["text"]);
        let retained = Arc::downgrade(&corpus);
        mailbox.submit(SearchRequest {
            corpus,
            matcher: TextMatcher::new("text", QueryKind::Regex),
            request_generation: 1,
        });
        drop(mailbox);

        assert!(work.pending.lock().unwrap().is_none());
        assert!(retained.upgrade().is_none());
        assert_eq!(receiver.try_recv(), Ok(()));
        assert_eq!(
            receiver.try_recv(),
            Err(std::sync::mpsc::TryRecvError::Disconnected)
        );
    }

    #[test]
    fn poll_rejects_same_query_and_aba_stale_snapshots() {
        // The daemon parks on recv() until a message is sent
        // This test never calls update_query, so the shared snapshot is uncontested and we can publish snapshots in a deterministic order
        let mut search = ScrollbackSearchState::open();
        search.editor.set_text("A");
        search.matcher = TextMatcher::new("A", QueryKind::Regex);
        search.request_generation = 3;

        let mut state = ScrollbackState::new();
        let id = state.push_block(RenderBlock::user_prompt("x"));
        let a_match = ScrollbackMatch {
            entry_id: id,
            line_in_entry: 0,
            byte_range: 0..1,
        };

        // Generation 1 used the same visible query but an older corpus.
        *search.daemon.shared.lock().unwrap() = SearchSnapshot {
            matches: std::sync::Arc::from([a_match.clone()]),
            request_generation: 1,
            query: "A".into(),
        };
        assert!(!search.poll(), "same-query stale corpus result is dropped");
        assert_eq!(search.match_count(), 0);

        // Generation 2 is the intermediate B in the A-B-A sequence
        *search.daemon.shared.lock().unwrap() = SearchSnapshot {
            matches: std::sync::Arc::from([a_match.clone()]),
            request_generation: 2,
            query: "B".into(),
        };
        assert!(!search.poll(), "intermediate B result is dropped");
        assert_eq!(search.match_count(), 0);

        *search.daemon.shared.lock().unwrap() = SearchSnapshot {
            matches: std::sync::Arc::from([a_match]),
            request_generation: 3,
            query: "A".into(),
        };
        assert!(search.poll(), "current A generation is applied");
        assert_eq!(search.match_count(), 1);
        assert_eq!(search.current_index(), Some(0));
    }

    #[test]
    fn poll_without_new_generation_keeps_navigation_cursor() {
        // This is the generation guard's load-bearing job
        // Once results land and the user navigates, polls that observe no new daemon write must not snap the cursor back to the first match
        // Deleting the guard would regress this without tripping any other test
        let state = state_with(&["foo", "foo", "foo"]);
        let mut search = ScrollbackSearchState::open();
        update_and_wait(&mut search, "foo", &state);
        assert_eq!(search.match_count(), 3);
        assert_eq!(search.current_index(), Some(0));

        search.next();
        assert_eq!(search.current_index(), Some(1));

        // No further daemon write happened, so each poll sees the same generation and must be a no-op that preserves the cursor
        for _ in 0..5 {
            assert!(
                !search.poll(),
                "poll with no new generation reports no change"
            );
            assert_eq!(
                search.current_index(),
                Some(1),
                "poll must not reset the cursor when nothing changed"
            );
        }
    }

    #[test]
    fn coalesced_burst_carries_corpus_forward_to_last_query() {
        // Fire the queries without polling. The last request must still search the shared corpus.
        let state = state_with(&["alpha", "alpha beta", "beta gamma"]);
        let mut search = ScrollbackSearchState::open();
        update_and_wait(&mut search, "alpha", &state);
        assert_eq!(search.match_count(), 2);

        search.update_query("beta", &state);
        search.update_query("alpha", &state);
        search.update_query("gamma", &state);

        // poll() drops snapshots for the superseded earlier queries (the matcher already moved to "gamma")
        // The first true poll is therefore the last query's result, proving the corpus survived the None-corpus burst
        let mut settled = false;
        for _ in 0..1000 {
            if search.poll() {
                settled = true;
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(1));
        }
        assert!(settled, "daemon never settled on the final burst query");
        assert_eq!(search.query(), "gamma");
        assert_eq!(
            search.match_count(),
            1,
            "the held corpus is reused across a None-corpus burst"
        );
        assert_eq!(search.current_index(), Some(0));
    }
}
