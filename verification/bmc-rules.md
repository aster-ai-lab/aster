# ACP NDJSON line limit

The bounded model check reads the production `frame_fits` module directly.
The line reader's 64 MiB maximum includes the newline delimiter.

The reader may add a chunk exactly when the mathematical sum of the buffered
and incoming byte counts is at most 64 MiB. Both counters range over the entire
native `usize` domain. There are no preconditions and no loops.

The harness compares the production decision against a sum in `u128`. It
checks safety and reaches cases below the limit, at the limit, one byte beyond
the limit, and beyond the range of `usize`. The rules were frozen for this
local verification without a separate human review.
