#[path = "../crates/code/core/src/porcelain/git_scope.rs"]
mod production;

mod bmc_proofs {
    use super::production::parse_workspace_git_scope;

    #[kani::proof]
    #[kani::unwind(9)]
    fn git_worktree_flag_survives_unreadable_prefix() {
        // Three suffix bytes cover root, ASCII nested and invalid UTF-8 prefixes.
        let suffix: [u8; 3] = kani::any();
        let suffix_len = usize::from(kani::any::<u8>()).min(suffix.len());
        let response = [
            b't', b'r', b'u', b'e', b'\n', suffix[0], suffix[1], suffix[2],
        ];
        let (worktree, prefix) = parse_workspace_git_scope(&response[..5 + suffix_len]);

        kani::cover!(true, "body reached");
        kani::cover!(prefix.is_some(), "worktree with prefix");
        kani::cover!(prefix.is_none(), "worktree with unreadable prefix");
        assert!(worktree, "the prefix cannot change worktree identity");
    }
}
