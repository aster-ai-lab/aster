use super::super::ScrollbackState;
use super::super::test_util::{stub_block, user_block};

#[test]
fn appended_entries_extend_only_the_last_turn_and_keep_the_selection() {
    let mut state = ScrollbackState::new();
    state.push_block(stub_block("before the first prompt"));
    state.push_block(user_block("Q1"));
    state.push_block(stub_block("A1"));
    state.set_selected(Some(1));
    state.push_block(user_block("Q2"));
    state.push_block(stub_block("A2"));

    assert_eq!(state.turn(0).unwrap().range(), 1..3);
    assert_eq!(state.turn(1).unwrap().range(), 3..5);
    assert_eq!(state.turn_containing(0), None);
    assert_eq!(state.turn_containing(3), Some(1));
    assert_eq!(state.turn_containing(5), None);
    assert_eq!(state.current_turn(), Some(0));
}
