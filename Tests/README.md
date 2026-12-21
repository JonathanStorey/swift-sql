# swift-sql tests

Every test is in the `SQLTests` target, in four folders:

| Folder | What it holds | When it runs |
| --- | --- | --- |
| `SQLTests/Units` | Unit suites, one subject each, on hand-built rows and single databases. | Every `swift test`. |
| `SQLTests/Scenarios` | Stories of devices syncing through a test server, each named as a sentence. | Every `swift test`, and timed with `BENCHMARK=1`. |
| `SQLTests/Benchmarks` | Timed and memory measurements, guarded by `Tests/Benchmarks.baseline.json`. | Only when asked: see [Environment](#environment). |
| `SQLTests/Support` | Samples, SQLite helpers for tests, and the known-issue wrapper. | Not tests. |

```sh
swift test                                                             # units and scenarios, debug
BENCHMARK=1 swift test -c release -Xswiftc -enable-testing --filter Benchmarks
BENCHMARK=1 swift test -c release -Xswiftc -enable-testing --filter Scenarios
BENCHMARK_MEMORY=1 swift test -c release -Xswiftc -enable-testing --filter streamingSaveMemory
```

CI runs all four on Linux, the last three on one release build.

## Environment

| Variable | Effect |
| --- | --- |
| `BENCHMARK=1` | Turns on the benchmark suites, and replays every scenario many times to time it. |
| `BENCHMARK_MEMORY=1` | Turns on the save memory benchmark. Run it alone: peak memory never goes down within a process. |
| `BENCHMARK_RECORD=<path>` | Writes every measurement of the run, merged into the existing baseline, to `<path>`. Regressions print but do not fail. |
| `BENCHMARK_EXPERIMENTS=1` | Turns on design experiments that are kept for reference and guard nothing (the download backlog). |
| `SQL_REVIEW_STRICT=1` | Makes every known issue fail as an ordinary test, to see which open bugs remain. |

## Benchmarks and the baseline

A time on a shared CI runner varies by up to 1.8× between runs, so no time is kept as it is. Each is divided by a
reference measured in the same process, `JSONDecoder` decoding `Person`, and that ratio is what
`Tests/Benchmarks.baseline.json` keeps. A memory figure is kept in bytes, as memory does not change with the runner's
speed.

`Benchmark.check(_:nanoseconds:tolerance:)` and `Benchmark.check(_:bytes:tolerance:)` print one line per measurement:

```
BENCHMARK Person JSONBDecoder: 1917 ns, 0.39× reference, baseline 0.38× reference, +3%
```

In a release build a measurement worse than its baseline by more than its tolerance records an issue, so the run fails.
A debug build prints and passes. A measurement much faster than its baseline says so, as a reminder to keep the gain by
recording it. Tolerances are 25% unless the code names another: file writes 40%, the second fetch that builds an
index 60%, scenarios 35%, SQLite statement memory 10%, and peak memory 200%.

To accept a change in cost, record the baseline in the same pull request, preferably from the CI log of that pull
request, since ratios differ a little between machines:

```sh
BENCHMARK=1 BENCHMARK_RECORD=Tests/Benchmarks.baseline.json swift test -c release -Xswiftc -enable-testing --filter Benchmarks
BENCHMARK=1 BENCHMARK_RECORD=Tests/Benchmarks.baseline.json swift test -c release -Xswiftc -enable-testing --filter Scenarios
BENCHMARK_MEMORY=1 BENCHMARK_RECORD=Tests/Benchmarks.baseline.json swift test -c release -Xswiftc -enable-testing --filter streamingSaveMemory
```

### Benchmarks (`Benchmarks/Benchmarks.swift`)

| Test | Measurements |
| --- | --- |
| `integerArray` | `Int64` array encode and decode, per integer. |
| `person`, `order`, `everything`, `profile` | `JSONBEncoder` and `JSONBDecoder` on four sample types, from a flat record to a large nested profile. |
| `syncPerson` | Per row: server JSON to JSONB, a download received, a download saved, fetching pending uploads. |
| `registerPerson` | A download of a new or the same version, with and without the type registered; a full reconcile and a launch with every row settled, per row. |
| `syncNotes` | Each step of a sync, per note: open a database, first use of a type, insert, fetch pending, `Row.json`, server save, confirm, download, first read, fetch every row. |
| `savePerson` | Context insert (first touch with and without a stored row, again with the draft kept), fetch through a draft and from the container, save new, save edits, insert and save one at a time, a save that changes nothing. Each in memory and on a file. |
| `listPerson` | On a 10,000-row file: translating a predicate, filtering and sorting per row (with and without 50 drafts), the first page of 50 (also after a commit and with drafts), a page by name scanning and through its index, the second fetch that builds the index, a lookup by name, an indexed count, and a single-row save with and without the page's index. |
| `overheads` | An empty transaction, and making a key from a String, Int or UUID id. |
| `uuidKeys` | SQLite alone, UUID keys as text against 16 bytes. Printed for reference, not guarded. |

### Other benchmark files

| File | Measurements |
| --- | --- |
| `MergeBenchmarks.swift` | A three-way merge per document: an edit, a reinsert, unknown fields, arrays of 10, 100 and 1,000 identified elements, nested containers, and resolving a mixed-schema server merge. |
| `StatementMemoryBenchmarks.swift` | SQLite's statement memory (`SQLITE_DBSTATUS_STMT_USED`, in bytes) and the time per count, after 1, 16, 256 and 10,000 query shapes. Guards the statement cache bound. |
| `SaveMemoryBenchmarks.swift` | `streamingSaveMemory`: 2,500 downloaded notes of 100 KiB (about 250 MB) staged in a context and saved to a file. The peak resident memory may grow by less than a tenth of the payload during the save, and its growth is also kept in the baseline. A save that buffers the page again fails. |
| `BacklogBenchmarks.swift` | Experiment, behind `BENCHMARK_EXPERIMENTS=1`: a download backlog left unmerged. |
| `Benchmarking.swift` | `Benchmark`: the reference, the baseline and the checks. |

## Scenarios

Each scenario plays a story with a `TestServer` (in memory, versions as tags, a change feed with sequence tokens,
injected writes from other devices or app versions, refusals) and one or more `TestDevice`s. A device holds a
`Database` in memory or on a file, its sync adapter's context (`inbox`), and the app's main context. Its operations
are what an app and its adapter do: `insert`, `edit`, `delete`, the drafting forms `draft`, `draftEdit`, `save`, and
`sync`, `pull`, `push`, `upload`, `confirm`, `register`, `relaunch` (a file is closed and opened again).

With `BENCHMARK=1`, each scenario is timed as a whole, fresh server and devices included, and checked against the
baseline as `Scenario <name>`. A test with arguments keeps one entry per argument, as `Scenario <name> [seed 7]`.

### Creating
- `aNoteCreatedOnOneDeviceReachesTheOther`
- `aNoteCreatedOnBothDevicesWithOneIDKeepsTheLastToSync`
- `manyNotesCreatedOfflineAllUploadInOneSync`
- `aNoteCreatedAndDeletedBeforeSyncingNeverReachesTheServer`
- `aNoteFromAnotherDeviceArrivesBeforeTheAppEverUsesItsType`

### Editing
- `anEditReachesTheOtherDevice`
- `editsToDifferentFieldsOnTwoDevicesBothSurvive`
- `conflictingEditsKeepTheEditOfTheDeviceThatSyncsLast`
- `likesOnTwoDevicesAddUp`: a counter merged by adding both sides' changes.
- `manyEditsWhileOfflineUploadOnce`
- `aDeviceThatSyncsWithNothingNewSendsNothing`
- `aDeviceThatWasAwayCatchesUpOnManyVersions`
- `anEditMadeWhileAnotherDeviceSyncedTwiceMergesFromTheFirstBase`

### Deleting
- `aDeletionReachesTheOtherDevice`
- `bothDevicesDeletingTheSameNoteSendOneDeletion`
- `anEditAgainstADeletionThatSyncedFirstWaitsForTheAppToRestoreIt`
- `anEditAgainstADeletionThatSyncedFirstCanBeLetGo`
- `aDeletionAgainstAnEditThatSyncedFirstWaitsForTheAppToConfirmIt`
- `aDeletionAgainstAnEditThatSyncedFirstCanBeTakenBack`
- `aNoteDeletedAndCreatedAgainReachesTheOtherDevice`
- `aNoteCreatedAndDeletedElsewhereBeforeThisDeviceSyncedNeverAppears`

### Drafting
- `aDraftReachesTheServerOnlyAfterSaving`
- `aNoteDraftedAndDeletedBeforeSavingNeverReachesTheServer`
- `aDraftedEditKeepsAChangeThatArrivedBeforeSaving`
- `aDraftShowsBothChangesOnlyAfterSave`
- `aValueHeldBeforeADownloadSavesOnlyItsOwnChanges`
- `likesDraftedOnTwoDevicesAddUp`
- `aDraftedDeletionOfANoteEditedElsewhereFailsToSave`
- `aDraftedEditOfANoteDeletedElsewhereIsRestoredOnSave`
- `manyDraftsSaveInOneTransaction`

### Uploading
- `anEditDuringAnUploadIsSentNext`
- `aDeletionDuringAnUploadIsSentNext`
- `aStaleUploadMeetsAConflictAndMergesOnTheNextSync`
- `itsOwnUploadComingBackChangesNothing`
- `theSameChangesDeliveredTwiceChangeNothing`
- `anUploadWhoseAnswerWasLostSettlesOnTheNextPull`
- `pendingRowsUploadInBatches`
- `aRefusedNoteWaitsUntilTheAppChangesIt`
- `anAnswerConfirmsOnlyWhatWasSent`
- `aRepeatedAnswerKeepsALaterEdit`
- `theServersVersionOfAnUploadKeepsALaterEdit`
- `anAnswerLostBeforeARelaunchSettlesWithoutResending`: on a file.
- `aDownloadReadBeforeItsSaveIsStillADownload`: SYNC-007, fixed.

### Versions (older and newer app versions sharing the server)
- `aNewerVersionsFieldIsKeptWhenThisVersionEditsTheNote`
- `aNewerVersionsChangeToAFieldThisVersionLacksMergesWithAnEditHere`
- `aNoteThisVersionCannotReadIsLeftAloneUntilItCan`
- `aServersOwnSpellingOfTheJSONSettles`
- `aServersReorderedFieldsAreNotAnEditHere`: MERGE-001, fixed.
- `aFieldAddedWhileADraftWasHeldSurvivesTwoSaves`: MERGE-002, fixed.

### Launching
- `aMergeThatArrivedBeforeTheTypeWasRegisteredSettlesAtLaunch`
- `aLaunchWithNothingChangedFindsEveryNoteSettled`
- `aRelaunchFromTheFileKeepsWhatWasSavedAndDropsDrafts`
- `aPageWithARecordThatIsNotJSONRollsBackWhole`

### Reading
- `aReadDuringASyncSeesOnlyWhatWasCommitted`
- `aBackgroundDownloadAndTheAppsEditsBothLand`
- `aDraftMadeDuringASyncKeepsTheSyncsChangesOnSave`

### Listing
- `aListShowsDraftsOverTheLatestSync`
- `theSecondListOfTheSameShapeReadsThroughAnIndex`
- `aSecondTypeSyncsBesideNotes`: `Chore`, a second synced type.

### Quarantining (a record whose JSON names another id, or cannot be read)
- `aRecordNamingAnotherIDIsQuarantinedUntilCorrected(registeredFirst:)`
- `aRecordNamingAnotherIDNeverMergesIntoAnEditHere`
- `aRecordNamingAnotherIDIsNeverReadUnderTheWrongID`
- `anUnreadableRecordDoesNotStarveAPage`

### Sharing a file (an app and its extension, two `Database`s on one file)
- `anExtensionsSaveAndTheAppsSaveBothLand`
- `aDownloadByTheExtensionCannotStrandTheAppsMerge`: REG-002, fixed.

### At volume (1,000 notes, on files)
- `aThousandNotesReachASecondDeviceOnFiles`: one save, upload and download of 1,000 notes.
- `theFirstPageAfterAThousandWaitingMergesShowsThemMerged`: 1,000 merges waiting on an unregistered type, settled in memory by the first page and on disk by registration.

### Converging (seeded random operations, then settling until quiet)
Random operations on two or three devices (insert, edit, delete, sync, pull, push, drafts, held answers delivered
later or in reverse, relaunch), then rounds of syncing until nothing changes, compared with the server.

- `independentEditsSurviveRandomSyncs(seed:)`: each device owns a field, and every published value is checked.
- `threeDevicesMakingRandomChangesToFiveNotesConverge`
- `twoDevicesFightingOverOneNoteConverge`
- `threeDevicesWithFilesConverge`: on files, so relaunch closes and opens each file.
- `likesAreNeverLostOrDoubled(seed:)`: every like made on any device is counted once on the server. Fails today on known issues SYNC-001 and SYNC-002.
- `likesFromOneDeviceAreCountedExactly(seed:)`: the same oracle with one device, on a file, answers held and reversed.
- `aFieldOnlyTheNewerAppKnowsSurvivesRandomSyncs(seed:)`: a field written by a newer app version survives every random sync, and its last value wins.

### Known issues
Open bugs from `Docs/EngineeringReview.md`, each a scenario of what should happen, wrapped in `reviewIssue(_:)`
(`Support/KnownIssue.swift`) so it is reported but does not fail. When a fix lands, its wrapper reports that the issue
no longer occurs, and the wrapper is removed. Run with `SQL_REVIEW_STRICT=1` to fail on each.

| Scenario | Issue |
| --- | --- |
| `equalLikesOnTwoDevicesBothCount` | SYNC-001: an equal change from two devices reads as an echo. |
| `aLikeAfterALostAnswerCountsOnce` | SYNC-002: a change after a lost answer is counted twice. |
| `aDeletionDuringTheFirstUploadStaysDeleted` | SYNC-003: confirming an upload restores a deletion made meanwhile. |
| `anUndoDuringAnUploadIsSentNext` | SYNC-004: an undo back to the base during an upload is never sent. |
| `aLateAnswerDoesNotUndoANewerPull` | SYNC-005: a late answer rewinds a newer download. |
| `aRefusalOfAnOldEditDoesNotBlockTheCorrectedOne` | SYNC-006: a refusal stamps the corrected edit too. |
| `answersArrivingInReverseKeepTheLastAcceptedVersion` | SYNC-009: answers in reverse keep the older tag. |
| `aLikeAfterALostAnswerAndARelaunchCountsOnce` | SYNC-010: SYNC-002 across a relaunch, on a file. |

## Unit suites (`Units`)

| Suite | Subject |
| --- | --- |
| `CachePressureTests` | The statement and list caches under many query shapes, and index requests under pressure. |
| `ContextTests` | Context insert, delete, fetch, rollback and `hasChanges`. |
| `DatabaseTests` | Opening, closing, keys and ids, typed fetch, insert and delete on a connection. |
| `DraftIsolationTests` | A held draft against changes from other contexts: reads, counts, deletions and the checkout. |
| `IndexLatencyTests` | Results do not change while an automatic index is built late or at once. |
| `IndexRecoveryTests` | Failed index work is retried, and another writer does not delay a fetch. |
| `InsertTests` | Rows and the Swift and Foundation types apps commonly store, stored whole. |
| `JSONBDecoderTests`, `JSONBEncoderTests` | The JSONB coders, checked against SQLite's own reading of each blob. |
| `JSONBIntegrityTests` | Integer widths and boundaries, fractions and overflow, containers and coder misuse, against SQLite. |
| `ListFetchTests` | List fetch against a second context and Swift's own `Predicate.evaluate` and `sorted(using:)`. |
| `MergePreservationTests` | Fields this app does not model survive edits, reorders, reopenings and server merges. |
| `MergingTests` | `Row.status` and `Row.merging(_:using:)` on hand-built rows. |
| `PredicateTests`, `PredicateParityTests`, `ValueTypePredicateTests` | Predicates and sorts run by SQLite, each checked against Swift. |
| `PreservationOptimizationTests` | Reordered keys and identities do not count as edits. |
| `ReadingTests` | A context's read-only view of the last commit. |
| `RegistrationTests` | Registering a type, and its recovery after a failed commit. |
| `RowTests` | `Row` built from a value, its id, and its sync states. |
| `SaveTests` | `Context.save()`: merging drafts in one transaction, tombstones and change counts. |
| `SchemasTests` | Inferring a type's schema and registering it. |
| `SnapshotRecoveryTests` | A failed snapshot can be retried. |
| `StreamingSaveTests` | A save streamed in pages: rollback and retry, concurrent contexts, cleanup failures, tokens. |
| `SyncTests` | Downloads, merges waiting on a type, uploads and confirmations through a context. |
