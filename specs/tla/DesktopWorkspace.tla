-------------------------- MODULE DesktopWorkspace --------------------------
EXTENDS Naturals, Sequences, FiniteSets, TLC

CONSTANTS Tabs, Editors, None
ASSUME /\ Editors \subseteq Tabs
       /\ None \notin Tabs

VARIABLES order, active, dirty, maximized, beside
vars == <<order, active, dirty, maximized, beside>>

Ids(s) == {s[i] : i \in 1..Len(s)}
Pos(s,x) == CHOOSE i \in 1..Len(s) : s[i] = x
Remove(s,closed) == SelectSeq(s, LAMBDA id : id \notin closed)
Before(s,x) == SubSeq(s,1,Pos(s,x)-1)
After(s,x) == SubSeq(s,Pos(s,x)+1,Len(s))

Init == /\ order = <<>>
        /\ active = None
        /\ dirty = {}
        /\ maximized = FALSE
        /\ beside = FALSE

Open(x) == /\ order' = IF x \in Ids(order) THEN order ELSE Append(order,x)
           /\ active' = x
           /\ UNCHANGED <<dirty,maximized,beside>>

Move(x,y) ==
  LET fewer == Remove(order,{x})
      index == Pos(order,y)
  IN /\ order' = SubSeq(fewer,1,index-1) \o <<x>> \o SubSeq(fewer,index,Len(fewer))
     /\ UNCHANGED <<active,dirty,maximized,beside>>

Edit(x) == /\ dirty' = IF x \in dirty THEN dirty \ {x} ELSE dirty \cup {x}
           /\ UNCHANGED <<order,active,maximized,beside>>

Close(S,consent) ==
  LET remaining == Remove(order,S)
      right == Remove(After(order,active),S)
  IN IF (dirty \intersect S # {}) /\ ~consent THEN UNCHANGED vars
     ELSE /\ order' = remaining
          /\ dirty' = dirty \ S
          /\ active' = CASE Len(remaining) = 0 -> None
                           [] active \notin S -> active
                           [] Len(right) > 0 -> Head(right)
                           [] OTHER -> remaining[Len(remaining)]
          /\ maximized' = maximized /\ Len(remaining) > 0
          /\ beside' = beside /\ Len(remaining) > 0

Next ==
  \/ \E x \in Tabs : Open(x)
  \/ \E x \in Ids(order), y \in Ids(order) : Move(x,y)
  \/ \E x \in Editors \intersect Ids(order) : Edit(x)
  \/ /\ active # None
     /\ \E S \in SUBSET Ids(order), consent \in BOOLEAN : Close(S,consent)
  \/ /\ active # None
     /\ UNCHANGED <<order,active,dirty>>
     /\ \/ /\ maximized' = ~maximized
           /\ UNCHANGED beside
        \/ /\ beside' = ~beside
           /\ UNCHANGED maximized

Unique == /\ Ids(order) \subseteq Tabs
          /\ Cardinality(Ids(order)) = Len(order)
Active == IF Len(order) = 0 THEN active = None ELSE active \in Ids(order)
EditorsOnly == dirty \subseteq (Editors \intersect Ids(order))
EmptyResets == Len(order) = 0 => (~maximized /\ ~beside /\ dirty = {})
=============================================================================
