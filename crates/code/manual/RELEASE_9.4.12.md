# Core and ACP 9.4.12 and Aster CLI 0.5.13

The minimal terminal UI clips live content to the available buffer during
resize and reserves the last row for input or a modal. Fullscreen command
previews use consistent indentation.

ACP on Windows isolates Git subprocess input from the protocol stream.
Regression coverage now exercises background timeouts followed by a write
in the same session and resizing the terminal during an active turn.
The existing parent and child deadline handling and interrupted tool recovery
were rechecked with process tests and bounded models.

Install CLI 0.5.13 for the terminal fix and the matching ACP companion.
