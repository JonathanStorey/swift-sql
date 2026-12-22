# swift-sql tests

The `SQLMacrosTests` target checks what `@Reference` and `@References` expand to and the errors they give. Every other
test is in the `SQLTests` target, in four folders:

- `SQLTests/Units`: Unit suites, one subject each, on hand-built rows and single databases. They run on every `swift test`.
- `SQLTests/Scenarios`: Stories of devices syncing through a test server, each named as a sentence. They run on every `swift test`, and are timed with `BENCHMARK=1`.
- `SQLTests/Benchmarks`: Timed and memory measurements, compared in CI with the base branch on the same machine. They run only when asked: see [Environment](#environment).
- `SQLTests/Support`: Samples and SQLite helpers for tests.

```sh
swift test                                                             # units and scenarios, debug
BENCHMARK=1 swift test -c release -Xswiftc -enable-testing --filter Benchmarks
BENCHMARK=1 swift test -c release -Xswiftc -enable-testing --filter Scenarios
BENCHMARK_MEMORY=1 swift test -c release -Xswiftc -enable-testing --filter streamingSaveMemory
```

CI runs all four on Linux, the last three on one release build.

## Environment

- `BENCHMARK=1`: Turns on the benchmark suites, and replays every scenario many times to time it.
- `BENCHMARK_MEMORY=1`: Turns on the save memory benchmark. Run it alone: peak memory never goes down within a process.
- `BENCHMARK_RECORD=<path>`: Writes every measurement of the run, merged into what `<path>` holds, to `<path>`.
- `BENCHMARK_BASELINE=<path>`: Compares every measurement with the one recorded in `<path>`. Without it, measurements print without a comparison.
- `BENCHMARK_ACCEPT=1`: Prints regressions without failing. CI always sets it: its comparison only reports.

## Benchmarks and the comparison with the base branch

CI gives each run a different machine. Two runs of one commit differed by up to 2.7× on single-row file saves and 2× on
merges, so no time is comparable with a time from another run, and no baseline is committed. Instead, CI measures the
base branch and this branch one after the other on one machine:

1. The base branch's library is built with this branch's `Tests` folder.
2. The base and this branch run in turn, twice each: base, this branch, base, this branch. Each run records into its
   side's file with `BENCHMARK_RECORD`, which keeps every measurement's best.
3. This branch's last run compares its best with the base's best, from `BENCHMARK_BASELINE=/tmp/base.json`.

Each time is also divided by a reference measured in the same process, `JSONDecoder` decoding `Person`, which cancels
the machine slowing down between the two runs. Memory figures are compared in bytes. If this branch's tests cannot
build against the base library (an API the tests use changed), the base step leaves no file, and this branch's
measurements print without a comparison.

`Benchmark.check(_:nanoseconds:tolerance:)` and `Benchmark.check(_:bytes:tolerance:)` print one line per measurement:

```
BENCHMARK Person JSONBDecoder: 1917 ns, 0.39× reference, baseline 0.38× reference, +3%
```

In a release build a measurement worse than the base by more than its tolerance records an issue, so the run fails. A
debug build prints and passes. Unchanged code compared this way on a shared machine still moved single measurements
by up to 63%, so tolerances catch large regressions only: 50% unless the code names another, file writes 80%, the
second fetch that builds an index 100%. A change of a few percent,
such as an encoder 20% slower, needs a quiet machine and the printed numbers. On CI's shared runners identical code moved
by up to 110%, so CI only prints the comparison and never fails on it; speed is judged on a quiet machine.

The save memory benchmark has its own absolute limit and runs on this branch only.

To compare two commits locally:

```sh
git stash; BENCHMARK=1 BENCHMARK_RECORD=/tmp/base.json swift test -c release -Xswiftc -enable-testing --filter Benchmarks; git stash pop
BENCHMARK=1 BENCHMARK_BASELINE=/tmp/base.json swift test -c release -Xswiftc -enable-testing --filter Benchmarks
```

### Benchmarks (`Benchmarks/Benchmarks.swift`)

- `integerArray`: `Int64` array encode and decode, per integer.
- `person`, `order`, `everything`, `profile`: `JSONBEncoder` and `JSONBDecoder` on four sample types, from a flat record to a large nested profile.
- `syncPerson`: Per row: server JSON to JSONB, a download received, a download saved, fetching pending uploads.
- `registerPerson`: A download of a new or the same version, with and without the type registered; a full reconcile and a launch with every row settled, per row.
- `syncNotes`: Each step of a sync, per note: open a database, first use of a type, insert, fetch pending (now pending snapshots, with their JSON), server save, confirm, download, first read, fetch every row.
- `savePerson`: Context insert (first touch with and without a stored row, again with the draft kept), fetch through a draft and from the container, save new, save edits, insert and save one at a time, a save that changes nothing. Each in memory and on a file.
- `listPerson`: On a 10,000-row file: translating a predicate, filtering and sorting per row (with and without 50 drafts), the first page of 50 (also after a commit and with drafts), a page by name scanning and through its index, its second fetch and the commit that builds its index, a lookup by name, an indexed count, and a single-row save with and without the page's index.
- `assetPages`: `@Asset` on a 1,000-row file, a 1 KiB file per row: opening, which removes the files no version names anymore without reading any row, per row and beside a file with no assets; saving one new file; the first page of 50.
- `watchNotes`: A `Database.Records` over 10,000 notes in memory showing the first 50 by title: its first read, a read with nothing changed, a keystroke in a shown note's body (which reads that note alone again) and in its title (which runs the page again), and the keystroke's draft alone in a table a list reads and in one no list reads.
- `overheads`: An empty transaction, and making a key from a String, Int or UUID id.
- `relationships`: Shelves of 10 books at 1,000, 10,000 and 100,000 references: linking one and saving, a shelf's books and their count, that count for each of up to 1,000 fetched shelves, shelves by a book's title and books on a shelf by predicate, deleting a shelf that cascades to 10 books, and letting go of an orphan under `.deleteOrphans`. The larger size costing more per query than its holders explain means a query reads every reference.
- `relationshipDownloads`: Downloading 1,000 references against 1,000 books, per row.
- `uuidKeys`: SQLite alone, UUID keys as text against 16 bytes. Printed for reference, not guarded.

### Other benchmark files

- `MergeBenchmarks.swift`: A three-way merge per document: an edit, a reinsert, unknown fields, arrays of 10, 100 and 1,000 identified elements, nested containers, and resolving a mixed-schema server merge.
- `SaveMemoryBenchmarks.swift`: `streamingSaveMemory`: 2,500 downloaded notes of 100 KiB (about 250 MB) staged in a context and saved to a file. The peak resident memory may grow by less than a tenth of the payload during the save, and its growth is printed. A save that buffers the page again fails.
- `Benchmarking.swift`: `Benchmark`: the reference, recording, and the comparison.

## Scenarios

Each scenario plays a story with a `TestServer`, a `SyncableServer` in memory (versions as tags, a change feed with
sequence tokens, injected writes from other devices or app versions, refusals, and with `carriesFiles` the files
uploads name), and one or more `TestDevice`s. A device holds a `Database` in memory or on a file, opened with the
server, and the app's main context. Its operations are what an app and its server do: `insert`, `edit`, `delete`, the
drafting forms `draft`, `draftEdit`, `save`, and `sync` (the database's own `sync()`), `pull` and `push` (the
server's `fetchChanges(into:)` and `sendChanges(from:)`), `upload`, `confirm`, `register`, `relaunch` (a file is
closed and opened again). `pending()` hands out uploads, as a server does just before sending them, so checks use
`waiting()`, which reads what the next push would send without handing anything out. The server keeps each save's
idempotency key, so an upload sent again after a lost answer is answered as the first send was, and `push` sends again
while an answer saved something and a change still waits.

With `BENCHMARK=1`, each scenario is timed as a whole, fresh server and devices included, and compared with the
base branch as `Scenario <name>`. A test with arguments keeps one entry per argument, as `Scenario <name> [seed 7]`.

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
- `aDownloadReadBeforeItsSaveIsStillADownload`
- `aDeletionDuringTheFirstUploadStaysDeleted`
- `anUndoDuringAnUploadIsSentNext`
- `aLateAnswerDoesNotUndoANewerPull`
- `aRefusalOfAnOldEditDoesNotBlockTheCorrectedOne`
- `answersArrivingInReverseKeepTheLastAcceptedVersion`: an upload sent again, both answers in reverse.
- `equalLikesOnTwoDevicesBothCount`
- `aLikeAfterALostAnswerCountsOnce`
- `aLikeAfterALostAnswerAndARelaunchCountsOnce`: on a file.
- `aNewerVersionOverALostAnswerMergesFromWhatWasSent`: another device builds on a like whose answer was lost here.
- `aConflictAnsweredAfterAPullMergesWithThatVersion`: a version pulled while the upload's conflict answer is held.

### Versions (older and newer app versions sharing the server)
- `aNewerVersionsFieldIsKeptWhenThisVersionEditsTheNote`
- `aNewerVersionsChangeToAFieldThisVersionLacksMergesWithAnEditHere`
- `aNoteThisVersionCannotReadIsLeftAloneUntilItCan`
- `aServersOwnSpellingOfTheJSONSettles`
- `aServersReorderedFieldsAreNotAnEditHere`
- `aFieldAddedWhileADraftWasHeldSurvivesTwoSaves`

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
- `aListShownTwiceReadsThroughAnIndexAfterTheNextSave`
- `aSecondTypeSyncsBesideNotes`: `Chore`, a second synced type.

### Quarantining (a record whose JSON names another id, or cannot be read)
- `aRecordNamingAnotherIDIsQuarantinedUntilCorrected(registeredFirst:)`
- `aRecordNamingAnotherIDNeverMergesIntoAnEditHere`
- `aRecordNamingAnotherIDIsNeverReadUnderTheWrongID`
- `anUnreadableRecordDoesNotStarveAPage`

### Relationships (`@Reference` and `@References`, each reference a synced row)
- `friendsSyncFromEitherDirectionAndSurviveRelaunch`: a property that answers itself, on a file.
- `anIDCanMatchBeforeItsTargetArrives`
- `twoContextsCannotGiveOneBookTwoShelves`: a to-one side claimed by two contexts.
- `aCascadeOnOneDeviceDeletesTheBooksOnTheOther`
- `theSameReferenceMadeOnTwoDevicesIsOneReference`
- `anOrphanIsDeletedOnlyOnceNoDeviceHoldsIt`: `.deleteOrphans` across devices.
- `aRelationshipPredicateSeesDraftsOverTheDatabase`
- `twoDevicesGivingOneBookDifferentShelvesAgreeOnOne`: the newer reference wins on every device.
- `anEditRacingACascadeWaitsForTheAppToRestoreTheBook`
- `aLinkToABookDeletedElsewhereHoldsNothing`
- `aThousandReferencesReachASecondDeviceOnFiles`
- `randomTaggingOnThreeDevicesConverges(seed:)`: `.deleteOrphans` many-to-many in seeded random play.

### Sharing a file (an app and its extension, two `Database`s on one file)
- `anExtensionsSaveAndTheAppsSaveBothLand`
- `aDownloadByTheExtensionCannotStrandTheAppsMerge`

### At volume (1,000 notes, on files)
- `aThousandNotesReachASecondDeviceOnFiles`: one save, upload and download of 1,000 notes.
- `theFirstPageAfterAThousandWaitingMergesShowsThemMerged`: 1,000 merges waiting on an unregistered type, settled in memory by the first page and on disk by registration.

### Assets (`@Asset` files beside a value)
- `theFileIsCopiedOnlyWhenTheDraftSaves`: a rollback copies nothing, a save copies once, equal bytes share a file, and the folder moves with the database.
- `aFailedCopyLeavesTheDraftReadyToRetry`
- `reopeningKeepsAnUploadUntilItsAnswerArrives`
- `concurrentDrawingsMergeIntoANewManagedFile`: a `Mergeable` value merges the bytes of all three files.
- `anAssetReachesAnotherDeviceByNameAndReadsOnceItsFileArrives`: the server stores only the name.
- `anAssetsFileTravelsWithItsRecordThroughTheServer`: a server that carries files uploads the file the session names and hands it back with the record; the other device reads it, and keeps it across launches.
- `aFileReplacedElsewhereMergesWithAnEditHereBeforeItArrives`: names compare without their files.
- `aLaunchRemovesFilesNoVersionNames`: on a file, with a partial copy, a copy whose save rolled back, and a file of another name in the folder.
- `aLaunchDuringAnotherProcesssSaveOpensWithoutWaiting`: another process holds the write lock, so nothing is removed until the next launch.

### Converging (seeded random operations, then settling until quiet)
Random operations on two or three devices (insert, edit, delete, sync, pull, push, drafts, held answers delivered
later or in reverse, relaunch, a newer app saving a field this one lacks), then rounds of syncing until nothing changes, compared with the server.

- `independentEditsSurviveRandomSyncs(seed:)`: each device owns a field, and every published value is checked.
- `threeDevicesMakingRandomChangesToFiveNotesConverge`
- `twoDevicesFightingOverOneNoteConverge`
- `threeDevicesWithFilesConverge`: on files, so relaunch closes and opens each file.
- `viewsWatchingThreeDevicesStayCurrent`: a `Database.Records` list and a `Database.Record` watch each device's main context, and after every step each must show what a fresh fetch shows.
- `likesAreNeverLostOrDoubled(seed:)`: every like made on any device is counted once on the server, with equal likes, lost, late and repeated answers.
- `likesFromOneDeviceAreCountedExactly(seed:)`: the same oracle with one device, on a file, answers held and reversed.
- `aFieldOnlyTheNewerAppKnowsSurvivesRandomSyncs(seed:)`: a field written by a newer app version survives every random sync, and its last value wins.


## SwiftUI (`SQLUITests`, macOS only)

Views hosted in an `NSHostingView`, laid out after each change, counting body runs.

- `aListShowsTheContextsValuesAndFollowsThem`: `@Records` shows the saved notes and an insert.
- `anEditToOneRowRedrawsThatRowAlone`: an edit to a note's body redraws its row, not the list or another row.
- `aRecordShowsTheNewestValue`: `@Record` shows the context's value over the handed one, and follows an edit.
- `aViewReadsTheContextFromTheEnvironment`: `@Environment(\.databaseContext)` is the innermost modifier's context, and a view reading its `hasChanges` follows a draft and a rollback.
- `aViewWithoutADatabaseShowsNothing`: with no context in the environment, a list is empty.
- `openingTheSameFileTwiceSharesOneDatabase`: two `database(at:)` modifiers for one file open it once.

## Unit suites (`Units`)

- `AssetTests`: The `@Asset` wrapper: files for set bytes, coding the URL, the `x-asset` schema, asset names, merging by name or by bytes, and counting the versions that name each file.
- `CachePressureTests`: Kept statements stay bounded when predicates spell their own values, such as a dictionary key, and results stay right.
- `ContextTests`: Context insert, delete, fetch, rollback and `hasChanges`.
- `DatabaseTests`: Opening, closing, keys and ids, typed fetch, insert and delete on a connection.
- `DraftIsolationTests`: A held draft against changes from other contexts: reads, counts, deletions and the checkout.
- `IndexLatencyTests`: Results do not change while an automatic index is wanted and after a commit builds it.
- `IndexRecoveryTests`: Failed index work is retried by the next commit, and another process's writer delays neither a fetch nor a commit.
- `InsertTests`: Rows and the Swift and Foundation types apps commonly store, stored whole.
- `JSONBDecoderTests`, `JSONBEncoderTests`: The JSONB coders, checked against SQLite's own reading of each blob.
- `JSONBIntegrityTests`: Integer widths and boundaries, fractions and overflow, containers and coder misuse, against SQLite.
- `ListFetchTests`: List fetch against a second context and Swift's own `Predicate.evaluate` and `sorted(using:)`.
- `MergePreservationTests`: Fields this app does not model survive edits, reorders, reopenings and server merges.
- `MergingTests`: `Row.status` and `Row.merging(_:using:)` on hand-built rows.
- `PredicateTests`, `PredicateParityTests`, `ValueTypePredicateTests`: Predicates and sorts run by SQLite, each checked against Swift.
- `PreservationOptimizationTests`: Reordered keys and identities do not count as edits.
- `ReferencesTests`, `RelationshipReferenceTests`: Relationship properties, their references, context edits, delete rules and predicates. Edge cases: every kind of id (UUID, negative and unsigned integers, `Double`, quoted and non-ASCII text, composite ids declared out of sorted order), a missing, deleted or never-registered target, a link undone or rolled back before a save, a cascade around a cycle, a reference made through a property this version lacks, and misuse throwing code 20.
- `ReadingTests`: A context's read-only view of the last commit.
- `RegistrationTests`: Registering a type, and its recovery after a failed commit.
- `RowTests`: `Row` built from a value, its id, and its sync states.
- `SaveTests`: `Context.save()`: merging drafts in one transaction, tombstones and change counts.
- `SchemasTests`: Inferring a type's schema and registering it.
- `SnapshotRecoveryTests`: A failed snapshot can be retried.
- `StreamingSaveTests`: A save streamed in pages: rollback and retry, concurrent contexts, the token.
- `SyncTests`: Downloads, merges waiting on a type, uploads and confirmations through a context.
- `ObservationTests`: what a read through a context hears of, through `withObservationTracking`: a sorted list hears of values added or removed and of edits to the key it sorts by, not of other keys or other tables; a predicate's keys count as a sort's; a count; a value by id, including before it exists; a rollback and `hasChanges`; another context's save and a server's page; a transaction that throws telling nothing; a relationship's links; an observer reading at once, and reading during a save; a failed save telling the failure's readers. `Database.Records` not missing an edit made during its first read (tried 50 times), and following drafts, commits and rollbacks, reading an edited value alone, loading batches, changing through its collection, and a predicate SQLite cannot run; `Database.Record` showing the handed value until one exists, writing nothing when set to what it shows, and following the context.
- `SyncableServerTests`: `Database.sync()` with no server, calls sharing a run, starting once and again after a throw, a pending snapshot's key, JSON, assets and the server's version to patch against, a transaction that throws saving nothing, transactions taking turns, an answer over a download in one transaction throwing, a server calling `sync()` from its fetch throwing, a task the server made in `start` syncing once that sync ends, a transaction inside another throwing while a task made inside one begins its own once it ends, closing the database inside a transaction and then receiving a token, a session keeping its database, `Context.refresh()`, and a refused type waiting without blocking others.

