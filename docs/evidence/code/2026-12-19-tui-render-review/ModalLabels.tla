-------------------------- MODULE ModalLabels --------------------------
EXTENDS Naturals, Sequences
VARIABLES width, pad, tight, title
Init == /\ width \in 20..120
        /\ pad \in {1,2}
        /\ tight \in BOOLEAN
        /\ title \in {<<"Pick model","Model">>,<<"Pick theme","Theme">>,
            <<"Pick reasoning effort","Effort">>,<<"Pick option","Option">>,
            <<"How-to Guides","Guides">>,<<"Getting Started","Guide">>,
            <<"Resume session","Resume">>,<<"Settings > Reset 'Compact mode'","Reset">>}
Next == UNCHANGED <<width,pad,tight,title>>
Border == width - 12
Body == width - 2 - 2*pad
Heading == IF Len(title[1]) <= Border THEN title[1] ELSE title[2]
Copy == IF tight THEN "c ID" ELSE IF Body >= Len("c copy session ID") THEN "c copy session ID" ELSE "c copy ID"
Fits == /\ Len(Heading) <= Border
        /\ Len(Copy) <= Body
        /\ (Heading # title[1] => Len(title[1]) > Border)
============================================================================
