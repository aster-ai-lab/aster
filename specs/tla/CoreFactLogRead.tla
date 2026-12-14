---- MODULE CoreFactLogRead ----
\* sync: c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* Byte framing for one fact log. "data" abstracts any byte outside CR
\* and LF. JSON, UTF-8 decoding, and the file identity are separate checks.
EXTENDS Naturals, Sequences
CONSTANT RecordLimit

Alphabet == {"data", "CR", "LF"}
FileLimit == RecordLimit + 2
Streams == UNION { [1..length -> Alphabet] : length \in 0..(FileLimit + 1) }

\* anchor source: crates/effect/src/log.rs:344-350@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor expected: crates/effect/src/log.rs:351-356@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor offset: model-only — count of bytes consumed from the open file
\* anchor lastRead: model-only — count of bytes consumed by the latest record read
\* anchor records: crates/effect/src/log.rs:362-378@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor unterminated: crates/effect/src/log.rs:379-380@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor phase: model-only — reading, accepted, or rejected
VARIABLES source, expected, offset, lastRead, records, unterminated, phase
vars == <<source, expected, offset, lastRead, records, unterminated, phase>>

Init == /\ source \in Streams
        /\ expected \in 0..FileLimit
        /\ offset = 0
        /\ lastRead = 0
        /\ records = <<>>
        /\ unterminated = FALSE
        /\ phase = "reading"

Minimum(a, b) == IF a < b THEN a ELSE b

FirstBreak(bytes, first, last) ==
    LET breaks == {i \in first..last : bytes[i] = "LF"}
    IN IF breaks = {} THEN 0
       ELSE CHOOSE i \in breaks: \A j \in breaks: i <= j

RECURSIVE WholeFileLines(_)
WholeFileLines(bytes) ==
    IF Len(bytes) = 0 THEN <<>>
    ELSE LET newline == FirstBreak(bytes, 1, Len(bytes))
         IN IF newline = 0 THEN <<bytes>>
            ELSE LET lastData == IF newline = 1 THEN 0
                                ELSE IF bytes[newline - 1] = "CR" THEN newline - 2
                                ELSE newline - 1
                 IN <<SubSeq(bytes, 1, lastData)>>
                    \o WholeFileLines(SubSeq(bytes, newline + 1, Len(bytes)))

StripEnding(record) ==
    IF record[Len(record)] # "LF" THEN record
    ELSE LET line == SubSeq(record, 1, Len(record) - 1)
         IN IF Len(line) = 0 THEN line
            ELSE IF line[Len(line)] = "CR" THEN SubSeq(line, 1, Len(line) - 1)
            ELSE line

ReadableEnd == Minimum(Len(source), expected + 1)

\* anchor ReadRecord: crates/effect/src/log.rs:346-378@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
ReadRecord ==
    /\ phase = "reading"
    /\ offset < ReadableEnd
    /\ LET capEnd == Minimum(offset + RecordLimit + 2, ReadableEnd)
           newline == FirstBreak(source, offset + 1, capEnd)
           endOffset == IF newline = 0 THEN capEnd ELSE newline
           line == StripEnding(SubSeq(source, offset + 1, endOffset))
       IN /\ offset' = endOffset
          /\ lastRead' = endOffset - offset
          /\ IF endOffset > expected \/ Len(line) = 0 \/ Len(line) > RecordLimit
             THEN /\ phase' = "rejected"
                  /\ UNCHANGED <<records, unterminated>>
             ELSE /\ records' = Append(records, line)
                  /\ unterminated' = (newline = 0)
                  /\ phase' = "reading"
    /\ UNCHANGED <<source, expected>>

\* anchor FinishRead: crates/effect/src/log.rs:351-357@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
FinishRead ==
    /\ phase = "reading"
    /\ offset = ReadableEnd
    /\ phase' = IF offset = expected THEN "accepted" ELSE "rejected"
    /\ UNCHANGED <<source, expected, offset, lastRead, records, unterminated>>

\* anchor Done: model-only — allows a settled read to idle
Done == /\ phase # "reading"
        /\ UNCHANGED vars

Next == ReadRecord \/ FinishRead \/ Done

ValidFraming ==
    /\ Len(source) = expected
    /\ LET lines == WholeFileLines(source)
       IN \A i \in DOMAIN lines: Len(lines[i]) \in 1..RecordLimit

AcceptedReadMatchesFullFile ==
    phase = "accepted" =>
        /\ ValidFraming
        /\ records = WholeFileLines(source)
        /\ unterminated =
            (IF Len(source) = 0 THEN FALSE ELSE source[Len(source)] # "LF")

ValidFramingIsNeverRefused == phase = "rejected" => ~ValidFraming

ReadsStayWithinBounds == offset <= expected + 1 /\ lastRead <= RecordLimit + 2
====
