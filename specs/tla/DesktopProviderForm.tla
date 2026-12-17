------------------------- MODULE DesktopProviderForm -------------------------
EXTENDS TLC
\* A fresh provider, with no previously saved key. Values classify input;
\* no actual secret or environment variable value is part of this model.
Modes == {"vault", "env", "none"}
VARIABLES mode, typed, name, result
vars == <<mode, typed, name, result>>

Init == /\ mode = "none" /\ typed = FALSE
        /\ name = "empty" /\ result = "draft"

Choose(m) ==
    /\ mode' = m
    /\ typed' = IF m = mode THEN typed ELSE FALSE
    /\ UNCHANGED name
    /\ result' = "draft"

Edit ==
    /\ result' = "draft"
    /\ UNCHANGED mode
    /\ CASE mode = "env" -> /\ name' \in {"empty", "invalid", "unset", "ready"}
                              /\ UNCHANGED typed
         [] mode = "vault" -> /\ typed' \in BOOLEAN /\ UNCHANGED name
         [] OTHER -> FALSE

Save ==
    /\ UNCHANGED <<mode, typed, name>>
    /\ result' = CASE mode = "vault" -> IF typed THEN "vault" ELSE "keyRequired"
                    [] mode = "none" -> "anonymous"
                    [] name = "empty" -> "envRequired"
                    [] name = "invalid" -> "envInvalid"
                    [] name = "unset" -> "hostRejected"
                    [] OTHER -> "reference"

Next == (\E m \in Modes : Choose(m)) \/ Edit \/ Save
Spec == Init /\ [][Next]_vars

NoStaleKey == typed => mode = "vault"
SafeSave ==
    /\ (result = "vault" => mode = "vault" /\ typed)
    /\ (result = "reference" => mode = "env" /\ name = "ready")
    /\ (result = "anonymous" => mode = "none")
    /\ (mode = "env" /\ result # "draft" /\ name # "ready" =>
          result = [empty |-> "envRequired", invalid |-> "envInvalid",
                    unset |-> "hostRejected"][name])

\* A selection that stays in vault mode cannot erase a typed key.
Reselect == [][((mode = "vault" /\ typed /\ Choose("vault")) => typed')]_vars
=============================================================================
