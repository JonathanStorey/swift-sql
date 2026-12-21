# swift-sql engineering review

[JonathanStorey/swift-sql at 7e79099](https://github.com/JonathanStorey/swift-sql/tree/7e79099a7d789fe42aece76cb7509a77967b0ba4) · Swift 6.2.3 · Linux x86-64 · SQLite 3.45.3 and 3.51.3

> The tests this review names have since moved: review regressions to their topical unit suites and scenarios, open bugs to `Scenarios.KnownIssues`, and the draft storage and atomic page experiments to the guarded benchmarks. [Tests/README.md](../Tests/README.md) lists where each one is now.

**Release recommendation** — Keep the SQLite and JSONB architecture. Fix row identity and context semantics before trusting local storage with irreplaceable data. Keep the sync adapter internal until it can track the history of each upload. The most important failures silently return plausible data, so a successful save or a quiet sync loop is insufficient evidence of correctness.

| Priority | Failure | First change |
|---|---|---|
| P0 · public | Two distinct keys overwrite one row. A saved row can become reachable under the wrong key. | Preserve the full ID when binding and reading keys. |
| P0 · public | An unchanged draft can restore a deletion. A count can change which fields survive a save. | Keep an immutable edit origin. Share one merge decision between read and save. |
| P0 · sync | A read can discard a download and advance the token. A concurrent token can disappear. | Give each incoming page its own immutable batch and transaction. |
| P0 · sync | Delayed confirmations, refusals and lost replies lose edits, restore deleted records or miscount independent changes. | Have the sync provider match each acknowledgement to the upload it accepted. |
| P0 · sync | A future field survives one merge and vanishes on the next edit. | Validate the final merged document before stamping its schema. |
| P1 | Registration can silently stop working. Some accepted predicates disagree with Swift. The public JSONB codec can round or emit invalid data. | Separate schema knowledge from pending work. Tighten translation and codec checks. |

P0 means a release blocker for the affected use. P1 means a correctness issue to address before promising those semantics. The sync findings use internal APIs through the repository's own test adapter. A normal package client can encounter the public findings without any server.

## Progress tracker

The tables track work against the original review below. Keep IDs stable. When resolving a finding, retain the regression test, remove the corresponding `reviewIssue` wrapper and update its row with the decision, verification and PR link. For a policy decision, agree on the contract first and test the chosen behavior. Keep benchmark results with the relevant change.

[ReviewRegressions.swift](../Tests/SQLTests/ReviewRegressions.swift) contains 29 cases. At baseline, 22 reproduce bugs, four exercise proposed contracts and three are passing controls. There are 30 individual expected assertion failures. Each `reviewIssue` wraps one assertion with Swift Testing's non-intermittent `withKnownIssue`. An unexpected pass requires attention. Thrown setup and database errors still fail the run.

```sh
# Normal CI behavior
swift test --filter ReviewRegressions

# Surface all outstanding expectations as ordinary failures
SQL_REVIEW_STRICT=1 swift test --filter ReviewRegressions

# Focus on one case while developing a fix
SQL_REVIEW_STRICT=1 swift test --filter adjacentUnsignedIDsRemainDistinct
```

### Row identity · [#38](https://github.com/JonathanStorey/swift-sql/pull/38)

SQL-001 and SQL-002 now pass. Unsigned IDs above `Int64.max` use a tag and eight big-endian bytes. Text IDs and zone names preserve embedded zeros. SQL-003 passes for direct lookups, which reject a decoded ID different from the requested one. See #47 for download, registration, merge and list validation.

Five assertions across three review cases now run without wrappers. This left 25 known assertions after #38. Added coverage checks file reopen, key ordering, pending uploads, edits, deletes and zone isolation. This pre-production change assumes fresh stores.

### Context reads and saves · [#39](https://github.com/JonathanStorey/swift-sql/pull/39)

CTX-001, CTX-002 and SYNC-007 pass without wrappers. API-001 records the agreed first-write contract. This left 21 known assertions after #39.

**Drafts stay isolated.** Point reads, lists and counts show the draft for its ID until save or rollback. Other IDs follow the latest commit. Save merges the draft once against the original checkout, including when a peer removed the row. A read cannot turn an incoming download into an upload confirmation.

**First write establishes the checkout.** A clean fetch creates no draft. The first insert or delete captures the current resolved value as `base`. A stale struct inserted for the first time can overwrite changes committed between fetch and insert. Once a draft exists, fetching and incrementing it again counts each writer's contribution once.

**Rows resolve, connections reconcile.** A committed row’s `read(_:using:)` resolves a copy when the schema is stale, a merge is pending or a failure needs review. The private resolver supplies the validated value and the resolved row in one pass. Drafts decode directly because their `base` tracks checkout. Lists and counts share temporary results until the container revision changes.

Only the writer’s `Connection.reconcile` persists resolution during registration and registered downloads. Both overloads return `Void` and use `throws(DatabaseError)`. Merge conflicts and unreadable documents remain row failures. An unreadable storage key prevents safe addressing and raises a database error. [DatabaseTests.swift](../Tests/SQLTests/DatabaseTests.swift) compares read and write results and checks unchanged rows, rejected writes, rollback and malformed keys.

Repeated point fetches can still resolve the same pending merge. Before the resolver refactor, a five-run file-backed trial with 1,000 pending counter rows measured a median 29.60 µs per point read before registration and 3.62 µs afterward. Registration took 30.32 ms. Keep persistence out of fetch. Reassess caching after measuring the single-decode path.

[DraftIsolationTests.swift](../Tests/SQLTests/DraftIsolationTests.swift) covers memory and disk, repeated reads, deletions, rollback and counter edits. The deferred-merge test in [ListFetchTests.swift](../Tests/SQLTests/ListFetchTests.swift) checks first-write ancestry, rollback and registration. Nine focused tests passed in strict mode. The full debug suite passed on SQLite 3.45.3 and 3.51.3.

Draft isolation measurements before the resolver refactor, in release mode on Linux with SQLite 3.45.3, using `Benchmarks.savePerson` and `Benchmarks.listPerson`. Times in microseconds. One baseline run and two runs of the change give a preliminary comparison.

| Operation | #38 | #39 run 1 | #39 run 2 |
|---|---:|---:|---:|
| File draft fetch per row | 6.95 | 4.30 | 4.26 |
| File batched save per edit | 5.23 | 5.15 | 5.12 |
| First page with 50 drafts | 3,682 | 3,064 | 2,891 |
| Same page after an unrelated commit | 4,868 | 4,037 | 3,817 |
| Indexed page with 50 drafts | 210 | 192 | 185 |

Both runs showed faster draft reads and pages after an unrelated commit. Batched saves stayed close to baseline. These measurements cover isolated drafts. They do not measure the cost of repeated pending server merges.

### Registration and rollback · [#40](https://github.com/JonathanStorey/swift-sql/pull/40)

REG-001 and REG-002 pass without wrappers. **18 known assertions remain.** Type metadata and the last reconciled SQLite data version have separate lifetimes. If a transaction or its commit fails, the writer restores both maps. Earlier registrations survive and a failed refresh remains eligible for retry.

Registration and saves of a known type check `PRAGMA main.data_version`. An external commit can cause a fresh reconciliation pass even if it changed another table. Own commits do not advance this connection’s data version. A pending-upload read never performs reconciliation. When another writer may have left work pending, register the relevant types before collecting uploads.

[RegistrationTests.swift](../Tests/SQLTests/RegistrationTests.swift) covers forced commit failure, retry across two connections, unchanged repeated registration, local edits and downloads. Both full debug runs passed on SQLite 3.45.3 and 3.51.3. All 13 focused tests passed in strict mode.

The 13 focused cases and two release benchmarks passed. In one Linux run per revision, registering 10,000 settled records took 617 µs on #39 and 610 µs on #40. File-backed batched edits took 5.30 and 5.21 µs per row. Single-record insert and save took 31.32 and 32.53 µs. These timings cover normal use. They do not isolate scans after external commits.

SYNC-008 remains open for the developer-controlled server transaction API. No token behavior changed in this PR.

### Upload history (resolved)

**Superseded, Dec 21.** Every SYNC finding is fixed. SYNC-003 to 006 and 009 by matching each answer to the revision its upload was made from ([#64](https://github.com/JonathanStorey/swift-sql/pull/64)). SYNC-001, 002 and 010 by keeping each upload in flight in the row's `upload` column with an idempotency key the server stores: a lost answer is resolved by sending the same upload again, and a server version that arrives meanwhile waits unmerged for the answer. The sync adapter API stays internal. [Tests/README.md](../Tests/README.md) names each story.

### Sync provider acceptance tests (#41)

[SyncProviderTests.swift](../Tests/SQLTests/SyncProviderTests.swift) exercises six schedules. Four pass today. A tag-only reply confirms the submitted snapshot while a later edit stays pending. Duplicate replies preserve a later edit. A pull picks up a simulated server normalization before pushing a separate body edit. Reopening the database after losing a successful reply converges without another upload when there is no further edit.

Two schedules fail. Reversing two successful replies restores the older tag and document before another pull. After an accepted increment and lost reply, reopening and incrementing again before pulling leaves both sides at 3 instead of 2. The restart tests close and reopen a file, without simulating an abrupt process kill. SYNC-010 extends SYNC-002 across a restart.

Both full debug runs (SQLite 3.45.3 and 3.51.3) passed with **20 known assertions**. Run `SQL_REVIEW_STRICT=1 swift test --filter SyncProviderTests` to expose the two failures. These tests describe the behavior a provider should deliver. They add no upload storage to Swift SQL.

### Merge correctness and preservation · [#42](https://github.com/JonathanStorey/swift-sql/pull/42)

MERGE-001, MERGE-002 and API-002 run without known-issue wrappers. **17 known assertions remain.** The schema ID describes what the current model can read. A completed or merged document with unread keys remains unstamped. Validation tracks unique JSONB offsets so repeated reads cannot hide an unknown property.

**Where extra fields live.** Suppose the server adds `color` while this device only knows about a note’s title, body and likes. The [snapshot test](../Tests/SQLTests/MergePreservationTests+Snapshots.swift) follows these transitions. A dash means the column is null.

| Stage | Row | `base` | `ours` | `theirs` |
|---|---|---|---|---|
| Download | Stored | — | — | Original, red |
| First insert | Draft | Original, red | Edited, modeled fields only | — |
| Local save | Stored | — | Edited, red | Original, red |
| New download awaiting reconciliation | Stored | Original, red | Edited, red | Original, blue |
| Reconciled | Stored | — | Edited, blue | Original, blue |
| Upload confirmed | Stored | — | — | Edited, blue |
| Next insert | Draft | Edited, blue | Next edit, modeled fields only | — |

The stored `base` exists only while an older common ancestor is needed. A successful merge clears it even when `schema` remains null. A fetch alone creates no draft.

**Editing rules.** Carry unknown properties from the checkout before applying concurrent changes. Preserve nested objects and match identified elements by decoded identity, including renamed keys. Reject ambiguous duplicate identities when matching is required. Respect removals, including an optional set to nil. Preserve an untouched ordinary array. A changed array without stable identity replaces the entire array, including any unmodeled element properties.

Compare a draft only with its own checkout to discard unchanged reinsertions. A changed scalar under a matching key avoids a full model round trip. Independent edits still reach the type’s merge strategy, even when their results match. [Focused tests](../Tests/SQLTests/MergePreservationTests.swift) cover repeated edits, reopen, concurrent changes, recursive objects, arrays and independent counters.

**Verification.** Both Linux debug runs (SQLite 3.45.3 and 3.51.3) passed with 323 tests discovered, 13 opt-in benchmarks skipped and 17 known issues. All 31 focused cases passed under `SQL_REVIEW_STRICT=1`.

**Performance.** [MergeBenchmarks.swift](../Tests/SQLTests/MergeBenchmarks.swift) isolates the merge and resolution operations. Times are median microseconds per operation from five alternating release runs on Linux, using the same harness on #41 and #42. Each run processes 10,000 rows or 10,000 total array elements.

| Operation | #41 | #42 |
|---|---:|---:|
| Ordinary scalar edit | 0.51 | 0.87 |
| Reinsert reordered keys | 0.56 | 1.63 |
| Preserve a top-level field | 4.11 | 5.24 |
| Preserve a deeply nested field | 3.37 | 28.44 |
| Reorder and edit 10 identified elements | 10.52 | 102.28 |
| Reorder and edit 100 identified elements | 93.53 | 912.83 |
| Reorder and edit 1,000 identified elements | 840.65 | 8,470.44 |
| Resolve a mixed-schema server merge | 5.41 | 5.67 |

Reordered reinsertions produced 10,000 writes on #41 and zero on #42. The earlier nested and array paths dropped extra fields. The new path decodes both documents for identity and validates the result. Array cost grew roughly linearly over the measured range. The existing `savePerson` benchmark (best of five, 1,000 rows) put file-backed batch saves at 5.19 versus 5.53 µs per edit. A useful follow-up trial would collect element identities while decoding the checkout for comparison and avoid rebuilding unchanged subtrees. Require identical raw-field preservation and deletion results before accepting a speedup.

### Checkout metadata and JSONB preservation · [#43](https://github.com/JonathanStorey/swift-sql/pull/43)

**Draft metadata.** On first insert or delete, an app draft copies the resolved document into `base` and its schema ID into `schema`. A new record or a checkout without verified coverage uses null. Subsequent edits update only the proposed value and modification time. A peer download cannot change what the draft checked out. Save uses the registered model to interpret the edit and validates any merged result. The stored row’s schema continues to describe its current value. The SQLite representation remains a nullable 16-byte UUID. No columns or public APIs changed.

**What changed in the merge.** The scalar comparison follows the first different branch into nested objects and arrays. Ambiguous differences still use model comparison. When the checkout needs preservation, copy unmodeled JSONB key/value pairs directly into the edit, including the original encoded number and object bytes. For a completed draft with known extra fields, validate readability and leave the schema unset. After a three-way merge, check key coverage again since a peer may have introduced or removed fields.

**Identity and lifetime.** Swift Versioning keeps its identity paths internal. A guessed path would fail for a computed ID such as `section + number`. When an array needs matching, each document supplies its actual Swift IDs once, indexed by element byte offset for that merge. The offsets expire with the borrowed buffers. [Tests](../Tests/SQLTests/PreservationOptimizationTests.swift) cover computed identities, repeated IDs in separate arrays, dictionary removal, reordered keys and byte preservation of an unknown subtree containing `UInt64.max`. The [checkout tests](../Tests/SQLTests/MergePreservationTests+Snapshots.swift) check the draft before and after a peer update.

**Performance trials.** First, skipping redundant subtree comparisons reduced the nested case to 14.7 µs. Direct JSONB copying and offset indexing reduced it to 8.4 µs. Skipping redundant key counting on completed drafts reduced it further. Intermediate results are exploratory Linux release measurements. The final comparison below uses five alternating runs of the same [benchmark suite](../Tests/SQLTests/MergeBenchmarks.swift) on #42 and #43. The only harness adjustment sets the draft schema to match the new checkout semantics. Times are median µs per document, including the full collection for array cases.

| Operation | #42 | #43 |
|---|---:|---:|
| Ordinary scalar edit | 0.725 | 0.737 |
| Reinsert reordered keys | 1.513 | 1.605 |
| Preserve a top-level field | 4.872 | 2.690 |
| Preserve a deeply nested field | 26.709 | 7.054 |
| Reorder and edit 10 identified elements | 95.229 | 45.002 |
| Reorder and edit 100 identified elements | 847.783 | 387.320 |
| Reorder and edit 1,000 identified elements | 8,266.195 | 3,908.393 |
| Resolve a mixed-schema server merge | 5.674 | 5.883 |

Nested preservation took 74% less time. The 1,000-element case took 53% less time, still above the 3 ms target. Reordered reinsertions produced zero writes on both revisions and took 0.092 µs longer on #43. Mixed-schema reconciliation took 0.209 µs longer. Small differences need repeated measurements on target devices. The existing `savePerson` file-backed batch save measured 5.58 µs per edit on both revisions (best of five, 1,000 rows), above the 5.4 µs target.

**Verification.** Both full Linux debug suites (SQLite 3.45.3 and 3.51.3) passed with 327 tests discovered, 13 opt-in benchmarks skipped and 17 known issues. Strict mode passed all 35 focused debug tests and all 37 focused release tests including two benchmarks.

### Exact integer conversion and encoder ordering · [#44](https://github.com/JonathanStorey/swift-sql/pull/44)

JSON-001 and JSON-002 now run without known-issue wrappers. **15 known assertions remain.**

The integer decoder retains its direct digit loop for ordinary integers. Decimal and exponent tokens shift the decimal point using digits. Reject nonzero discarded digits, bound exponent arithmetic before allocating padding and check the destination integer's range. JSON5 hexadecimal integers use radix 16. This keeps `9007199254740993.0` exact even though the nearest `Double` differs.

Swift's nested container factories cannot throw. The encoder records the first failed preparation and reports it as an `EncodingError` before returning data, even when the caller leaves the invalid child empty. Finish each child before starting a sibling. A super encoder must write its value before the parent resumes.

[JSONBIntegrityTests.swift](../Tests/SQLTests/JSONBIntegrityTests.swift) uses SQLite's `jsonb(?)` as the input for numeric boundary cases, including 128-bit integers. Compare re-encoded integers byte for byte with SQLite's canonical integer blobs. Container headers may differ in width, so require strict `json_valid(?, 8)` and compare SQLite's `json(?)` output against its own JSONB for the expected document. Interleaved writes must throw.

The first version of #44 slowed ordinary Int64 array encoding from 86 to 107 ns per element. Changing the digit loop or forcing inlining did little. Built-in integer arrays now open one container and write each scalar directly. Custom Encodable types still follow the checked container path. SQLite comparisons cover all twelve built-in integer types, empty and nested arrays, and decimal widths through 128 bits.

Final paired Linux release measurements against #43 used 20 samples per revision, alternating runs of 100 arrays of 10,000 Int64 values. Median encoding fell from 80.7 to 26.2 ns per integer (67% less time). Decoding measured 94.7 and 93.8 ns respectively. Run `BENCHMARK=1 swift test -c release -Xswiftc -enable-testing --filter Benchmarks.integerArray` for the repository's best-of-five benchmark.

Both full debug runs passed on SQLite 3.45.3 and 3.51.3 with 15 known issues. All 39 focused strict debug tests and 41 focused release tests including two benchmarks passed.

### Predicate equality · [#45](https://github.com/JonathanStorey/swift-sql/pull/45)

SQL-004, SQL-005 and SQL-006 pass without known-issue wrappers. **12 known assertions remain.**

* Field-to-field Decimal equality and inequality now use the same `decimal_compare` function as ordering. It reads numeric text before SQLite can round the values to REAL. Optional comparisons still distinguish one absent value from two absent values.
* Equality between nonoptional computed or stored operands uses SQL `=` so two failed unwraps cannot select a row. Explicit optional equality retains null-safe semantics. Existing restrictions on forced unwraps under negation and other unsafe positions remain in place.
* Arrays of strings, including nested arrays, use a deterministic comparison function. Identical rendered bytes match immediately. Unequal unescaped ASCII arrays need no further decoding. The remaining cases decode JSON escapes and compare strings using Swift equality. Other container types retain their existing semantics.

[Parity tests](../Tests/SQLTests/PredicateParityTests.swift) compare selected IDs against Swift evaluation over 128 deterministic samples covering adjacent large decimals, missing operands, ordering, negation, escaped text, Unicode normalization and array order. [Plan checks](../Tests/SQLTests/ListFetchTests.swift) verify a scan for text-array equality alone and an index search with an additional indexed title condition. A scalar index cannot directly answer a structural array comparison.

On Linux, three isolated release runs of `BENCHMARK=1 swift test -c release -Xswiftc -enable-testing --filter textArraySearch` measured a median of 11.0 ms per scan and 1.28 ms with the selective indexed title term. Each run timed ten fetches from 10,000 records after warmup. Both predicates selected 100 records in this fixture. These are different query shapes, so the benefit depends on having a selective condition that is valid for the application.

Full debug suites passed on SQLite 3.45.3 and 3.51.3. Strict release verification passed 27 tests including the benchmark.

### Readable fetch limits and context lifetime · [#46](https://github.com/JonathanStorey/swift-sql/pull/46)

* **API-003** — A list limit counts successfully decoded values. `fetchCount` still counts matching SQL rows, including unreadable ones. Unsorted lists stream one cursor. Sorted pages keep SQLite’s bounded sort. If a full candidate page contains unreadable rows, the query runs once more without a limit in the same snapshot, skipping the previously decoded prefix by position. The ID breaks ties. This can require a second sort on unindexed data.
* **API-004** — A successful `close()` invalidates every context. Subsequent throwing operations report `DatabaseError.closed`. Nonthrowing mutations require an open database. Reads already underway may finish. Attached readers live until their contexts are released. Keep the database alive while using its unowned main context.

[Reading tests](../Tests/SQLTests/ReadingTests.swift) cover tied sort keys, drafts, deletions, unreadable rows, counts and closure with pending edits. Both regressions now run without expected-failure wrappers. Full debug runs on SQLite 3.45.3 and 3.51.3 passed 338 tests with 10 known issues each. All 29 focused tests passed in strict mode.

### Record identity · [#47](https://github.com/JonathanStorey/swift-sql/pull/47)

SQL-003 now checks the decoded model’s ID against the stored key. Registered downloads and later registration of unknown types preserve mismatched documents in `theirs` with `schemaMismatch`. Local saves over a mismatched download throw and retain the draft. A corrected download can clear the failure. Merge inputs are checked before combining fields, at the cost of additional decoding during conflicts.

Lists read the key alongside each document and skip mismatches without consuming the page limit. SQL counts still include matching unreadable rows. Models without Identifiable have no ID to compare.

[Regression tests](../Tests/SQLTests/ReviewRegressions.swift) cover registration timing, recovery, local edits, computed IDs and custom coding keys. Both SQLite 3.45.3 and 3.51.3 passed the 341-test debug suite with 10 known issues. All 35 focused tests passed in strict mode.

### Randomized sync coverage · [#48](https://github.com/JonathanStorey/swift-sql/pull/48)

[Convergence scenarios](../Tests/SQLTests/Scenarios/ConvergenceScenarios.swift) now draw uniformly from 11 named operations. Each suite verifies all operations ran across its ten seeds before settlement. Together they attempt 3,000 random steps.

Three additional seeds run 90 steps each with separate writers for title, body and likes. The test derives expected values from commands, checks the server and syncing device after each sync, then checks every device after final pulls. This catches agreement on a wrong result. Competing changes to the same field and lost acknowledgements remain separate provider regressions.

All three convergence tests passed in strict mode. Full debug runs on SQLite 3.45.3 and 3.51.3 passed 342 tests with 10 known issues each.

### File-backed backlog benchmarks · [#49](https://github.com/JonathanStorey/swift-sql/pull/49)

Run the [benchmark](../Tests/SQLTests/BacklogBenchmarks.swift) alone with `BENCHMARK=1 swift test -c release -Xswiftc -enable-testing --filter backlogIndexes`. Each case creates a fresh 20,000-note WAL database with 256-byte bodies. The split variant replaces the modified-time index with the two partial indexes described below. Both use the same package queries.

Each cell compares current → split. Results are medians of three Linux release runs on SQLite 3.45.3. Each run drops three warmups and measures 31 samples. Page, count and save report p95 in milliseconds. Upload throughput is the batch size divided by median retrieval time, in thousands of records per second.

| Local edits | Blocked | Page | Count | Upload k/s | Save | DB KiB | WAL KiB |
|---:|---:|---:|---:|---:|---:|---:|---:|
| 200 | 0 | 0.37 → 0.18 | 4.93 → 2.84 | 1739 → 1570 | 0.69 → 0.60 | 7084 → 7088 | 1372 → 1372 |
| 200 | 100 | 0.24 → 0.21 | 2.82 → 2.81 | 1398 → 1264 | 0.46 → 0.60 | 7084 → 7088 | 1372 → 1372 |
| 10000 | 0 | 2.65 → 0.29 | 5.64 → 3.65 | 1396 → 1397 | 0.61 → 0.50 | 10468 → 10472 | 1746 → 1746 |
| 10000 | 5000 | 2.50 → 0.41 | 5.75 → 3.93 | 298 → 1243 | 0.84 → 0.63 | 10468 → 10416 | 1746 → 1746 |
| 20000 | 0 | 5.51 → 0.27 | 9.31 → 4.30 | 1128 → 1280 | 0.55 → 0.47 | 13924 → 13928 | 1372 → 1372 |
| 20000 | 10000 | 4.25 → 0.49 | 7.89 → 4.57 | 194 → 1427 | 0.57 → 0.56 | 13924 → 13816 | 1372 → 1372 |

Separate readers fetch a 50-note page sorted by ID and count after each unrelated commit. Both must rediscover that no merges are waiting. Blocked edits come first by modification time. The benchmark checks all visible IDs, page order, count and the oldest 400 eligible uploads or fewer. Database size is checkpointed before automatic sort indexing. WAL size covers 31 saves of 50 already eligible notes with automatic checkpointing disabled. Save timing excludes staging. SQLite 3.51.3 also passed all 12 cases.

**Recommendation.** Try split indexes on container tables in a separate implementation PR. At 20,000 edits with half blocked, page p95 fell from 4.25 to 0.49 ms and upload retrieval improved 7.4×. WAL sizes matched. Small queues showed lower upload throughput and one save regression from 0.46 to 0.60 ms. The baseline always ran first. Repeat on target devices and check actual merges, scattered failures and changes in index membership before generalizing to other workloads.

### Container sync indexes · [#50](https://github.com/JonathanStorey/swift-sql/pull/50)

New container tables index eligible uploads by modification time (`ready`) and unresolved merges by ID (`waiting`). Failures belong to neither index. Drafts retain only their primary key. SQLite updates membership on each write. The [plan test](../Tests/SQLTests/ListFetchTests.swift) checks both attached queries, upload ordering without a temporary sort, and draft isolation. The benchmark now recreates the original index only for comparison.

### Atomic download page experiment · [#51](https://github.com/JonathanStorey/swift-sql/pull/51)

[AtomicPageBenchmarks](../Tests/SQLTests/AtomicPageBenchmarks.swift) models 2,500 first downloads of unregistered notes into a fresh WAL file. The eager case reads all drafts before taking the writer, as save does today. The alternatives read a single draft cursor in chunks while holding the writer. All variants use the package's row lookup and persistence methods inside one transaction. An injected failure after writing the first chunk checks rollback and successful retry, including a partial final chunk.

Each cell is the median of three isolated Linux release processes on SQLite 3.45.3. Staged and peak are process high-water RSS before and after copying, including Swift, SQLite and the in-memory drafts. Writer time measures the uncontended transaction call including commit. Total copy time also includes reading drafts. Neither time includes staging input, advancing a token, clearing drafts or typed reconciliation.

| Body KiB | Rows per chunk | Staged MiB | Peak MiB | Writer ms | Total ms |
|---:|---:|---:|---:|---:|---:|
| 1 | Eager | 31.8 | 36.8 | 10.4 | 13.6 |
| 1 | 100 | 31.5 | 33.7 | 11.3 | 11.3 |
| 1 | 500 | 31.4 | 33.9 | 11.9 | 11.9 |
| 1 | 2000 | 31.7 | 36.1 | 13.3 | 13.3 |
| 100 | Eager | 291.9 | 538.9 | 577.5 | 875.1 |
| 100 | 100 | 291.6 | 303.8 | 1331.9 | 1331.9 |
| 100 | 500 | 291.8 | 343.2 | 727.9 | 727.9 |
| 100 | 2000 | 291.8 | 489.9 | 744.6 | 744.6 |

For 100 KiB bodies, chunks of 500 reduced peak RSS by 36% while increasing median writer time by 26%. File timing varied substantially (592–1,490 ms for that case). The staged drafts alone already consumed about 292 MiB of process RSS. Keep production behavior unchanged pending trials with a byte budget, competing writers and representative devices. This experiment measures a single atomic page and cannot establish a universal row limit.

To reproduce, build with `swift test -c release -Xswiftc -enable-testing --filter atomicPageRetry`. Run `PAGE_KIB=100 PAGE_BATCH=500 swift test -c release --skip-build --filter atomicPageMemory` separately for each combination. Use 0 for eager loading.

### Draft storage and direct streaming · [#52](https://github.com/JonathanStorey/swift-sql/pull/52)

**Keep the shared draft table.** Local edits use the schema stamp, checkout base, current value, modification time and failure state. The same context can stage downloads in `theirs` and receipts with `tag`. [DraftStorageBenchmarks](../Tests/SQLTests/DraftStorageBenchmarks.swift) compared the actual table with a local-only version omitting those two nullable columns. Both stored identical ID, checkout and edited data. The narrower table saved zero allocated SQLite pages in these fixtures on SQLite 3.45.3 and 3.51.3. This measures the draft database via page count times page size, excluding the rest of the context's memory. Other payload sizes may cross page boundaries.

| Body bytes | 0 drafts | 1 draft | 50 drafts | 5,000 drafts |
|---:|---:|---:|---:|---:|
| 32 | 0 KiB | 12 KiB | 24 KiB | 1,004 KiB |
| 1,024 | 0 KiB | 12 KiB | 212 KiB | 20,136 KiB |

Run `BENCHMARK=1 swift test --filter draftStorage`. For the [atomic page experiment](../Tests/SQLTests/AtomicPageBenchmarks.swift), use the #51 commands with `PAGE_BATCH=1` to persist each decoded row before stepping the cursor again. Each row still copies its BLOBs. The page remains one transaction. The retry test interrupts after the first streamed row, checks that nothing committed, then retries from the same drafts.

The following medians compare three fresh Linux release processes per configuration on SQLite 3.45.3. Each variant ran first once. See #51 for measurement definitions.

| Body KiB | Rows per chunk | Staged MiB | Peak MiB | Writer ms | Total ms |
|---:|---:|---:|---:|---:|---:|
| 1 | Eager | 31.7 | 36.6 | 14.0 | 17.0 |
| 1 | 1 | 31.3 | 33.3 | 12.2 | 12.2 |
| 1 | 500 | 31.7 | 34.3 | 12.5 | 12.5 |
| 100 | Eager | 292.2 | 539.2 | 768.9 | 872.6 |
| 100 | 1 | 291.7 | 294.1 | 611.9 | 611.9 |
| 100 | 500 | 291.5 | 342.8 | 775.6 | 775.6 |

Streaming reduced peak RSS by 45% for 100 KiB bodies, leaving only 2.4 MiB above the staged high-water mark. Its writer times ranged from 573 to 795 ms versus 680 to 1,499 ms for eager loading. These overlap, so the timing advantage needs more evidence. Prioritize a streaming save prototype with mixed edits and downloads, token rollback, multiple tables and competing writers. Keep the current save path until those checks pass.

### Streaming saves · [#53](https://github.com/JonathanStorey/swift-sql/pull/53)

Save chooses each table’s schema before reading its drafts, then processes one row at a time inside the same transaction as the tokens. The cursor resets before failure handling. Cleanup removes only tokens whose values still match the committed snapshot, preserving later changes (SYNC-008). The writer now covers cursor reads. Drafts remain in memory until commit.

[Streaming save tests](../Tests/SQLTests/StreamingSaveTests.swift) force a token write failure after mixed local and remote changes across two tables, retry the original drafts, and check four concurrent contexts. Debug suites on SQLite 3.45.3 and 3.51.3 passed 349 tests with nine known issues. All 71 focused strict tests passed.

In separate Linux debug processes with 2,500 records of 100 KiB each, peak RSS reached 542.6 MiB in the eager model and 297.9 MiB in the actual streaming save (295.2 MiB already staged). Set `PAGE_SAVE=1 PAGE_BATCH=0 PAGE_KIB=100` for the actual save in atomicPageMemory. The full save took 1.94 s versus 1.09 s for the eager model. The model omits cleanup and other save work, so this single comparison cannot establish a latency change.

### Statement cache pressure · [#54](https://github.com/JonathanStorey/swift-sql/pull/54)

Run [CachePressureTests](../Tests/SQLTests/CachePressureTests.swift) with `BENCHMARK=1 swift test -c release -Xswiftc -enable-testing --filter statementPressure`. Each case runs 10,000 count queries on the same five items in a fresh database, cycling through the indicated number of dictionary keys. The key is part of the SQL path. Changing a bound scalar value reuses a statement, as a separate indexed rank test verifies.

The test-only policy checks the cache every 64 completed queries and clears it when the count exceeds the threshold. This permits overshoot. It runs only on an isolated context after the operation has released all statements. SQLite's busy flag alone cannot establish that a caller has released a prepared pointer.

Medians of three Linux release runs on SQLite 3.45.3 follow. Peak KiB uses SQLITE_DBSTATUS_STMT_USED on the drafts connection before clearing and at completion. It excludes Swift keys and other connections. Statement counts include each cached statement once per lifetime, including helper queries and recompilations following eviction. They exclude SQLite internal reprepares. Time includes query translation, execution, periodic checks and eviction, excluding final teardown.

| Keys | Clear threshold | Peak KiB | Statements created | Total ms |
|---:|---:|---:|---:|---:|
| 1 | Unlimited | 26 | 5 | 136.2 |
| 1 | 128 | 26 | 5 | 137.9 |
| 1 | 512 | 26 | 5 | 144.3 |
| 16 | Unlimited | 76 | 20 | 153.8 |
| 16 | 128 | 76 | 20 | 141.2 |
| 16 | 512 | 76 | 20 | 144.4 |
| 256 | Unlimited | 638 | 260 | 147.2 |
| 256 | 128 | 338 | 10,238 | 243.9 |
| 256 | 512 | 638 | 260 | 149.3 |
| 10000 | Unlimited | 23,476 | 10,004 | 371.5 |
| 10000 | 128 | 338 | 10,238 | 250.5 |
| 10000 | 512 | 1,238 | 10,061 | 255.1 |

All cases returned the expected aggregate and recorded 40,000 full-scan steps. The dictionary comparisons made zero automatic-index requests. This isolates statement growth and leaves index-request pressure for separate study. The 128 threshold repeatedly discarded active queries in the 256-key cycle. The 512 threshold preserved their reuse and cut measured statement memory by about 95% for unique keys.

**Recommendation.** Trial a separate cache for generated list and count statements, with an initial budget near 1 MiB and 512 entries per context. Evict only after callers reset and release statements. Keep frequently reused queries and measure mixed hot and one-off queries before choosing defaults. The experiment does not cover large tables, sorted pages or contention.

### Bounded list and count statements · [#55](https://github.com/JonathanStorey/swift-sql/pull/55)

Each context retains up to 512 idle generated queries, subject to a combined 1 MiB budget for SQLite’s reported statement memory and UTF-8 key bytes. This excludes Swift object and dictionary overhead, active queries, fixed statements and automatic-index request tracking. The [cache](../Sources/SQL/Database.ListCache.swift) evicts the least recently used idle query first. It charges the current cost after reset and binding cleanup because SQLite can recompile during execution. Oversized queries run once and are finalized without displacing the cache.

[Tests](../Tests/SQLTests/CachePressureTests.swift) cover repeated use during one-off traffic, mixed list and count queries, oversized SQL, fixed statements and closure. Both SQLite versions passed the full 355-test debug suite with nine known issues. The #54 benchmark command now exercises the production cache. Use the #54 revision to reproduce the historical clearing experiment.

Linux release medians over three SQLite 3.45.3 runs of 10,000 fetches per case. The production benchmark samples SQLite memory every 64 calls. The historical unlimited baseline sampled at the end, so timings include different instrumentation costs.

| Keys | Retained queries | SQLite statement KiB | Total ms | #54 unlimited ms |
|---:|---:|---:|---:|---:|
| 1 | 1 | 26 | 149.9 | 136.2 |
| 16 | 16 | 76 | 173.4 | 153.8 |
| 256 | 256 | 638 | 190.5 | 147.2 |
| 10,000 | 397 | 971 | 273.2 | 371.5 |

The unique-key case used about 96% less SQLite statement memory. Repeated queries took longer even though all 256 shapes fit. Profile lookup and eviction bookkeeping separately from sampling before tuning. SQL keys hash the whole Swift string and compare exact UTF-8 bytes to avoid confusing distinct SQLite paths.

### Cache lookup and index history · [#56](https://github.com/JonathanStorey/swift-sql/pull/56)

[Generated queries](../Sources/SQL/Database.ListCache.swift) keep their dictionary slot during execution. A checked-out query leaves the eviction list, and another request for the same SQL cannot reuse its active pointer. On return the query moves to the newest position. The existing 512-entry and 1 MiB idle budgets still apply.

[Index requests](../Sources/SQL/Database.Indexes.swift) use two generations of up to 256 names and 128 KiB of UTF-8 names each per database. These budgets exclude dictionary overhead. A recurring shape moves to the newer generation. A forgotten shape needs two requests again. When any history is lost, full tables retain all six automatic indexes for the rest of that database instance. This avoids dropping an index whose earlier use can no longer be determined. A database with many one-off queries can consequently miss a useful replacement until reopening.

[Tests](../Tests/SQLTests/CachePressureTests.swift) cover 10,000 generated index requests, the byte limit, late completion of forgotten requests, and nested use of identical SQL. Both SQLite versions passed 358 debug tests with nine known issues.

The comparison uses the #55 sources and this revision with the same timing loop. The benchmark samples memory only after timing, runs 10,000 counts on five items per case and alternates binary order over six pairs of Linux release runs on SQLite 3.45.3. Values are median elapsed milliseconds. Run `BENCHMARK=1 swift test -c release -Xswiftc -enable-testing --filter statementPressure` with this revision’s timing loop on each version.

| Keys | #55 | #56 |
|---:|---:|---:|
| 1 | 142.23 | 146.17 |
| 16 | 159.32 | 154.46 |
| 256 | 167.23 | 163.61 |
| 10,000 | 268.05 | 268.25 |

Timing ranges overlapped for every workload. There is no consistent speedup. SQLite statement bytes matched in every pair, including 994,176 bytes for 397 retained statements in the unique-key run. The dictionary workload creates no automatic-index requests, so the history pressure test exercises the index request method separately.

### Post-commit draft cleanup · [#57](https://github.com/JonathanStorey/swift-sql/pull/57)

A trigger aborting the draft DELETE reproduced a false save failure in memory and on disk. The container had committed a merged count of three and a page token. The context still showed the earlier draft. Retrying applied the increment again and replaced a newer token.

After commit, failed cleanup now retires the entire private connection under the draft lock and attempts to create a fresh one. The normal path reuses the existing store. If replacement also fails, the committed result stands and the caller needs a new context. A failure before commit still preserves drafts for retry. Explicit rollback uses the same discard path.

[Regression tests](../Tests/SQLTests/StreamingSaveTests.swift) exercise file reopening, retry after a peer advances the token, subsequent edits and a read-only draft store during rollback. Debug suites on SQLite 3.45.3 and 3.51.3 passed 360 tests with nine known issues. All 53 focused strict tests passed.

### Interrupted reconciliation reads · [#58](https://github.com/JonathanStorey/swift-sql/pull/58)

Denying COMMIT left the draft connection inside a transaction. The next fetch failed on BEGIN. An aborted temporary insert left an old revision marker, although that case retried successfully. No incorrect returned rows were observed.

On a failed snapshot, discard the revision and overlay markers for all tables. If SQLite still has an active transaction, attempt rollback and preserve the original error. A retry rebuilds derived rows from the container. User drafts stay outside the snapshot’s writes. Successful reads retain the normal cache.

[Recovery tests](../Tests/SQLTests/SnapshotRecoveryTests.swift) inject a trigger abort, an SQLite interrupt during the second overlay insert and a denied COMMIT. They check autocommit, filtered counts, merged values, draft preservation and a subsequent save. SQLite 3.45.3 and 3.51.3 passed 361 debug tests with nine known issues. All 58 focused strict tests passed.

### Automatic index recovery · [#59](https://github.com/JonathanStorey/swift-sql/pull/59)

A failed schema inspection or DDL attempt used to mark the request settled. At capacity, a failed CREATE could also leave the table with five automatic indexes because DROP had already committed. Fetches now retry failed work on the next matching request. A replacement runs DROP and CREATE in one transaction. A full table with no eligible replacement still skips the build.

[Failure injection](../Tests/SQLTests/IndexRecoveryTests.swift) covers denied schema reads, initial creation, replacement creation, deletion and a rejected commit. Each case checks the fetch result, previous index names, transaction state and eventual creation. Both SQLite versions passed 362 debug tests with nine known issues. All 19 focused strict tests passed. Persistent failures can incur repeated work on matching fetches.

### Automatic indexes under writer contention · [#60](https://github.com/JonathanStorey/swift-sql/pull/60)

Another database instance can hold the WAL writer lock while this instance’s mutex is free. Before the fix, both initial creation and replacement delayed the second fetch by 5.01 seconds. Automatic index work now disables SQLite busy waiting under the writer mutex and restores the normal save timeout on exit. The next matching fetch retries. Building an index on an uncontended file is still synchronous.

[File-backed regression cases](../Tests/SQLTests/IndexRecoveryTests.swift) hold a second writer inside an uncommitted deletion. They require the fetch to see the previously committed ID, skip the blocked build, preserve the save timeout, and build the index after the deletion commits. The five #59 fault cases also now require a nonempty match. [Same-instance contention](../Tests/SQLTests/ListFetchTests.swift) remains covered separately.

Both SQLite versions passed 363 debug tests with nine known issues. All 29 focused strict tests passed. Three isolated runs of the two new cases took 18–24 ms per run including setup.

### When to build automatic indexes · [#61](https://github.com/JonathanStorey/swift-sql/pull/61)

[Timing tests](../Tests/SQLTests/IndexLatencyTests.swift) exercise fresh WAL files with SQLite-generated JSONB notes and 256-byte bodies. The page returns the first 50 IDs sorted by title, with insertion order reversed relative to title. The count selects 1% using numeric equality. Both schedules start with an unindexed fetch. The current second request builds the index before returning. The deferred experiment clears only request history before the second fetch and replays the same index request after the result. No background scheduler is involved. This isolates response latency and the additional scan without claiming concurrent writer performance.

Run `BENCHMARK=1 swift test -c release -Xswiftc -enable-testing --filter indexBuildLatency`. Each row reports Linux release medians in milliseconds over four fresh files per schedule, alternating order. First and warm measurements pool both schedules. Warm is the median of five subsequent queries per file. Deferred total is the median of each scan plus its separate build. The normal test suite verifies results and index presence without timing thresholds.

| Rows | Query | First | Inline second | Deferred second | Separate build | Deferred total | Warm |
|---:|---|---:|---:|---:|---:|---:|---:|
| 1,000 | page | 1.452 | 1.238 | 1.222 | 0.896 | 2.119 | 0.105 |
| 1,000 | count | 0.353 | 1.023 | 0.207 | 0.886 | 1.093 | 0.021 |
| 10,000 | page | 12.367 | 5.633 | 12.068 | 5.298 | 17.366 | 0.108 |
| 10,000 | count | 2.596 | 3.895 | 2.511 | 3.786 | 6.297 | 0.044 |
| 100,000 | page | 125.878 | 56.085 | 127.149 | 61.914 | 187.966 | 0.110 |
| 100,000 | count | 24.946 | 39.578 | 25.665 | 38.558 | 64.725 | 1.117 |

The table uses SQLite 3.45.3. SQLite 3.51.3 reproduced the direction at 100,000 rows. Inline versus deferred response took 54.6 versus 118.4 ms for the page and 40.0 versus 26.6 ms for the count. All 96 file trials passed. Both debug suites passed 365 tests with nine known issues.

**Keep the current scheduling policy for now.** In this reverse-ordered fixture a second sort costs more than building the index on large tables. A count can return sooner by scanning again, but immediately building afterward adds work. For a latency-sensitive count, test waiting for a third request before committing to the build. Compare random and already sorted inputs, and measure foreground save delays during background builds before adopting a scheduler.

### Reproduced failures

| ID | Observation | Test | Status | Resolution PR |
|---|---|---|---|---|
| CTX-001 | Counting changes how a held edit saves | `countingDoesNotChangeWhatAHeldEditSaves` | Fixed | [#39](https://github.com/JonathanStorey/swift-sql/pull/39) |
| CTX-002 | Unchanged draft restores a deleted row | `untouchedDraftDoesNotRestoreDeletedRow` | Fixed | [#39](https://github.com/JonathanStorey/swift-sql/pull/39) |
| JSON-001 | Integral decimal token loses precision | `wideIntegralFloatingTokenIsExact` | Fixed | [#44](https://github.com/JonathanStorey/swift-sql/pull/44) |
| JSON-002 | Interleaved container writes produce invalid JSONB | `outOfOrderContainerThrows` | Fixed | [#44](https://github.com/JonathanStorey/swift-sql/pull/44) |
| MERGE-001 | Reordered keys create a spurious upload | `reorderedServerFieldsDoNotInventLocalChanges` | Fixed | [#42](https://github.com/JonathanStorey/swift-sql/pull/42) |
| MERGE-002 | A new unknown field disappears on the second save | `newUnknownFieldSurvivesTwoLocalSaves` | Fixed | [#42](https://github.com/JonathanStorey/swift-sql/pull/42) |
| REG-001 | Rollback forgets prior registrations | `registrationSurvivesUnrelatedSaveFailure` | Fixed | [#40](https://github.com/JonathanStorey/swift-sql/pull/40) |
| REG-002 | Another writer can strand a pending merge | `anotherConnectionCannotStrandAMerge` | Fixed | [#40](https://github.com/JonathanStorey/swift-sql/pull/40) |
| SQL-001 | Adjacent unsigned IDs collide | `adjacentUnsignedIDsRemainDistinct` | Fixed | [#38](https://github.com/JonathanStorey/swift-sql/pull/38) |
| SQL-002 | Embedded zero truncates a key | `embeddedZeroDoesNotChangeID` | Fixed | [#38](https://github.com/JonathanStorey/swift-sql/pull/38) |
| SQL-003 | Envelope and document IDs disagree | `remoteEnvelopeAndDecodedIDAgree` | Fixed | [#47](https://github.com/JonathanStorey/swift-sql/pull/47), [#38](https://github.com/JonathanStorey/swift-sql/pull/38) |
| SQL-004 | Decimal field equality rounds distinct numbers | `decimalColumnsCompareExactly` | Fixed | [#45](https://github.com/JonathanStorey/swift-sql/pull/45) |
| SQL-005 | Two failed unwraps compare equal | `twoMissingUnwrapsDoNotCompareEqual` | Fixed | [#45](https://github.com/JonathanStorey/swift-sql/pull/45) |
| SQL-006 | Array equality ignores Swift string equivalence | `arrayEqualityUsesSwiftStringSemantics` | Fixed | [#45](https://github.com/JonathanStorey/swift-sql/pull/45) |
| SYNC-001 | Equal independent increments collapse | `equalLikesOnTwoDevicesBothCount` | Fixed | [#65](https://github.com/JonathanStorey/swift-sql/pull/65) |
| SYNC-002 | A lost acknowledgement duplicates an increment | `aLikeAfterALostAnswerCountsOnce` | Fixed | [#65](https://github.com/JonathanStorey/swift-sql/pull/65) |
| SYNC-003 | Deletion during the first upload is lost | `aDeletionDuringTheFirstUploadStaysDeleted` | Fixed | [#64](https://github.com/JonathanStorey/swift-sql/pull/64) |
| SYNC-004 | Reverting during upload loses the undo | `anUndoDuringAnUploadIsSentNext` | Fixed | [#64](https://github.com/JonathanStorey/swift-sql/pull/64) |
| SYNC-005 | A delayed receipt reverses a newer pull | `aLateAnswerDoesNotUndoANewerPull` | Fixed | [#64](https://github.com/JonathanStorey/swift-sql/pull/64) |
| SYNC-006 | A refusal blocks a corrected revision | `aRefusalOfAnOldEditDoesNotBlockTheCorrectedOne` | Fixed | [#64](https://github.com/JonathanStorey/swift-sql/pull/64) |
| SYNC-007 | Counting converts a download to a confirmation | `inboxReadCannotTurnDownloadIntoConfirmation` | Fixed | [#39](https://github.com/JonathanStorey/swift-sql/pull/39) |
| SYNC-008 | A commit erases a concurrently staged cursor | `saveCannotEraseATokenStagedDuringCommit` | Fixed | [#53](https://github.com/JonathanStorey/swift-sql/pull/53) |
| SYNC-009 | Reversed confirmations restore an older version | `answersArrivingInReverseKeepTheLastAcceptedVersion` | Fixed | [#64](https://github.com/JonathanStorey/swift-sql/pull/64), [#65](https://github.com/JonathanStorey/swift-sql/pull/65) |
| SYNC-010 | A lost reply and another increment across restart produce 3 | `aLikeAfterALostAnswerAndARelaunchCountsOnce` | Fixed | [#65](https://github.com/JonathanStorey/swift-sql/pull/65) |

### Public API decisions

These cases separate agreed behavior from proposals.

| ID | Observation | Test | Status | Resolution PR |
|---|---|---|---|---|
| API-001 | First insert checks out the latest commit | `firstInsertChecksOutTheLatestCommit` | First write chosen | [#39](https://github.com/JonathanStorey/swift-sql/pull/39) |
| API-002 | An edit drops unknown nested properties | `editingNamePreservesUnknownNestedField` | Fixed | [#42](https://github.com/JonathanStorey/swift-sql/pull/42) |
| API-003 | Invalid rows can consume a full page | `invalidFirstRowDoesNotStarveReadablePage` | Fixed | [#46](https://github.com/JonathanStorey/swift-sql/pull/46) |
| API-004 | Context reads survive writer closure | `existingContextRejectsReadsAfterDatabaseClose` | Fixed | [#46](https://github.com/JonathanStorey/swift-sql/pull/46) |

### Follow-up work

| ID | Work item | Status | Resolution PR |
|---|---|---|---|
| TEST-001 | Make random full sync reachable and check preservation of intent | Fixed | [#48](https://github.com/JonathanStorey/swift-sql/pull/48) |
| PERF-001 | Compare separate merge and upload indexes on real file workloads | File trial complete | [#49](https://github.com/JonathanStorey/swift-sql/pull/49) |
| PERF-002 | Measure writer lock duration and peak memory with bounded batches | Atomic page trial complete | [#51](https://github.com/JonathanStorey/swift-sql/pull/51) |
| PERF-003 | Evaluate smaller draft tables and avoid unnecessary indexes | Draft sync index removed, shared layout retained | [#52](https://github.com/JonathanStorey/swift-sql/pull/52), [#50](https://github.com/JonathanStorey/swift-sql/pull/50) |
| PERF-004 | Bound statement caches and measure query and index pressure | Statement and index request caches bounded | [#56](https://github.com/JonathanStorey/swift-sql/pull/56), [#55](https://github.com/JonathanStorey/swift-sql/pull/55), [#54](https://github.com/JonathanStorey/swift-sql/pull/54) |
| PERF-005 | Compare physical layouts for different key widths | Proposed | — |
| DESIGN-001 | Define stable type names and enforce row invariants | Proposed | — |
| DESIGN-002 | Isolate the sync adapter and expose actionable conflicts | Proposed | — |
| DESIGN-003 | Review collation rebuilds, index replacement and recovery after commit | Inspection needed | — |
| DESIGN-004 | Check decoder ownership and retained containers | Inspection needed | — |
| DESIGN-005 | Check recoverable setup errors, runtime capabilities and public client examples | Proposed | — |

## Baseline review

### Evidence and scope

The baseline covers the SQL target, C bridge, package and CI configuration, tests and relevant parts of the pinned `swift-versioning` dependency. Source links point to the reviewed revision so they remain useful after fixes.

| Run | Result |
|---|---|
| Existing debug suite, each SQLite runtime | 255 passed and 11 opt-in benchmarks skipped. Swift Testing reports 266 including skips. |
| Existing release runs on 3.45.3 | All 11 benchmarks passed twice and all 54 scenario tests passed with benchmarking enabled. A separate run isolated `listPerson`. |
| Additional targeted cases, each SQLite runtime | The same 26 of 29 cases failed and the three controls passed. Some cases test a proposed policy or different symptoms of the same defect. |
| Random convergence with the draw changed to `0..<11` in a scratch copy | Both tests passed across their existing 20 seeds. Their final-state assertions still miss lost or duplicated operations. |

The original review used 3.45.3 headers and switched the runtime library to 3.51.3 for the second debug run, exercising `jsonb_each`. Darwin-specific comparators, Apple hardware, power loss and a live server were outside the scope of the review.

## 1. Row identity and table design

### Distinct IDs can target the same row

**Reproduced through the public API · SQL-001 and SQL-002.** Inserting `UInt64.max - 1` and `UInt64.max` left a count of one. Fetching the smaller ID returned the larger document. Saving a note whose ID was `"a\0b"` made lookup by that ID return nil. Lookup by `"a"` returned the full note.

The SQL table uses `ANY PRIMARY KEY` in a `STRICT` table. That preserves a bound value's storage class, but the conversion to `Double` has already rounded adjacent numbers that exceed `Int64`. For strings the bind supplies a length, then `rowID` uses a null-terminated C string when enumerating drafts for save. The key changes between draft and durable storage. See [Database.Rows L131–141](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Rows.swift#L131-L141), [Database.Rows L385–428](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Rows.swift#L385-L428) and [Database.Rows L444–458](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Rows.swift#L444-L458).

* Continue using SQLite INTEGER for signed 64-bit IDs and the UUID fast path where the mapping is reversible. Use a tagged, lossless representation for other numeric and composite IDs, or reject unsupported IDs before mutating a draft. Encode composite objects deterministically, including key order. Define whether equivalent Unicode spellings represent the same ID.
* Use explicit UTF-8 lengths on both read and write. Apply the same rule to zones, which currently bind with `-1` in [Database.Save L158–160](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Save.swift#L158-L160) and [Database.Listing L339–346](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Listing.swift#L339-L346).
* Pre-production scope. Older on-disk formats require no compatibility or migration code.
* **Also reproduced · SQL-003.** A download addressed to `n1` with body ID `other` returned a typed note identified as `other` from a lookup for `n1`. Verify envelope identity at ingestion when the type is known, otherwise at registration. Quarantine mismatches and keep the original payload for diagnosis. A type-specific ID extractor handles computed IDs and custom coding keys. See [Database.Context L427–430](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Context.swift#L427-L430) and [Database.Row.Merging L197–220](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Row.Merging.swift#L197-L220).

### Keep the three documents and narrow their meaning

The compact, per-type table is a reasonable starting point. Most synchronized rows need one document. An edited row needs the acknowledged version until the server accepts the edit. A diverged row sometimes needs a third version. The current `Row` serves durable storage, app drafts, downloads, receipts and refusals. The meaning of almost every nullable column changes across those roles. See [Database.Row L5–60](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Row.swift#L5-L60) and [Database.Save L57–130](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Save.swift#L57-L130).

| Durable field | Meaning to enforce |
|---|---|
| `theirs` and `tag` | Latest accepted server representation and its opaque version. Represent a known server deletion separately from no server history. |
| `ours` | Current local intent, including deletion. Clear only when that intent is accounted for. |
| `base` | Ancestor shared by the two diverged versions. Preserve across subsequent downloads until resolution. Give an absent ancestor an explicit representation. |
| `schema` | Proof that the final visible bytes are fully understood by the given codec. Track partial readability separately. |
| `failure` | A reason, the side and revision it belongs to, and a resolution path. Preserve unknown future codes. |
| `modified` and revision | Time for display or scheduling. Use a monotonically increasing local revision to match work. Millisecond timestamps can tie or move backwards. |

Keep local drafts and incoming events distinct. The sync provider owns upload history. For the durable table, start with constraints such as `CHECK(base IS NULL OR ours IS NOT NULL)`, `CHECK(theirs IS NULL OR tag IS NOT NULL)` and a 16-byte check for a non-null schema. Reserve top-level JSON null explicitly or encode deletion outside the document. The current `x'00'` is also valid JSONB null. Draft tables do not need the pending-upload index.

**Other risks found by inspection.** Table names lose the module prefix and can change with refactoring. SQLite folds ASCII case in identifiers. Distinct Swift types can therefore share storage, while `schemas.values.first` picks a type by table name. Typed names also bypass the reserved-prefix validation used by downloads. A name starting with `_` is excluded from pending enumeration. Introduce a stable persisted type ID, explicit aliases for renames and a one-to-one registry that rejects ambiguous names. Keep internal SQL names independent of model names. See [Database.Rows L11–19](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Rows.swift#L11-L19), [Database.Rows L312–324](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Rows.swift#L312-L324), [Database.Rows L365–377](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Rows.swift#L365-L377) and [Database.Save L61–67](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Save.swift#L61-L67).

## 2. Contexts, merging and reconciliation

### Saving a draft depends on intervening reads

**Reproduced · CTX-001 and CTX-002.** The following pairs use two public contexts on one database.

| Sequence | Without an intervening count | With `editor.fetchCount` |
|---|---|---|
| Editor inserts the existing value unchanged. Peer removes the unsynced row. Editor saves. | Deleted row reappears. | Row stays deleted. |
| Editor drafts a title. Peer saves a new body. Editor changes the title again on the held struct, reinserts and saves. The count runs just before the second insert. | Peer's body survives. | Old body overwrites the peer's body. |

When the row is missing, [Database.Rows L275–294](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Rows.swift#L275-L294) treats the draft as fresh and drops its ancestor. A read instead synthesizes an empty row and runs the merge. Separately, [Database.Context L337–385](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Context.swift#L337-L385) mutates the draft's `base` and `ours` while fetching, even for a badge count. [Database.Context L390–405](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Context.swift#L390-L405) then replaces `ours` with a struct the caller still holds from an older version. The diff now misidentifies an old field as an intentional reversal.

An unchanged draft follows a deletion on save. A deliberate edit can restore the row. The same rule applies to a missing row and a stored tombstone.

**Decision · API-001.** A fetch carries no editing revision. The first write owns the checkout. See the context decision above.

### One incoming page needs one owner

**Reproduced · SYNC-007 and SYNC-008.** Staging a new title and token, counting notes on the inbox and then saving kept the old title and advanced the token. The count rebased an incoming draft and populated `ours`. A row with `ours` and a tag is interpreted as an upload confirmation. That combination can permanently skip a download. See [Database.Context L342–385](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Context.swift#L342-L385) and [Database.Save L80–99](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Save.swift#L80-L99).

A separate test paused the SQLite commit using a hook, staged token 2 from another thread, finished the save of token 1 and saved again. The persisted token was still 1. The snapshot and unconditional clearing use separate holds of the token lock while `insert(token:)` does not acquire the drafts lock. A `Sendable` context protects memory here but loses a logical update. See [Database.Save L43–51](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Save.swift#L43-L51), [Database.Save L174–176](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Save.swift#L174-L176) and [Database.Context L466–472](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Context.swift#L466-L472).

**Batch ownership decision.** The adapter developer defines a batch. The intended transaction API should commit its records and cursor together or roll back both. Keep the stage private to that batch. Sharing the current mutable inbox across independent producers can lose a token during cleanup even though the SQLite transaction is atomic.

### Bytes cannot tell whether an upload was acknowledged

**Reproduced using the repository's TestDevice and TestServer · SYNC-001 through SYNC-006.** These are controlled schedules with no network timing assumptions.

| Schedule | Observed result | Why it matters |
|---|---|---|
| Two devices independently go from 0 to 1 like and save before syncing. | Server ends at **1**. The +1 and +2 control correctly gives 3. | The equality shortcut treats an independent edit as an echo. |
| One device sends +1, loses the reply, then adds another +1 before pulling. | Server ends at **3**. | The merge counts the already accepted increment again. |
| Delete a new note while its first upload is awaiting confirmation. | The next sync restores it. | Removing the last local row discards the pending deletion. |
| Revert an edit to its original value during upload. | The sent edit wins. | `ours` cleared against the old server value before the reply arrived. |
| Pull a newer server version, then deliver an old confirmation. | Server has `later`, device stays at `sent` even after another sync. | The old confirmation rewrites `theirs` and `tag` behind an advanced cursor. |
| Correct the body before a refusal for the earlier body arrives. | The correction stays blocked. | The refusal is associated only with the record ID. |

The receipt path unconditionally advances server state on the stored row, and the download path treats matching bytes as an acknowledgement. Removing the equality shortcut alone would double-apply legitimate echoes. See [Database.Rows L289–294](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Rows.swift#L289-L294), [Database.Save L80–129](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Save.swift#L80-L129), [Database.Context L443–464](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Context.swift#L443-L464) and the fixture's additive rule in [TestServer L7–16](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Tests/SQLTests/Scenarios/TestServer.swift#L7-L16).

A future sync protocol could let the provider retain the exact submitted document or deletion with its record key, request identity and expected server tag. The provider can compare subsequent downloads with that history to identify its own writes. It should be able to recover the outcome after a restart or lost reply.

For example, if the adapter sends B and the user edits the record to C, a tag-only success for B can establish B as the acknowledged version while C stays pending. This requires a reply tied to that request and a server that stores B unchanged. If the server transforms B, obtain its canonical version. Treat tags as opaque. A delayed reply must never supersede a newer download, discard a later deletion or block a corrected revision.

For exact additive semantics, the server needs to return operation identity in the feed, support idempotent replay with a way to learn the result, or store mergeable per-device counters with stable identities. Without causal evidence, two equal independent increments and one lost acknowledgement can be indistinguishable. Define a conflict or a weaker guarantee for such backends. Serializing the sync loop reduces races but cannot resolve a lost acknowledgement across a crash.

### Field preservation must survive more than one save

**Original findings · MERGE-001, MERGE-002 and API-002. Resolved in #42.** While a title draft was open, the server added `color`. The first merge retained the key. Editing the title a second time removed `color` from the server. The carry-forward check sees only the old ancestor. When `carried` is false, the code stamps the merged bytes with the draft's schema after checking only decodability. Swift decodes successfully while ignoring the new key. The next save skips carry-forward. See [Database.Row.Merging L96–117](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Row.Merging.swift#L96-L117) and [Database.Row.Merging L149–168](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Row.Merging.swift#L149-L168).

Recheck the **result** of every nontrivial merge. Leave its schema unstamped whenever coverage is uncertain. Preserve changes as a patch of known fields applied to the original document, using the existing type rules for identified arrays and sets. Define removal semantics separately for missing optionals, explicit nulls and deleted array elements. For unsupported nested shapes, preserve the raw document and surface a conflict rather than dropping information. Editing a contact's name currently removes an unknown nested ZIP code, consistent with the documented top-level-only limitation. The count-based key coverage check also permits rereads to mask unknown keys. Track unique offsets per object during validation. See [JSONBDecoder L36–59](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/JSONBDecoder.swift#L36-L59) and [JSONBDecoder L506–520](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/JSONBDecoder.swift#L506-L520).

An unchanged document with reordered server keys also became pending just by reading and reinserting it. Byte equality is a useful fast path. On unequal bytes, compare the model's intended delta against its decoded origin, preserving unknown fields and allowing independent equal deltas to reach `Mergeable`. Do not sort every payload on every read to address this.

### Registration is not durable evidence of settlement

**Reproduced · REG-001 and REG-002.** A failed save clears every previously registered schema. A later download left an unrelated pending merge excluded from upload. In a file shared by two database instances, the unregistered writer staged a merge. The registered instance could show the merged note, but calling `register` again and syncing left the server unchanged. Its cached registration returned early. See [Database.Rows L68–80](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Rows.swift#L68-L80), [Database.Schemas L50–71](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Schemas.swift#L50-L71) and [Database.Listing L291–310](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Listing.swift#L291-L310).

Keep type metadata independent of work completion. On rollback discard only provisional registrations or restore the previous map. Track pending work durably per table and schema generation. Check it when another connection changes the file and drain eligible work before upload. A blocked record should have a visible reason. A valid, unstamped document with additional fields should not require a fresh full validation at every launch.

### Where each operation should run

| Location | Responsibility |
|---|---|
| Swift, pure transition function | Accept stored state and one explicit event. Compute next state, conflict and required effects. Reuse the existing versioning strategies. Keep local edit-versus-delete policy distinct from remote edit-versus-delete policy. |
| Context | Keep drafts isolated until save or rollback. Overlay drafts on committed rows consistently for point reads, lists and counts. |
| SQLite writer | Re-read the authoritative revision, apply the decision, persist the document, server tag, failures and cursor together. Only committed state becomes visible to other contexts. |
| Sync adapter | Network, bounded batches, retries, operation identity and server-specific version checks. No network operation should hold a database lock. |
| Background reconciliation | Process previously unknown types in bounded batches. Never send unresolved rows. Let a reader preview a pending merge without silently marking it resolved. |

Start with one transactional writer. If profiling shows that Swift decoding and merging hold it too long, compute from a snapshot outside the write lock and apply with an expected revision check. Recompute on mismatch. Keep SQL responsible for selection, joins, constraints and atomicity. Avoid reimplementing Swift custom merge rules in triggers.

## 3. SQL, predicates and JSONB

Keep the numbered bindings, explicit database qualifiers, `NOT EXISTS` checks before applying filters, and deterministic ID tie-breaker for sorted pages. The expression-index approach has a measurable benefit. The main correctness risk is promising exact Swift evaluation for more expressions than the translator can implement.

| Reproduction | Cause and recommended change |
|---|---|
| Two unequal `Decimal` fields, `100000000000000000001` and `100000000000000000002`, compared equal. SQL-004. | [PredicateSQL L246–272](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/PredicateSQL.swift#L246-L272) selects exact comparison only when a number is constant. Stored-versus-stored equality falls through to `->>` and rounding. Use original numeric tokens on both sides and explicit optional/null handling. Reject computed decimal operands if exact text cannot be obtained. |
| `$0.due! == $0.due!` selected all five items. Swift accepted three. SQL-005. | SQL `NULL IS NULL` succeeds when both evaluations should fail. Track evaluation failure separately from legitimate optional nil. Emit presence guards for mandatory equality or refuse that expression. See [PredicateSQL L251–272](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/PredicateSQL.swift#L251-L272) and [PredicateSQL L830–859](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/PredicateSQL.swift#L830-L859). |
| An array containing an NFD spelling of “café” failed to match an NFC search array. Swift matched it. SQL-006. | Container equality compares rendered JSON text. Collation at a scalar string does not fix nested values, key order or custom `Equatable`. Restrict the exact subset, or apply an explicit Swift residual filter before limiting. See [PredicateSQL L265–272](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/PredicateSQL.swift#L265-L272). |
| A sorted unreadable record A precedes readable B. An unrestricted query returns B. Limit one returns an empty page. API-003. | SQL limits candidates before `try?` discards decoding failures, including inside the container arm. Counts intentionally include unreadable values. Define candidate versus readable semantics. For readable pages, continue scanning within one snapshot or maintain validated eligibility. Skipping every failed row would hide readable conflicts. See [Database.Listing L184–195](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Listing.swift#L184-L195), [Database.Listing L237–260](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Listing.swift#L237-L260) and [ListFetchTests L347–359](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Tests/SQLTests/ListFetchTests.swift#L347-L359). |
| SQLite's JSONB for `9007199254740993.0` decoded to `9007199254740992` as `Int64`. JSON-001. | [JSONBDecoder L181–186](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/JSONBDecoder.swift#L181-L186) checks integer exactness after rounding to `Double`. Parse decimal digits and exponent with checked scaling, or reject ambiguous input. Add boundary cases around fractions, hexadecimal tokens and integer limits. |
| An interleaved custom `Encodable` completed but SQLite rejected the emitted JSONB. JSON-002. | Nonthrowing nested container methods suppress `prepare` errors and proceed. Latch the first encoding error and throw before returning data. Test all nested and super-encoder paths with `json_valid(blob, 8)`. See [JSONBEncoder L298–323](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/JSONBEncoder.swift#L298-L323) and [JSONBEncoder L373–388](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/JSONBEncoder.swift#L373-L388). |

**Additional implementation risks from inspection**

* **Statement growth.** Every SQL string is retained for the connection's lifetime. Dictionary keys and indices become SQL path literals, so a search over many keys creates many statements even with numbered constants. The six-index ceiling does not bound statement or index-request memory. Use a cost-limited LRU with finalization on eviction and bind dynamic paths where no expression index can be reused. Track prepare counts and memory. See [Database.Rows L336–350](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Rows.swift#L336-L350), [PredicateSQL L332–341](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/PredicateSQL.swift#L332-L341) and [Database.Indexes L31–41](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Indexes.swift#L31-L41).
* **Index correctness and blocking.** A try-lock avoids waiting for the local writer, but successful acquisition performs DDL on the caller's path. Another connection can still hold a SQLite lock. A failed `CREATE INDEX` is recorded as settled, and an earlier drop may already have committed. Make replacement atomic, record errors, retry transient failures and prefer a maintenance queue. A failed collation rebuild should prevent use of stale text indexes. Store collation and format versions separately. See [Database.Indexes L61–76](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Indexes.swift#L61-L76) and [Database L93–114](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.swift#L93-L114).
* **Recovery boundaries (cleanup fixed in #57, snapshots in #58).** A throwing `drafts.removeAll()` after durable commit gives the caller an ambiguous failure. Replaying a partially cleared batch could repeat a non-idempotent merge. Swap out the committed batch atomically in memory, track its identity and separate cleanup from commit success. The draft snapshot also commits on error with journaling off. Make derived caches disposable and rebuild them on failure. See [Database.Save L164–177](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Save.swift#L164-L177), [Database.Rows L297–309](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Rows.swift#L297-L309) and [Database.Listing L16–38](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Listing.swift#L16-L38).
* **Decoder lifetime.** The in-place decoder stores a borrowed pointer in a reference type. Review custom `Decodable` implementations that retain a keyed container or nested decoder. Give escaping state owned storage or invalidate all borrowed access when decoding returns. Add a lifetime test for the public decoder and the SQLite stepping path. See [JSONBDecoder L21–33](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/JSONBDecoder.swift#L21-L33), [JSONBDecoder L69–75](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/JSONBDecoder.swift#L69-L75) and [Database.Listing L241–251](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Listing.swift#L241-L251).

## 4. Public surface

1. **Keep `Row` internal.** I type-checked a client importing `SQL` normally and confirmed `fetchPending` and `fetchToken` are inaccessible. The public context documentation shows an adapter clients cannot implement. If sync is intended for consumers, add a dedicated adapter interface with opaque record IDs, versions, batches, pending operations and explicit acknowledgement or rejection. Otherwise move the adapter example to internal docs. See [Database.Context L22–34](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Context.swift#L22-L34), [Database.Context L414–472](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Context.swift#L414-L472) and [Database.Listing L296–345](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Listing.swift#L296-L345).
2. **Offer recoverable mutation and setup errors.** Opening or attaching a reader, reading a busy file, encoding a nonfinite number and failing schema inference can terminate the process. Add throwing creation and mutation entry points, plus a supported-model contract. Preserve convenience calls during migration. Keep the SQLite error code but also supply operation, record ID and the failed stage where available. See [Database.Context L79–101](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Context.swift#L79-L101), [Database.Context L171–182](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Context.swift#L171-L182), [Database.Context L390–410](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Context.swift#L390-L410) and [Database.Schemas L56–66](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Schemas.swift#L56-L66).
3. **Make conflicts actionable.** `fetch` returning nil combines missing, deleted and unreadable. Add an opt-in detailed lookup and a way to list unresolved failures and resolve one by ID and revision. `localMergeConflict` is documented as concurrent property edits, but ordinary field conflicts favor the draft. Delete-versus-edit is the primary thrown case. Update the documentation and cover the actual policy. See [Database.Failure L7–17](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Failure.swift#L7-L17) and [Database.Row.Merging L125–145](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Row.Merging.swift#L125-L145).
4. **Clarify lifetime and concurrency.** A held `mainContext` can outlive its `unowned` database and trap. A separately retained context still returned a note after `close()` in API-004. Define whether close is writer-only. Prefer a shared storage owner with a closed flag for all contexts. Stage page-level operations atomically, since method-level locks alone cannot isolate multiple workflows on a shared context. See [Database.Context L36–45](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Context.swift#L36-L45), [Database.Context L106–120](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Context.swift#L106-L120) and [Database L146–164](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.swift#L146-L164).
5. **Document the runtime boundary.** Check the actual SQLite version and JSONB capability when opening a store. Validate WAL activation for file-backed stores and document `synchronous=NORMAL` durability on power failure. A shared in-memory database lacks WAL and may wait on a writer. Use a public-client compilation test on Linux and macOS to keep the examples honest.

## 5. Performance evidence and next trials

### Existing release benchmarks

The host had a two-CPU quota. Some full-suite work overlapped local compilation. The page run and final SQL trial ran separately. Treat timings as local indications. The checked-in harness often takes the best of five and times a cold operation just once. It does not establish production tail latency. See [Benchmarks L424–458](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Tests/SQLTests/Benchmarks.swift#L424-L458), [Benchmarks L518–562](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Tests/SQLTests/Benchmarks.swift#L518-L562) and [Benchmarks L645–657](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Tests/SQLTests/Benchmarks.swift#L645-L657).

| Operation | Observed here | Implication |
|---|---|---|
| File, 10,000 people, age filter and 50 rows sorted by name | Isolated scan 2.391 ms, first request 2.684 ms, second including index build 14.614 ms, warm 0.155 ms, warm with 50 drafts 0.198 ms | Retain expression indexes. The second synchronous request is expensive. Across three runs the build request ranged from 14.6 to 24.3 ms. |
| Count older people versus listing and counting | 0.950 ms versus 11.144 ms in the isolated run | Keep the SQL count, with an explicit visibility contract. |
| File, 1,000 new people | Second full run, staging 7.25 µs per row, batched save 4.07 µs per row, individual insert and save 35.99 µs per row | Favor batching. The first two figures are separate best times. |
| Registration, 10,000 rows | Settled pass 0.67–0.83 ms. Estimated full reconciliation 5.67–8.76 µs per row across two runs | Keep the cheap settled path. Measure dirty work and peak memory separately. |
| Person encoding and decoding | Second run, JSONB 1.69 and 1.79 µs versus Foundation JSON 3.66 and 4.43 µs | Keep the direct codec while strengthening its tests. |

In the isolated page run, the extra cost of building the index was about 12.2 ms over scanning. Each warm page saved about 2.24 ms. It would take roughly six **further** similar pages to recover that cost, before write overhead or reuse on later launches. Replace the fixed second-use rule with an optional prewarm API or budgeted background build informed by observed reuse. In [Benchmarks L541–551](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Tests/SQLTests/Benchmarks.swift#L541-L551), the “page index” write measurement also follows creation of an age index, while the earlier comparison uses filler indexes. Test equivalent fresh files with exactly 0, 1, 3 and 6 real indexes.

### Measured trial — separate merge work from upload work

Before #50 the partial index covered all rows with `ours`. Each new container data version can trigger a scan of those rows to discover whether any need merging. A large backlog of ordinary offline edits makes even a zero-result scan expensive. See [Database.Rows L131–139](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Rows.swift#L131-L139), [Database.Context L337–354](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Context.swift#L337-L354), [Database.Listing L70–86](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Listing.swift#L70-L86) and [Database.Listing L306–319](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Listing.swift#L306-L319).

The experiment replaced the existing pending index in a synthetic table with the following pair, keeping both SELECT statements unchanged.

```sql
CREATE INDEX ready ON t(modified)
 WHERE ours IS NOT NULL AND base IS NULL AND failure IS NULL;
CREATE INDEX waiting ON t(id)
 WHERE ours IS NOT NULL AND base IS NOT NULL AND failure IS NULL;
```

A standalone C experiment used 100,000 synthetic in-memory records, three warm-ups and 31 measurements per variant. It checks row counts and reports query plans, VM steps, median and p95. Times below are medians on 3.45.3. The VM step counts were identical on 3.51.3.

| Workload | Current | Split indexes | VM steps, current → split |
|---|---:|---:|---:|
| Find zero merges among 1,000 edits | 42.86 µs | 0.16 µs | 4,007 → 7 |
| Find zero merges among 100,000 edits | 5,629 µs | 0.15 µs | 400,007 → 7 |
| Find 100 merges among 100,000 edits, 50,000 blocked | 5,080 µs | 12.42 µs | 401,107 → 1,107 |
| Fetch 400 uploads behind the same blocked backlog | 2,535 µs | 45.97 µs | 207,008 → 4,808 |
| Rewrite timestamps on 1,000 eligible rows in a fully edited table | 755 µs | 839 µs | 31,014 → 45,015 |

This is the first optimization I would try in the package. The last row shows an **11% write cost** in that case. Each rewrite is one UPDATE that also sets membership columns to themselves. The experiment excludes WAL, attachments, Swift merging, allocation and checkpointing. An empty-index scan does not imply a sub-microsecond end-to-end fetch. Test representative devices before migrating files.

### Next experiments, in order

| Trial | Compare | Measure and decide |
|---|---|---|
| 1. Real backlog | Current versus split indexes on files with 1%, 50% and 100% local edits, zero to 50% failures, including unrelated-table commits | Page and count p95 after each commit, pending throughput, WAL bytes, save p95. Validate identical visible IDs and upload order. |
| 2. Lock cost and memory | Current eager arrays of rows versus 100, 500 and 2,000-row batches. For a single atomic page keep one outer transaction. Compare optimistic off-lock merge with revision recheck. | Peak RSS, lock wait, commit p99, retries and reader latency on 1 KB and 100 KB documents. See [Database.Rows L235–260](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Rows.swift#L235-L260), [Database.Save L43–56](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Save.swift#L43-L56) and [Database.Listing L73–103](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Sources/SQL/Database.Listing.swift#L73-L103). |
| 3. Draft storage | Current full draft table and pending index versus a minimal draft table without that index. Vary 0, 1, 50 and 5,000 drafts. | Keystroke latency, cold draft creation, rebasing after one changed row and memory per context. Include many unrelated commits. |
| 4. Query and cache pressure | Current caches versus bounded caches. Compare occasional and repeating queries, 10,000 different dictionary keys, sorted deep pages and selective versus broad predicates. | Statement memory, prepares, scan steps, temporary sorts, hit rate, first/second/warm latency. Validate indexed and unindexed results against Swift. |
| 5. Physical layout | Current rowid table versus `WITHOUT ROWID` on integer, UUID and composite keys, with realistic secondary indexes. Include large `theirs` and small visible edits. | File size, page reads, WAL amplification, point-read latency and update cost. Wide primary keys increase secondary-index size. |

## 6. Test strategy and implementation order

The tests already cover many meaningful paths. SQLite validates codec output, predicate expectations use Swift evaluation, list tests compare against point reads, and scenarios cover relaunch, rollback and a real file under concurrent work. Keep those fixtures. A point-read implementation shared by both sides of an assertion can still make the same mistake twice.

**Original random exercise finding, addressed in #48.** [ConvergenceScenarios L67–114](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Tests/SQLTests/Scenarios/ConvergenceScenarios.swift#L67-L114) draws `0..<10`, handles 0 through 9, and places `sync()` in `default`. Full sync occurs only during settlement. In the scratch variant both suites still passed. Use a named operation enum, explicit weights, deterministic seeds and coverage counters for each operation. The final comparison in [ConvergenceScenarios L149–172](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Tests/SQLTests/Scenarios/ConvergenceScenarios.swift#L149-L172) checks agreement with the server. A second oracle should track accepted operations and expected user intent independently, so convergence to an incorrect count fails.

**Add these gates before release.**

1. Run the supplied key and draft cases with disk and memory stores. Repeat each interleaving with no read, point read, list and count. Check both stored and returned IDs, the visible value and the next pending operation.
2. Extend the current upload tests in [UploadingScenarios L9–40](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Tests/SQLTests/Scenarios/UploadingScenarios.swift#L9-L40) and [UploadingScenarios L94–114](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/Tests/SQLTests/Scenarios/UploadingScenarios.swift#L94-L114) to include first creates, undo, corrected refusals, duplicated responses, delayed responses, restart after sending and cursor replay. Preserve equal and unequal increment controls.
3. Round-trip downloaded documents through at least two edit cycles. Generate missing keys, nested future properties, unknown failure codes and reordered keys. Check raw server JSON after each save.
4. Add file-backed failure injection at prepare, write, commit and post-commit cleanup. Test two open writers, busy snapshots, index creation failure, cursor replacement and stale registration. After reopen, assert both page and cursor persisted together and replay is safe.
5. Run differential predicate cases on SQLite 3.45 and 3.51+, before and after indexing, including Apple Foundation on macOS. Include public-client tests without `@testable`, malformed codec inputs and randomized encode/decode sequences. The [CI workflow](https://github.com/JonathanStorey/swift-sql/blob/7e79099a7d789fe42aece76cb7509a77967b0ba4/.github/workflows/ci.yml#L8-L22) runs Linux alone.

**Suggested order of changes** — First isolate key conversion and fix unchanged-draft saves. Then separate app edits from server events and preserve revision history. Next repair schema settlement and forward compatibility, then tighten predicate and codec guarantees. Introduce performance changes as independent measured patches. Keep the current adapter internal until the operation-history tests pass.
