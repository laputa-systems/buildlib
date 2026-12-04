# Frozen VM reference

[Registry](registry.json) lists every required row, its lane, scale, state and
any exclusion from matching against mise. [Availability](availability.json)
records the scope of this collection: every native timing row is unavailable.

| Bundle | Rows | Blocks per row (warmups + retained) | Use |
| --- | ---: | --- | --- |
| [p2-vm](p2-vm/) | 9 | 3 + 30 | Recovered raw P2 baseline and text attribution; predates sample admission |
| [original-r5-vm](original-r5-vm/) | 9 | 3 + 30 | R0-admitted reference against unchanged P2 sources |
| [r1-vm](r1-vm/) | 12 | 3 + 3 | Repeated preparation |
| [r2-vm](r2-vm/) | 15 | 3 + 3 | Lock, fetch and install states |
| [r3-vm](r3-vm/) | 8 | 3 + 3 | Layered, closure and native evidence |
| [r4a-vm](r4a-vm/) | 5 | 3 + 3 | Release trees and assembly |
| [r4b-vm](r4b-vm/) | 1 | 3 + 3 | Binary scan; macOS signing unavailable |

Each bundle contains exact source and harness revisions/digests, command and
interpreter identities, fixture settings, host information, raw controls and
ordered observations, and the saved summary. JSON Lines logs are compressed
losslessly; `state.json.gz` holds distinct retained text configs, locks and
transport maps keyed by SHA-256. The R1 fixture manifest is copied verbatim.
Generated trees, binaries and binary profiler dumps are not tracked. The
`SHA256SUMS` in each independently replayable bundle covers all its files.
Retention is the Git history of this directory.

These are separate runs, not one pooled comparison. The expandable reference
uses candidate runtime digest `87b25881c` across all 50 rows, but different
harness revisions and baseline commits; use each bundle's exact provenance.
All were collected on an Ubuntu x86-64 KVM VM with a private musl loader. The
expanded rows are exploratory and neither a performance pass nor a regression
verdict. The original nine candidate rows all missed their normalized 1.25x
target in the R5 comparison. The expanded R3 matched rows retain their raw
headline, with startup diagnostic. No conclusion qualifies another host.

Elapsed time is fresh-process wall time; recorded initial cache/output states
do not control OS page-cache warmth. Release rows retain scoped driver peak
RSS and archive size; there is no bundle-wide process-tree peak. Missing
CPU, allocation, filesystem and I/O profiles are unavailable, not zero.
