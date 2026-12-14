# Workspace scope rule

Git reports the worktree flag before the workspace prefix. A known true flag
remains true if the prefix is missing or cannot be decoded. The snapshot
caller then records an incomplete Git observation.

`git_worktree_flag_survives_unreadable_prefix` uses the known `true` field and
all suffix byte slices up to three bytes. This covers a root, a one-byte
directory name, invalid UTF-8, and missing or malformed prefixes. The harness
asserts true and checks that valid and unreadable prefixes are both reachable.
The proof covers known true flags and suffixes within this bound. The rule was
frozen without a separate human review.
