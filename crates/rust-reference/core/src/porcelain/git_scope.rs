//! Decode the worktree flag and its path prefix from Git's bounded output.

pub(super) const OBSERVATION_PATH_BYTE_CAP: usize = 4_096;

pub(super) fn parse_workspace_git_scope(output: &[u8]) -> (bool, Option<&str>) {
    let mut fields = output.splitn(2, |byte| *byte == b'\n');
    let inside_worktree = match fields.next() {
        Some(b"true") => true,
        Some(b"false") => false,
        _ => return (false, None),
    };
    // An undecodable prefix must not turn a known Git worktree into a non-Git walk.
    (
        inside_worktree,
        fields.next().and_then(parse_workspace_git_prefix),
    )
}

pub(super) fn parse_workspace_git_prefix(output: &[u8]) -> Option<&str> {
    let prefix = output.strip_suffix(b"\n")?;
    if prefix.len() > OBSERVATION_PATH_BYTE_CAP
        || prefix.contains(&b'\n')
        || (!prefix.is_empty() && !prefix.ends_with(b"/"))
    {
        return None;
    }
    std::str::from_utf8(prefix).ok()
}
