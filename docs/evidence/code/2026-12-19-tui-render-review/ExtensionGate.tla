--------------------- MODULE ExtensionGate ---------------------
VARIABLES backend, session, modal, fetch, draft
vars == <<backend, session, modal, fetch, draft>>
Tabs == {"hooks", "plugins", "marketplace", "skills", "workflows", "mcps"}
Init == /\ backend \in {"Code", "Shell"} /\ session \in BOOLEAN
        /\ modal = "Closed" /\ fetch = "None" /\ draft = "kept"
Open == /\ UNCHANGED <<backend,session,draft>>
        /\ IF backend = "Code" THEN UNCHANGED <<modal,fetch>>
           ELSE /\ modal' \in Tabs
                /\ fetch' = IF session THEN "Now" ELSE "Pending"
Bind == /\ ~session /\ session' = TRUE
        /\ fetch' = IF fetch = "Pending" THEN "Now" ELSE fetch
        /\ UNCHANGED <<backend,modal,draft>>
Next == Open \/ Bind
NoUnsupportedRequest == backend = "Code" => (modal = "Closed" /\ fetch = "None")
SessionRequired == (fetch = "Now" => session) /\ (fetch = "Pending" => ~session)
Preserved == draft = "kept"
================================================================
