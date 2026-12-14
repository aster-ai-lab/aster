---- MODULE TuiHistoryReflow ----
\* sync: c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* A settled Fullscreen history view with follow mode off, a fixed viewport
\* height and nonempty logical lines. Omit gap rows, sticky headers, lazy
\* measurement, and display-cell calculation. The old and new width use
\* the same content. Each logical line takes at least one rendered row.
EXTENDS Naturals
CONSTANT Bound

\* anchor lineLengths: crates/terminal/crates/codegen/aster-pager/src/scrollback/state/layout.rs:401-415@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor width: crates/terminal/crates/codegen/aster-pager/src/scrollback/state/mod.rs:1359-1380@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor viewport: crates/terminal/crates/codegen/aster-pager/src/scrollback/state/mod.rs:1350-1353@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor offset: crates/terminal/crates/codegen/aster-pager/src/scrollback/state/layout.rs:382-386@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor previousLine: model-only — witness of the line at the top before the last reflow
VARIABLES lineLengths, width, viewport, offset, previousLine

Lines == 1..Bound
Widths == {2, 3}
Min(a, b) == IF a <= b THEN a ELSE b
Max(a, b) == IF a >= b THEN a ELSE b

Rows(line, w) == (lineLengths[line] + w - 1) \div w
RECURSIVE Start(_, _)
Start(line, w) == IF line = 1 THEN 0
                 ELSE Start(line - 1, w) + Rows(line - 1, w)
MaxOffset(w) == Max(0, Start(Bound + 1, w) - viewport)
LineAt(row, w) == CHOOSE line \in Lines:
    /\ Start(line, w) <= row
    /\ row < Start(line + 1, w)
PageRows == Max(1, viewport - 2)

Init == /\ lineLengths \in [Lines -> 1..(Bound + 1)]
        /\ width \in Widths
        /\ viewport \in 1..Bound
        /\ offset \in 0..MaxOffset(width)
        /\ previousLine = 0

\* anchor PageUp: crates/terminal/crates/codegen/aster-pager/src/scrollback/state/nav.rs:354-358@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
PageUp == /\ offset > 0
          /\ offset' = Max(0, offset - PageRows)
          /\ previousLine' = 0
          /\ UNCHANGED <<lineLengths, width, viewport>>

\* anchor PageDown: crates/terminal/crates/codegen/aster-pager/src/scrollback/state/nav.rs:362-367@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
PageDown == /\ offset < MaxOffset(width)
            /\ offset' = Min(MaxOffset(width), offset + PageRows)
            /\ previousLine' = 0
            /\ UNCHANGED <<lineLengths, width, viewport>>

\* anchor Reflow: crates/terminal/crates/codegen/aster-pager/src/scrollback/state/layout.rs:421-472@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
Reflow == \E newWidth \in Widths \ {width}:
    LET line == LineAt(offset, width)
        oldSubrow == offset - Start(line, width)
        newSubrow == Min(oldSubrow, Rows(line, newWidth) - 1)
        anchoredTop == Start(line, newWidth) + newSubrow
    IN /\ width' = newWidth
       /\ previousLine' = line
       /\ offset' = Min(anchoredTop, MaxOffset(newWidth))
       /\ UNCHANGED <<lineLengths, viewport>>

Next == PageUp \/ PageDown \/ Reflow

ScrollOffsetStaysInRange == offset \in 0..MaxOffset(width)

\* The viewport cannot start in the line if its first row is beyond the
\* last valid top offset. Otherwise, the same line can remain at the top.
ReflowKeepsVisibleLine == IF previousLine = 0 \/ offset > MaxOffset(width)
                         THEN TRUE
                         ELSE Start(previousLine, width) <= MaxOffset(width)
                              => LineAt(offset, width) = previousLine
====
