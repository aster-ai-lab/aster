use std::sync::Arc;

use super::super::block::RenderBlock;
use super::super::blocks::markdown_content::MarkdownContent;
use super::tests::{corpus_of, update_and_wait};
use super::{
    QueryKind, ScrollbackSearchIndex, ScrollbackSearchState, ScrollbackState, SearchMailbox,
    SearchRequest, TextMatcher, scan_matches,
};

#[test]
fn superseded_scan_stops_inside_a_dense_entry() {
    let corpus = corpus_of(&[&format!("{} latest", "x".repeat(1024))]);
    let (mailbox, receiver) = SearchMailbox::new();
    mailbox.submit(SearchRequest {
        corpus: corpus.clone(),
        matcher: TextMatcher::new("x", QueryKind::Regex),
        request_generation: 1,
    });
    assert_eq!(receiver.try_recv(), Ok(()));
    let request = mailbox.work.pending.lock().unwrap().take().unwrap();
    let mut checkpoints = 0;
    let matches = scan_matches(&request.corpus, &request.matcher, || {
        checkpoints += 1;
        if checkpoints == 3 {
            mailbox.submit(SearchRequest {
                corpus: corpus.clone(),
                matcher: TextMatcher::new("latest", QueryKind::Regex),
                request_generation: 2,
            });
        }
        mailbox.work.is_superseded(request.request_generation)
    });

    assert!(matches.is_none());
    assert_eq!(checkpoints, 3);
    assert_eq!(receiver.try_recv(), Ok(()));
    let latest = mailbox.work.pending.lock().unwrap().take().unwrap();
    let matches = scan_matches(&latest.corpus, &latest.matcher, || {
        mailbox.work.is_superseded(latest.request_generation)
    })
    .unwrap();
    assert_eq!(matches.len(), 1);
    assert_eq!(matches[0].byte_range, 1025..1031);
}

#[test]
fn closing_mailbox_cancels_a_claimed_scan() {
    let (mailbox, receiver) = SearchMailbox::new();
    let work = mailbox.work.clone();
    mailbox.submit(SearchRequest {
        corpus: corpus_of(&["matching first entry", "matching second entry"]),
        matcher: TextMatcher::new("matching", QueryKind::Regex),
        request_generation: 1,
    });
    assert_eq!(receiver.try_recv(), Ok(()));
    let request = work.pending.lock().unwrap().take().unwrap();
    let mut mailbox = Some(mailbox);
    let mut checkpoints = 0;
    let matches = scan_matches(&request.corpus, &request.matcher, || {
        checkpoints += 1;
        if checkpoints == 2 {
            drop(mailbox.take());
        }
        work.is_superseded(request.request_generation)
    });

    assert!(matches.is_none());
    assert_eq!(checkpoints, 2);
    assert_eq!(
        receiver.try_recv(),
        Err(std::sync::mpsc::TryRecvError::Disconnected)
    );
}

#[test]
fn unsearchable_queries_do_not_rebuild_corpus() {
    let mut state = ScrollbackState::new();
    state.push_block(RenderBlock::user_prompt("first match"));
    let mut search = ScrollbackSearchState::open();

    update_and_wait(&mut search, "[invalid", &state);
    assert_eq!(search.index.built_generation, None);

    update_and_wait(&mut search, "first", &state);
    let indexed_generation = state.content_generation();
    assert_eq!(search.index.built_generation, Some(indexed_generation));
    assert_eq!(search.match_count(), 1);

    state.push_block(RenderBlock::user_prompt("second match"));
    update_and_wait(&mut search, "", &state);
    assert_eq!(search.index.built_generation, Some(indexed_generation));
    assert_eq!(search.match_count(), 0);

    update_and_wait(&mut search, "second", &state);
    assert_eq!(
        search.index.built_generation,
        Some(state.content_generation())
    );
    assert_eq!(search.match_count(), 1);
}

#[test]
fn refreshing_streaming_markdown_reuses_unchanged_search_text() {
    let mut state = ScrollbackState::new();
    state.push_block(RenderBlock::agent_message("Earlier **important** message."));
    let streaming = state.start_streaming_agent();
    assert!(state.push_chunk_to_agent(streaming, "Streaming answer"));

    let mut index = ScrollbackSearchIndex::new();
    assert!(index.sync(&state));
    let previous = index.entries_arc();
    assert_eq!(previous[0].text.as_str(), "Earlier important message.");
    assert_eq!(previous[1].text.as_str(), "Streaming answer");

    assert!(state.push_chunk_to_agent(streaming, " updated"));
    assert!(index.sync(&state));
    let current = index.entries_arc();
    assert_eq!(
        current[0].text.as_str().as_ptr(),
        previous[0].text.as_str().as_ptr()
    );
    assert_eq!(previous[1].text.as_str(), "Streaming answer");
    assert_eq!(current[1].text.as_str(), "Streaming answer updated");
}

#[test]
fn projected_search_text_tracks_the_rendered_view_and_is_weakly_held() {
    let mut content = MarkdownContent::streaming();
    content.push_chunk("**first**");
    let before_render = content.shared_search_text().unwrap();
    content.push_chunk_deferred(" second");
    assert!(Arc::ptr_eq(
        &before_render,
        &content.shared_search_text().unwrap()
    ));

    let cloned = content.clone();
    let cloned_text = cloned.shared_search_text().unwrap();
    assert_eq!(cloned_text.as_str(), cloned.rendered_plain_text());
    assert!(cloned_text.contains("second"));

    content.finish();
    let finished = content.shared_search_text().unwrap();
    assert_eq!(before_render.as_str(), "first");
    assert_eq!(finished.as_str(), "first second");

    content.set_raw_mode(true);
    let raw = content.shared_search_text().unwrap();
    assert!(raw.contains("**first**"));
    let weak = Arc::downgrade(&raw);
    drop(raw);
    assert!(weak.upgrade().is_none());
}

#[test]
fn rerendering_a_table_refreshes_its_projected_search_text() {
    let content = MarkdownContent::new(
        "| Column with long words | Value |\n| --- | --- |\n| Another long entry | data |",
    );
    let full = content.shared_search_text().unwrap();
    content.output(24);
    let narrower = content.shared_search_text().unwrap();
    assert_eq!(narrower.as_str(), content.rendered_plain_text());
    assert!(!Arc::ptr_eq(&full, &narrower));
}
