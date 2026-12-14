---- MODULE TuiStickyGeometry ----
\* sync: c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* Three prompt/answer turns with settled geometry. Span sizes include the
\* trailing gap. A frame can update two answer heights while gaps stay fixed.
\* The anchors link to the baseline Rust methods changed in the working tree.
EXTENDS Integers
CONSTANT Bound

Views == 0..3
Entries == 1..6
Prompts == {1, 3, 5}
Answers == {2, 4, 6}

\* anchor spanRows: crates/terminal/crates/codegen/aster-pager/src/scrollback/state/layout.rs:43-44@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor rowStarts: crates/terminal/crates/codegen/aster-pager/src/scrollback/state/layout.rs:51-52@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor promptRows: crates/terminal/crates/codegen/aster-pager/src/scrollback/state/layout.rs:53-54@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor view: crates/terminal/crates/codegen/aster-pager/src/scrollback/state/selection.rs:42-65@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor extent: crates/terminal/crates/codegen/aster-pager/src/scrollback/state/layout.rs:950-967@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
VARIABLES spanRows, rowStarts, promptRows, view, extent

First(v) == IF v = 0 THEN 1 ELSE 2 * v - 1
Last(v) == IF v = 0 THEN 6 ELSE 2 * v
CachedExtent(rows, starts, v) ==
    starts[Last(v)] - starts[First(v)] + rows[Last(v)]

RECURSIVE Prefix(_, _)
Prefix(rows, index) == IF index = 1 THEN 0
                       ELSE Prefix(rows, index - 1) + rows[index - 1]

Init ==
    /\ spanRows = [index \in Entries |-> 1]
    /\ rowStarts = [index \in Entries |-> index - 1]
    /\ promptRows = [prompt \in Prompts |-> rowStarts[prompt]]
    /\ view = 0
    /\ extent = CachedExtent(spanRows, rowStarts, view)

\* anchor ChangeView: crates/terminal/crates/codegen/aster-pager/src/scrollback/state/selection.rs:21-39@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
ChangeView ==
    \E next \in Views \ {view}:
        /\ view' = next
        /\ extent' = CachedExtent(spanRows, rowStarts, next)
        /\ UNCHANGED <<spanRows, rowStarts, promptRows>>

\* anchor UpdateGeometry: crates/terminal/crates/codegen/aster-pager/src/scrollback/state/mod.rs:1475-1503@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
UpdateGeometry ==
    \E first, second \in Answers, d1, d2 \in {-1, 0, 1}:
        /\ first < second
        /\ (d1 # 0 \/ d2 # 0)
        /\ LET rows == [i \in Entries |-> spanRows[i]
                        + (IF i = first THEN d1 ELSE IF i = second THEN d2 ELSE 0)]
           IN /\ rows \in [Entries -> 1..Bound]
              /\ spanRows' = rows
              /\ rowStarts' = [i \in Entries |-> rowStarts[i]
                               + (IF first < i THEN d1 ELSE 0)
                               + (IF second < i THEN d2 ELSE 0)]
              /\ promptRows' = [prompt \in Prompts |-> rowStarts'[prompt]]
              /\ extent' = CachedExtent(rows, rowStarts', view)
              /\ UNCHANGED view

Next == ChangeView \/ UpdateGeometry

PromptCoordinatesMatchTheirEntries ==
    \A prompt \in Prompts: promptRows[prompt] = Prefix(spanRows, prompt)

ExtentMatchesTheCurrentView ==
    extent = Prefix(spanRows, Last(view) + 1) - Prefix(spanRows, First(view))
====
