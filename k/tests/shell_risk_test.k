import std;
import aster_core;

fn test_sensitive_inputs_are_not_unattended_commands() {
    for command in [
        "cat .git-credentials", "less ~/.netrc", "cat './中文 目录/.env.local'",
        "cat .e''nv", "cat < .bashrc", "cat .zshenv | wc", "more .profile",
        "cat .ssh/id_ed25519", "cat .aws/credentials", "cat .docker/config.json",
        "base64 .npmrc", "grep -n token config.acl", "cat .git/config",
        "sh -c 'cat ./nested/.env'", "cat C:\\Users\\test\\.netrc",
        "git --no-pager show HEAD:.env", "git -C . --no-pager show HEAD:dir/.env.local",
        "git diff -- '*.env*'", "git diff -- ':(attr:private)'",
        "git --no-pager log -L 1,3:.env", "git log -L1,3:dir/.env",
        "git log --stdin", "git --no-pager show 'HEAD:*.env'",
        "cat *", "cat ?foo", "cat [a-z-]*", "cat ../src/*.txt", "cat /tmp/*.txt",
        "head -c -1 .env", "tail -c +1 .env", "head -n 2 .env", "head -c 1024 .env",
    ] {
        assert(shell_risk::refusal(command).len > 0);
    }
}

fn test_unrelated_shell_syntax_preserves_existing_admission() {
    for command in [
        "git status", "git log --oneline", "git diff --stat", "git show HEAD:src/main.k",
        "cat './中文 目录/readme.md'", "wc -c .env", "test -f .netrc",
        "cat .env.example", "printf '%s' '*.txt'", "rg 'a[b]*' src", "head -n 50 README.md",
        "rm -rf build/tmp", "cat > output.txt", "echo hello > /dev/null",
    ] {
        assert(shell_risk::refusal(command).len == 0);
    }
}

fn test_protected_inputs_require_explicit_non_reusable_review() {
    for command in ["head -c 1 .env", "tail -c 256 .netrc", "git diff", "git --no-pager show HEAD",
        "git log -p", "cat ./src/*.k", "cat \"$file\"", "sh -c 'head -c 3 .env'"] {
        var review = false;
        assert(shell_risk::inspect(command, review).len == 0 && review);
        assert(shell_risk::refusal(command).len > 0);
    }
    for command in ["head -c 257 .env", "head -c 3 .env && cat .env", "wc -c .env && cat .env",
        "git --no-pager log -L1,3:.env", "git -C . diff -- ':(glob)**/.env'", "cat .netrc",
        "cat ../../dir/*.txt", "cat ./link/../*.txt", "cat .git-credentials", "cat < .env"] {
        var review = false;
        assert(shell_risk::inspect(command, review).len > 0);
    }
    for command in ["test \"$(cat answer.txt)\" = 42", "echo exit=$?", "echo $(command -v git)", "cat data > out"] {
        assert(shell_risk::refusal(command).len == 0);
    }
}

fn test_shell_predicates_are_not_filename_patterns() {
    for command in [
        "if [ -f '中文 目录/report' ]; then echo ready; fi",
        "while [ \"$counter\" -lt 12 ]; do\n  counter=$((counter + 1))\ndone",
        "if [ \"$ready\" = 1 ]; then\n  git log -2 --oneline >/dev/null\nfi",
    ] {
        assert(shell_risk::refusal(command).len == 0);
    }
    for command in [
        "cat [-a]*", "if [ -f ../*.txt ]; then echo ready; fi", "echo \"$counter\"",
        "if [ \"$counter\" -lt 12 ]; then cat .env; fi", "if [ \"$(cat .netrc)\" = 1 ]; then true; fi",
        "git log -2 --oneline --stdin", "git log -2 --oneline -p", "git log -1 --oneline > .env",
        "echo hello\ngit log -5 --oneline >/dev/null\ncat \"$secret\"",
    ] {
        assert(shell_risk::refusal(command).len > 0);
    }
}

fn test_heredoc_bodies_are_not_scanned_as_shell_globs() {
    for command in [
        "cat > /tmp/cls-harness/package.json <<'EOF'\n{\n  \"name\": \"cls-harness\",\n  \"files\": [\"*.py\"]\n}\nEOF",
        "python3 - <<'PY'\nimport json\nprint({\"pattern\": \"*.py\"})\nPY",
        "grep -n pattern <<-EOF\n\t{\"pattern\": \"*.py\"}\nEOF",
    ] {
        assert(shell_risk::refusal(command).len == 0);
    }
    assert(shell_risk::refusal("cat > /tmp/x <<'EOF'\nrm -rf /\nEOF\nrm -rf /tmp/*").len > 0);
    assert(shell_risk::refusal("sh -c <<'EOF'\nrm -rf /\nEOF").len > 0);
    var review = false;
    assert(shell_risk::inspect("cat <<EOF\n$(rm -rf /)\nEOF", review).len == 0 && review);
    assert(shell_risk::refusal("cat <<EOF\n$(rm -rf /)\nEOF").len > 0);
    assert(shell_risk::refusal("echo \"literal << not a heredoc\"\nrm -rf /").len > 0);
}

fn test_read_only_globs_and_bounded_logs_do_not_require_review() {
    for command in [
        "ls -d /root/.npm/_npx/*/node_modules/playwright",
        "wc -l vllm/v1/*.py vllm/v1/core/*.py",
        "git log --oneline -20",
        "grep \"$pattern\" src/file.k",
        "grep -l \"acct-ledger\" dist/*",
        "curl -s http://main:8080/users?name=test",
        "cd /app/vllm && ls vllm/v1/ && echo \"---\" && ls vllm/v1/core/ 2>/dev/null && echo \"---\" && wc -l vllm/v1/*.py vllm/v1/core/*.py 2>/dev/null | tail -20",
    ] {
        assert(shell_risk::refusal(command).len == 0);
    }
    for command in ["cat *", "cat \"$file\"", "rm -rf /tmp/*",
        "python3 -c \"import json; print({\\\"pattern\\\": \\\"*.py\\\"})\""] {
        assert(shell_risk::refusal(command).len > 0);
    }
}

fn test_parentheses_in_interpreter_code_are_not_shell_functions() {
    for command in [
        "python3 -c 'print(open(\"/etc/hosts\").read())'",
        "python3 - <<'EOF'\ndata = open(\"/etc/hosts\", \"rb\").read()\nprint(len(data))\nEOF",
        "echo \"def foo(): pass\"",
        "echo def foo(): pass",
        "print(open(\"/etc/hosts\").read())",
    ] {
        var review = false;
        let reason = shell_risk::inspect(command, review);
        assert(reason != "shell function definition");
        assert(shell_risk::refusal(command) != "shell function definition");
    }
    assert(shell_risk::refusal("foo() { echo hi; }; foo") == "shell function definition");
    assert(shell_risk::refusal("foo () { echo hi; }") == "shell function definition");
    assert(shell_risk::refusal("foo()\n{ echo hi; }") == "shell function definition");
    assert(shell_risk::refusal("if true; then foo() { echo hi; }; fi") == "shell function definition");
    assert(shell_risk::refusal("if true; then sudo id; fi") == "privilege escalation");
}

fn test_heredoc_and_quoted_substitution_bypasses_are_blocked() {
    for command in [
        "cat <<< foo\nrm -rf /",
        "bash <<EOF\nrm -rf /\nEOF",
        "sh <<'EOF'\nrm -rf /\nEOF",
        "/bin/bash -s <<EOF\nrm -rf /\nEOF",
        "cat <<EOF|bash\nrm -rf /\nEOF",
        "cat <<EOF;\nEOF\nrm -rf /",
        "echo \"$(rm -rf /)\"",
        "echo \"`rm -rf /`\"",
    ] {
        var review = false;
        let reason = shell_risk::inspect(command, review);
        assert(reason.len > 0);
        assert(shell_risk::refusal(command).len > 0);
    }
    assert(shell_risk::refusal("echo '$(rm -rf /)'").len == 0);
}

fn test_workspace_subdir_cleanup_long_flags_and_readonly_proc_globs() {
    // D3: Static workspace-internal subdirectories are bounded cleanup targets,
    // while the workspace root itself, globs, and parent traversals remain blocked.
    assert(shell_risk::refusal("rm -rf /app/__pycache__ && ls -la /app", 0, "/app").len == 0);
    assert(shell_risk::refusal("rm -rf /app/build/cache", 0, "/app").len == 0);
    assert(shell_risk::refusal("rm -rf /var/folders/ws/__pycache__", 0, "/private/var/folders/ws").len == 0);
    assert(shell_risk::refusal("rm -rf /var/folders/ws", 0, "/private/var/folders/ws").len > 0);
    assert(shell_risk::refusal("rm -rf /app", 0, "/app").len > 0);
    assert(shell_risk::refusal("rm -rf /app/", 0, "/app").len > 0);
    assert(shell_risk::refusal("rm -rf /app/*", 0, "/app").len > 0);
    assert(shell_risk::refusal("rm -rf /app/../etc", 0, "/app").len > 0);
    assert(shell_risk::refusal("rm -rf /tmp/other", 0, "/app").len > 0);

    // D4: Long interpreter flags containing 'c' are not inline `-c` code,
    // while `-c` still triggers inline_code review.
    assert(shell_risk::refusal("node --check app.js").len == 0);
    assert(shell_risk::refusal("python3 --check-hash-based-pycs default -m py_compile app.py").len == 0);
    assert(shell_risk::refusal("python3 -c 'print(1)'").len > 0);

    // D5: Read-only tools may glob non-sensitive absolute paths (e.g. /proc),
    // and workspace-internal globs are not catastrophic_operation, while
    // external non-readonly globs remain blocked.
    assert(shell_risk::refusal("grep -l verify /proc/[0-9]*/cmdline").len == 0);
    var review = false;
    assert(shell_risk::inspect("python3 -m pytest /app/tests/*.py", review, 0, "/app").len == 0);
    assert(shell_risk::refusal("cat /tmp/*.txt", 0, "/app").len > 0);
    assert(shell_risk::refusal("grep token /etc/*.env", 0, "/app").len > 0);
}
