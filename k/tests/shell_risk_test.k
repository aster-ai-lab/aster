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
