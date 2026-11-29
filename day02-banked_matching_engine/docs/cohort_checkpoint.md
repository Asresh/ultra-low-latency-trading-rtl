# Continuous-book cohort checkpoints

A venue can capture a group of instruments before a planned FPGA restart or check a recovery image against a standby machine. A common-cut export preserves the books as they stood after the selected instruments completed their previously admitted commands. The corresponding restore preserves each order's owner, age, total, visible slice and reserve peak. The operator can restore several books together while a neighboring instrument continues matching.

```mermaid
flowchart LR
    Q["Ordinary orders and queries"] --> B["Native continuous reserve books"]
    S["Cohort selection"] --> F["Fence selected banks and drain admitted work"]
    F --> B
    B -->|Ranked native snapshot| A["Bank headers, order rows, CRC seal"]
    A --> I["RSC1 image for storage and replay"]
    I --> U["Upload complete image"]
    U --> R["Check destination revisions"]
    R --> C["Native BEGIN and ordered ROWs"]
    C --> M["Check every selected stage is ready"]
    M -->|Approved| P["Publish all selected books on one edge"]
    M -->|Abort or failure| D["Discard owned stages and preserve active books"]
    classDef data fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef gate fill:#ffedd5,stroke:#c2410c,color:#431407
    classDef stage fill:#ede9fe,stroke:#6d28d9,color:#2e1065
    classDef operation fill:#dcfce7,stroke:#15803d,color:#052e16
    class Q,B,A,I data
    class S,F,R gate
    class U,C,M stage
    class P,D operation
```

## Native integration

The optional cohort top wraps the same continuous workers as the standalone reserve matcher. It retains the ordinary command ABI and replies with the original bank, tag, command and event sequence, native order ID and result. An independent control interface manages at most one archive transaction. Normal traffic for other banks can advance subject to the shared ready/valid command and result channels. A held earlier result at the shared arbiter can delay internal responses. [Cohort controller](../reserve_cohort_checkpoint.sv) · [Native banked core](../reserve_matching_core.sv) · [Single-bank ABI](reserve_matcher.md)

**Export.** START selects a nonempty bank mask and a positive increasing identity. Selected ingress closes on that edge. The controller waits for all earlier ordinary commands for those banks and their terminal responses to transfer. It then reads their native SNAPSHOTs while the selected books remain fenced. The common cut is after the selected commands drain. The matched banks are captured in ascending index order. The fence lasts through delivery of the archive and terminal receipt.

**Restore.** START selects the destination mask and expected current admission revisions. The complete image comes in while normal traffic can proceed. The canonical seal closes selected admission after transfer. Earlier admitted work drains, including any ordinary command accepted on that edge. The controller then compares the selected revisions and checks staging ownership. A previous manual BEGIN can own a destination bank and causes the attempt to stop before staging. The controlled restore uses the ordinary native BEGIN and ROW responses to prepare every selected bank. It preserves those native sequence counters, including the commands spent during a failed attempt.

**Decision.** `restore_waiting` identifies a prepared restore. Send the matching identity with `decision_publish` asserted to publish or deasserted to discard. The native banked core qualifies the complete mask before pulsing any worker. All armed workers select their staged rows on the same rising edge. The output `atomic_publish` identifies that edge. A denied row, mismatched native acknowledgment, or operator abort discards only stages owned by this controller. BEGIN and ROW each require a terminal acknowledgment. The controller uses the native terminal flag to delimit variable-length SNAPSHOT streams. The active books remain readable after the terminal receipt reopens admission. A foreign identity is counted and leaves the relevant upload or decision open.

**Revisions.** Each bank exposes a saturating unsigned admission revision. An accepted ordinary potential mutation consumes one revision, including a native reject or a manual import command. Read-only level, order and snapshot commands keep the revision. A common restore advances every selected bank one time. A saturated destination requires a fresh shared reset interval before it can pass the restore guard. A captured source revision describes the archived bank. For replacement, the operator explicitly supplies the current destination revision, even when it differs from the source revision. Shared reset clears live books, staging and revision namespaces. Link or venue acknowledgments and any external execution journals use their own checkpoint boundary.

## Archive records

Each record carries the transaction identity out of band and a ready/valid handshake. Input and output fields hold stable until transfer. A bank header appears exactly once per selected bank, in ascending bank order, and is followed by exactly its announced number of rows. An empty bank has a header and zero rows. The stream ends with a seal. Fields unused for a record kind are zero.

| Kind | Bank | Index | Revision | Row | CRC |
| ---: | --- | --- | --- | --- | --- |
| 0 | Selected bank | Count | Source admission revision | Zero | Zero |
| 1 | Current bank | Zero-based native rank | Zero | ID, side, limit, total, visible, peak, owner | Zero |
| 2 | Zero | Zero | Zero | Zero | IEEE CRC-32 of all preceding records |

For the CRC, concatenate kind, bank, index, revision and row in that most-significant-first field order. Round each record up to whole bytes with zero high bits, then process byte zero first. Use the standard reflected IEEE CRC-32 polynomial and initial/final complement. The `RSC1` file stores the same fixed-width record words plus version and geometry metadata. It includes the native wire CRC and a separate CRC protecting the file header, data and wire CRC. A saved file is checked for exact size, canonical order, duplicate IDs, crossed rows and valid displayed amounts before it produces an upload plan. [Archive codec and compiler](../cohort_checkpoint.py)

| DONE status | Meaning |
| ---: | --- |
| 0 | Archive transfer complete or every selected book published |
| 1 | Zero, repeated or decreasing identity |
| 2 | Empty mask |
| 3 | Unexpected record, bank, rank, count or reserved field |
| 4 | Seal differs from the computed CRC |
| 5 | A destination revision differed or saturated |
| 6 | Native stage already owned by another importer or a native command rejected |
| 7 | Native command acknowledgment was inconsistent |
| 8 | Matching operator decision chose discard |

DONE includes the identity, mask, operation, status, native reason, affected bank where known, retained row count and computed CRC. The bank-count encoding identifies a transaction-wide result. A rejected identity or empty mask returns bank zero. Pending results and the shared response sink determine fence duration. The default geometry uses bounded arrays for live and archived records. Synthesis is generic and target timing depends on physical implementation.

## Reproduce

```sh
make test-cohort lint-cohort synth-cohort formal-cohort waveform-cohort
python3 -B cohort_checkpoint.py inspect build/cohort/wave/captured.rsc
python3 -B cohort_checkpoint.py restore build/cohort/wave/captured.rsc --identity 7 --expect 0=5 --expect 2=3
```

The independent test checks the existing native book model while the RTL fixture records an actual export and feeds those same frames back to the matcher. It covers hidden reserve and refreshed FIFO age, a stale revision, broken CRC, crossed rows, manual stage ownership, mismatched acknowledgments, a held ordinary receipt, a successful unselected-bank trade admission and a two-bank visible count change on the publish edge. After replay, the first two fills still select the expected maker order. The reduced formal test checks native metadata, stage ownership, publication preconditions and held channels. [Native scoreboard](../cohort_verify.py) · [RTL fixture](../tb_reserve_cohort_checkpoint.sv) · [Formal configuration](../formal/cohort_checkpoint.sby)

![Selected banks wait for a prior result before publishing their common-cut archive](cohort_checkpoint_export.svg)

At 365 ns the export fences banks zero and two. Their earlier ordinary receipt transfers at 475 ns. Native rank capture completes by 595 ns, and the six held export records conclude with the seal transfer at 885 ns.

![Two staged books publish on one edge while their neighbor continues matching](cohort_checkpoint_restore.svg)

The two target stages are ready at 1,915 ns. The unfenced peer admits an ordinary order and offers its receipt at 2,085 ns. A foreign decision at 2,125 ns leaves the stages pending. The matching decision at 2,145 ns publishes banks zero and two together. Their active live-order counts change from zero and two to two and one on that edge. The peer keeps its one live order. The completion remains held until 2,215 ns.
