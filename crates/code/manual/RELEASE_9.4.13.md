# Core and ACP 9.4.13 and Aster CLI 0.5.14

Fullscreen command previews now show successful output on one indented
line with a count of additional lines. Running commands keep a live tail.
Failed commands highlight the final diagnostic and keep the preceding
context in a quieter color. Expand the command to read the full output.

The terminal now retains the original exit status when an ACP process
closes its output before exiting during the shutdown grace period.

ACP distinguishes a retry before the first response text from a retry
after partial output. The new `--list-provider-settings` option exposes
connection metadata without returning API keys or header values.
Core shares the ACP patch version.

Install CLI 0.5.14 for the terminal UI and its paired ACP 9.4.13 binary.
