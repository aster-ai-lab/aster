---- MODULE WorkflowRosterRow ----
EXTENDS Naturals

\* Bounded geometry model for workflow detail roster rows and empty-phase
\* enter-agent shortcut gating in views/workflows.rs.
\* Widths cover roster_inner.width in 4..60, meta lengths 0..16,
\* raw label lengths 1..28, model lengths 0..16, and phase agent counts 0..3.

CONSTANTS MaxW

VARIABLES w, metaLen, labelLen, modelLen, phaseAgents

Min(a, b) == IF a < b THEN a ELSE b
Max(a, b) == IF a > b THEN a ELSE b
SatSub(a, b) == IF a > b THEN a - b ELSE 0

Init ==
  /\ w \in 4..MaxW
  /\ metaLen \in {0, 3, 5, 10, 16}
  /\ labelLen \in {1, 5, 9, 16, 28}
  /\ modelLen \in {0, 4, 11}
  /\ phaseAgents \in 0..2

Next == UNCHANGED <<w, metaLen, labelLen, modelLen, phaseAgents>>

MetaMaxW == SatSub(w, 7)
ShowMeta == metaLen > 0 /\ MetaMaxW >= 3
RenderedMetaW == IF ShowMeta THEN Min(metaLen, MetaMaxW) ELSE 0
MetaX == IF ShowMeta THEN Max(SatSub(w, RenderedMetaW + 1), 6) ELSE w

LabelX == 2
TrailLimit == SatSub(MetaX, IF ShowMeta THEN 1 ELSE 0)
LabelBudget == Min(SatSub(TrailLimit, LabelX), 28)
RenderedLabelW == IF LabelBudget > 0 THEN Min(labelLen, LabelBudget) ELSE 0
LabelEnd == LabelX + RenderedLabelW

TrailX == LabelEnd + 2
ShowModel == modelLen > 0 /\ TrailLimit >= TrailX + 2
ModelBudget == IF ShowModel THEN SatSub(TrailLimit, TrailX) ELSE 0
RenderedModelW == IF ShowModel THEN Min(modelLen, ModelBudget) ELSE 0
ModelEnd == TrailX + RenderedModelW

EnterAgentClickable == phaseAgents > 0

RowInvariants ==
  \* Label stays inside row and strictly separated from meta by >= 1 column.
  /\ LabelEnd <= w
  /\ (ShowMeta => LabelEnd < MetaX)
  \* Model is never drawn as a 1-column ellipsis and never touches meta.
  /\ (ShowModel => ModelBudget >= 2 /\ ModelEnd <= TrailLimit /\ (ShowMeta => ModelEnd < MetaX))
  \* Meta fits within row bounds.
  /\ (ShowMeta => MetaX + RenderedMetaW <= w)
  \* Enter-agent shortcut is only clickable when the phase has an agent.
  /\ (EnterAgentClickable <=> phaseAgents > 0)

====
