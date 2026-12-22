import Foundation
@testable import SQL
import Testing
import Versioning

extension Scenarios {
    /// Uploads: changes made while one is in flight, saves the server turns away, and uploads coming back.
    @Suite struct Uploading {
        @Test func anEditDuringAnUploadIsSentNext() async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                try phone.edit(note: "n1") { $0.title = "First" }
                let inFlight: [TestDevice.Upload] = try phone.upload()
                try phone.edit(note: "n1") { $0.title = "Second" }
                try phone.confirm(inFlight)
                // What was sent is the server's version now, and the newer edit waits to go over it.
                let row: Database.Row = try #require(try phone.row("n1"))
                #expect(row.needsUpload && row.tag == TestServer.tag(2))
                #expect(try phone.note("n1")?.title == "Second")
                try await phone.push()
                try await mac.sync()
                #expect(try server.note("n1")?.title == "Second")
                #expect(try mac.note("n1")?.title == "Second")
            }
        }

        @Test func aDeletionDuringAnUploadIsSentNext() async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                try phone.edit(note: "n1") { $0.title = "First" }
                let inFlight: [TestDevice.Upload] = try phone.upload()
                try phone.delete(note: "n1")
                try phone.confirm(inFlight)
                #expect(try phone.note("n1") == nil)
                try await phone.push()
                try await mac.sync()
                #expect(server.json("n1") == nil)
                #expect(try phone.row("n1") == nil)
                #expect(try mac.row("n1") == nil)
            }
        }

        @Test func aStaleUploadMeetsAConflictAndMergesOnTheNextSync() async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                try phone.edit(note: "n1") { $0.title = "Phone's title" }
                try mac.edit(note: "n1") { $0.body = "Mac's body" }
                try await phone.sync()
                // The mac sends without fetching first: its version is stale, so the server turns it away.
                let refused: [TestDevice.Upload] = try mac.upload()
                try mac.confirm(refused)
                #expect(try mac.waiting().count == 1)
                #expect(try server.note("n1")?.body == "Body")
                try await mac.sync()
                try await phone.sync()
                let merged: Note = Note(id: "n1", title: "Phone's title", body: "Mac's body")
                #expect(try server.note("n1") == merged)
                #expect(try phone.note("n1") == merged)
            }
        }

        @Test func itsOwnUploadComingBackChangesNothing() async throws {
            try await Scenarios.play {
                let (server, phone, _): (TestServer, TestDevice, TestDevice) = try await Editing.synced(Note(id: "n1", title: "Title", likes: 1))
                try phone.edit(note: "n1") { $0.likes.rawValue += 1 }
                try await phone.sync()
                let before: Database.Row? = try phone.row("n1")
                // The feed hands every change again, this device's own upload included.
                try phone.forgetToken()
                try await phone.sync()
                #expect(try phone.row("n1") == before)
                #expect(try phone.note("n1")?.likes.rawValue == 2)
                #expect(try server.note("n1")?.likes.rawValue == 2)
                #expect(try phone.waiting().isEmpty)
            }
        }

        @Test func theSameChangesDeliveredTwiceChangeNothing() async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                try phone.edit(note: "n1") { $0.title = "Phone's title" }
                try mac.edit(note: "n1") { $0.likes.rawValue += 1 }
                try await phone.sync()
                try await mac.sync()
                let before: Int = server.saves
                let row: Database.Row? = try mac.row("n1")
                try mac.forgetToken()
                try await mac.sync()
                #expect(server.saves == before)
                #expect(try mac.row("n1") == row)
            }
        }

        @Test func anUploadWhoseAnswerWasLostSettlesOnTheNextPull() async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                try phone.edit(note: "n1") { $0.title = "Sent" }
                try phone.insert(Note(id: "n2", title: "New"))
                // The server saves both, but its answers never arrive: the phone still thinks they wait.
                _ = try phone.upload()
                #expect(try server.note("n1")?.title == "Sent")
                #expect(try server.note("n2")?.title == "New")
                #expect(try phone.waiting().count == 2)
                let saves: Int = server.saves
                // The next pull brings them back as the server's versions, which are what the phone holds.
                try await phone.sync()
                #expect(server.saves == saves)
                #expect(try phone.waiting().isEmpty)
                #expect(try phone.row("n1")?.tag == TestServer.tag(2))
                #expect(try phone.row("n2")?.tag == TestServer.tag(1))
                try await mac.sync()
                #expect(try mac.notes() == phone.notes())
            }
        }

        @Test func pendingRowsUploadInBatches() async throws {
            try await Scenarios.play {
                let server: TestServer = TestServer()
                let phone: TestDevice = try TestDevice(server)
                for index: Int in 0..<5 { try phone.insert(Note(id: "n\(index)", title: "Note \(index)")) }
                phone.database.mainContext.insert(Chore(id: "c1", task: "Sweep"))
                try phone.save()
                // Two rows at most per batch, across both types, each batch confirmed before the next is read.
                var sent: [Database.Row.ID] = []
                var batches: Int = 0
                while true {
                    let batch: [Database.Snapshot] = try phone.session.pending(limit: 2)
                    if batch.isEmpty { break }
                    batches += 1
                    guard batches <= 3 else {
                        Issue.record("A confirmed batch was read again.")
                        return
                    }
                    #expect(batch.count == 2)
                    var uploads: [TestDevice.Upload] = []
                    for snapshot: Database.Snapshot in batch {
                        sent.append(snapshot.id)
                        uploads.append((snapshot: snapshot, response: server.send(snapshot, from: phone.session)))
                    }
                    try phone.confirm(uploads)
                }
                #expect(Set(sent) == Set((0..<5).map { (index: Int) -> Database.Row.ID in .string("n\(index)") } + [.string("c1")]))
                #expect(sent.count == 6)
                #expect(server.noteIDs.count == 5)
                #expect(server.json("c1", type: Database.tableName(for: Chore.self)) != nil)
                #expect(try phone.waiting().isEmpty)
            }
        }

        @Test func aRefusedNoteWaitsUntilTheAppChangesIt() async throws {
            try await Scenarios.play {
                let server: TestServer = TestServer()
                let phone: TestDevice = try TestDevice(server)
                server.refuseNextSave(of: "n1", with: .recordTooLarge)
                try phone.insert(Note(id: "n1", title: "Title", body: String(repeating: "Long ", count: 100)))
                try await phone.sync()
                #expect(try phone.row("n1")?.failure == .recordTooLarge)
                #expect(try phone.waiting().isEmpty)
                // Saving the same note again changes nothing, so the refusal stands.
                try phone.insert(try #require(try phone.note("n1")))
                #expect(try phone.row("n1")?.failure == .recordTooLarge)
                // A change clears it, and the note goes up.
                try phone.edit(note: "n1") { $0.body = "Short" }
                try await phone.sync()
                #expect(try phone.row("n1")?.failure == nil)
                #expect(try server.note("n1")?.body == "Short")
            }
        }

        /// The server's answer names only a new tag; an edit made while the upload was in flight still waits to go.
        @Test func anAnswerConfirmsOnlyWhatWasSent() async throws {
            try await Scenarios.play {
                let (server, phone, _): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                try phone.edit(note: "n1") { $0.title = "Sent" }
                let inFlight: [TestDevice.Upload] = try phone.upload()
                guard case .saved(let tag)? = inFlight.first?.response else {
                    Issue.record("The server did not save the upload.")
                    return
                }
                try phone.edit(note: "n1") { $0.body = "Later" }
                try phone.confirm(inFlight)
                let row: Database.Row = try #require(try phone.row("n1"))
                #expect(row.tag == tag)
                let theirs: String? = try row.theirs.map { (theirs: Data) throws -> String in try JSONBDecoder().decode(JSONRepresentation.self, from: theirs).description }
                #expect(theirs == inFlight.first?.snapshot.json)
                #expect(try phone.waiting().count == 1)
                try await phone.sync()
                #expect(try server.note("n1")?.title == "Sent")
                #expect(try server.note("n1")?.body == "Later")
                #expect(try phone.waiting().isEmpty)
            }
        }

        /// The same answer recorded again, before and after another like, neither loses the like nor sends twice.
        @Test func aRepeatedAnswerKeepsALaterEdit() async throws {
            try await Scenarios.play {
                let (server, phone, _): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                try phone.edit(note: "n1") { $0.likes.rawValue += 1 }
                let inFlight: [TestDevice.Upload] = try phone.upload()
                try phone.confirm(inFlight)
                let saves: Int = server.saves
                try phone.confirm(inFlight)
                #expect(try phone.waiting().isEmpty)
                try phone.edit(note: "n1") { $0.likes.rawValue += 1 }
                try phone.confirm(inFlight)
                #expect(try phone.note("n1")?.likes.rawValue == 2)
                #expect(try phone.waiting().count == 1)
                try await phone.sync()
                #expect(try server.note("n1")?.likes.rawValue == 2)
                #expect(server.saves == saves + 1)
            }
        }

        /// The server stores its own version of what was sent, such as trimmed text; an edit made here since keeps,
        /// and goes over the server's version.
        @Test func theServersVersionOfAnUploadKeepsALaterEdit() async throws {
            try await Scenarios.play {
                let (server, phone, _): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                try phone.edit(note: "n1") { $0.title = " Sent " }
                let pending: Database.Snapshot = try #require(try phone.pending().first)
                let response: TestServer.Response = server.save(type: pending.type, id: pending.id,
                    json: #"{"id":"n1","title":"Sent","body":"Body","likes":0}"#, expecting: pending.tag, key: try #require(pending.upload))
                try phone.edit(note: "n1") { $0.body = "Later" }
                try phone.confirm([(snapshot: pending, response: response)])
                try await phone.pull()
                #expect(try phone.note("n1")?.body == "Later")
                try await phone.push()
                #expect(try server.note("n1")?.body == "Later")
                #expect(try server.note("n1")?.title == "Sent")
            }
        }

        /// The answer to an upload is lost and the app relaunches from its file; the next sync settles from the pull
        /// without sending again.
        @Test func anAnswerLostBeforeARelaunchSettlesWithoutResending() async throws {
            try await Scenarios.play(iterations: 10) {
                try await Scenarios.onFile { (url: URL) async throws -> Void in
                    let server: TestServer = TestServer()
                    let phone: TestDevice = try TestDevice(server, at: url)
                    try phone.insert(Note(id: "n1", title: "Title", body: "Body"))
                    try await phone.sync()
                    try phone.edit(note: "n1") { $0.likes.rawValue += 1 }
                    _ = try phone.upload()
                    try phone.relaunch()
                    try phone.register()
                    #expect(try phone.waiting().count == 1)
                    let saves: Int = server.saves
                    try await phone.sync()
                    #expect(try server.note("n1")?.likes.rawValue == 1)
                    #expect(try phone.note("n1")?.likes.rawValue == 1)
                    #expect(server.saves == saves)
                    #expect(try phone.waiting().isEmpty)
                }
            }
        }

        /// Reading the adapter's context while a downloaded page waits to save does not turn the download
        /// into a confirmation of an upload.
        @Test func aDownloadReadBeforeItsSaveIsStillADownload() async throws {
            try await Scenarios.play {
                let (_, phone, _): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                try phone.inbox.insert(json: #"{"id":"n1","title":"Latest","body":"Body","likes":0}"#,
                                       id: .string("n1"), tag: TestServer.tag(2), type: TestServer.table)
                phone.inbox.insert(token: TestServer.tag(2))
                _ = try phone.inbox.fetchCount(Note.self)
                try phone.inbox.save()
                #expect(try phone.note("n1")?.title == "Latest")
                #expect(try phone.inbox.fetchToken() == TestServer.tag(2))
                #expect(try phone.waiting().isEmpty)
            }
        }
    

        /// A note created here is deleted while its first upload is in flight. The confirmation
        /// keeps the deletion, which reaches the server next.
        @Test func aDeletionDuringTheFirstUploadStaysDeleted() async throws {
            try await Scenarios.play {
                let server: TestServer = TestServer()
                let phone: TestDevice = try TestDevice(server)
                try phone.insert(Note(id: "n1", title: "first"))
                let inFlight: [TestDevice.Upload] = try phone.upload()
                try phone.delete(note: "n1")
                try phone.confirm(inFlight)
                try await phone.sync()
                let value: Note? = try phone.note("n1")
                #expect(value == nil)
                #expect(server.json("n1") == nil)
            }
        }

        /// An edit is undone while its upload is in flight. The confirmation keeps the undo, which is
        /// sent next.
        @Test func anUndoDuringAnUploadIsSentNext() async throws {
            try await Scenarios.play {
                let (server, phone, _): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                try phone.edit(note: "n1") { $0.title = "sent" }
                let inFlight: [TestDevice.Upload] = try phone.upload()
                try phone.edit(note: "n1") { $0.title = "Title" }
                try phone.confirm(inFlight)
                try await phone.sync()
                let title: String? = try server.note("n1")?.title
                #expect(title == "Title")
            }
        }

        /// The answer to an upload arrives after a pull already brought a newer version over it, and
        /// keeps that version.
        @Test func aLateAnswerDoesNotUndoANewerPull() async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                try phone.edit(note: "n1") { $0.title = "sent" }
                let inFlight: [TestDevice.Upload] = try phone.upload()
                try await mac.sync()
                try mac.edit(note: "n1") { $0.title = "later" }
                try await mac.sync()
                try await phone.pull()
                try phone.confirm(inFlight)
                try await phone.sync()
                #expect(try server.note("n1")?.title == "later")
                let title: String? = try phone.note("n1")?.title
                #expect(title == "later")
            }
        }

        /// The server refuses an edit that was corrected while the refusal was in flight. The
        /// corrected edit is not refused, and uploads next.
        @Test func aRefusalOfAnOldEditDoesNotBlockTheCorrectedOne() async throws {
            try await Scenarios.play {
                let (server, phone, _): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                server.refuseNextSave(of: "n1", with: .recordTooLarge)
                try phone.edit(note: "n1") { $0.body = "too long" }
                let inFlight: [TestDevice.Upload] = try phone.upload()
                try phone.edit(note: "n1") { $0.body = "ok" }
                try phone.confirm(inFlight)
                try await phone.sync()
                let body: String? = try server.note("n1")?.body
                #expect(body == "ok")
            }
        }

        /// The app edits again while an upload is in flight, and the next push sends that upload
        /// again, as its answer never came. Both answers arrive, the repeated one first; the first changes nothing,
        /// and the newer edit uploads next.
        @Test func answersArrivingInReverseKeepTheLastAcceptedVersion() async throws {
            try await Scenarios.play {
                let (server, phone, _): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                try phone.edit(note: "n1") { $0.title = "First" }
                let first: [TestDevice.Upload] = try phone.upload()
                try await phone.pull()
                try phone.edit(note: "n1") { $0.title = "Second" }
                let second: [TestDevice.Upload] = try phone.upload()
                let keys: [UUID?] = second.map { (upload: TestDevice.Upload) -> UUID? in upload.snapshot.upload }
                #expect(keys == first.map { (upload: TestDevice.Upload) -> UUID? in upload.snapshot.upload })
                try phone.confirm(second)
                let latest: Database.Row = try #require(try phone.row("n1"))
                try phone.confirm(first)
                #expect(try phone.row("n1") == latest)
                try await phone.sync()
                #expect(try server.note("n1")?.title == "Second")
                #expect(try phone.waiting().isEmpty)
            }
        }

        /// Both devices add one like to the same count. The second device's equal change is not
        /// taken for an echo of its own upload, which only an answer confirms, so both count.
        @Test func equalLikesOnTwoDevicesBothCount() async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                try phone.edit(note: "n1") { $0.likes.rawValue += 1 }
                try mac.edit(note: "n1") { $0.likes.rawValue += 1 }
                try await phone.sync()
                try await mac.sync()
                try await phone.sync()
                #expect(try server.note("n1")?.likes.rawValue == 2)
                #expect(try phone.note("n1")?.likes.rawValue == 2)
            }
        }

        /// The server saves a like but its answer is lost, and another like is made here. The next
        /// push sends the lost upload again under its key, the server answers as it did, and only the new like
        /// follows.
        @Test func aLikeAfterALostAnswerCountsOnce() async throws {
            try await Scenarios.play {
                let (server, phone, _): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                try phone.edit(note: "n1") { $0.likes.rawValue += 1 }
                _ = try phone.upload()
                try phone.edit(note: "n1") { $0.likes.rawValue += 1 }
                let saves: Int = server.saves
                try await phone.sync()
                #expect(try server.note("n1")?.likes.rawValue == 2)
                #expect(server.saves == saves + 1)
            }
        }

        /// The lost answer above across a relaunch from the file, which keeps the upload in flight.
        @Test func aLikeAfterALostAnswerAndARelaunchCountsOnce() async throws {
            try await Scenarios.play(iterations: 10) {
                try await Scenarios.onFile { (url: URL) async throws -> Void in
                    let server: TestServer = TestServer()
                    let phone: TestDevice = try TestDevice(server, at: url)
                    try phone.insert(Note(id: "n1", title: "Title", body: "Body"))
                    try await phone.sync()
                    try phone.edit(note: "n1") { $0.likes.rawValue += 1 }
                    _ = try phone.upload()
                    try phone.relaunch()
                    try phone.register()
                    try phone.edit(note: "n1") { $0.likes.rawValue += 1 }
                    try await phone.sync()
                    let likes: Int? = try server.note("n1")?.likes.rawValue
                    #expect(try phone.note("n1")?.likes.rawValue == likes)
                    #expect(likes == 2)
                }
            }
        }

        /// The answer to a like is lost, and another device builds on the saved like before this one hears: the pull
        /// brings only that newer version, which already holds the lost like. It waits beside this device's next
        /// like until the upload is sent again and answered, then merges from what was sent, so no like counts twice.
        @Test func aNewerVersionOverALostAnswerMergesFromWhatWasSent() async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                try phone.edit(note: "n1") { $0.likes.rawValue += 1 }
                _ = try phone.upload()
                try await mac.sync()
                try mac.edit(note: "n1") { $0.likes.rawValue += 1 }
                try await mac.sync()
                try phone.edit(note: "n1") { $0.likes.rawValue += 1 }
                try await phone.pull()
                #expect(try phone.row("n1")?.upload != nil)
                #expect(try phone.note("n1")?.likes.rawValue == 2)
                try await phone.sync()
                try await mac.sync()
                #expect(try server.note("n1")?.likes.rawValue == 3)
                #expect(try phone.note("n1")?.likes.rawValue == 3)
                #expect(try mac.note("n1")?.likes.rawValue == 3)
            }
        }

        /// An upload meets a conflict, and a pull brings the newer version before the answer is received. The version
        /// waits until the answer, then merges from the version before it, as the server never took what was sent.
        @Test func aConflictAnsweredAfterAPullMergesWithThatVersion() async throws {
            try await Scenarios.play {
                let (server, phone, mac): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                try mac.edit(note: "n1") { $0.title = "Mac's title" }
                try await mac.sync()
                try phone.edit(note: "n1") { $0.likes.rawValue += 1 }
                let conflicted: [TestDevice.Upload] = try phone.upload()
                try await phone.pull()
                try phone.confirm(conflicted)
                try await phone.sync()
                let merged: Note = Note(id: "n1", title: "Mac's title", body: "Body", likes: 1)
                #expect(try server.note("n1") == merged)
                #expect(try phone.note("n1") == merged)
            }
        }

        /// An upload's answer arrives after a pull brought a newer version, written by a newer app with a field this
        /// one lacks, over what was sent. The row takes that version whole, unstamped, so the next edit here keeps
        /// the field rather than writing the app's type over it.
        @Test func aNewerVersionTakenAtAnAnswerKeepsAFieldThisAppLacks() async throws {
            try await Scenarios.play {
                let (server, phone, _): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                try phone.register()
                try phone.edit(note: "n1") { $0.title = "Sent" }
                let inFlight: [TestDevice.Upload] = try phone.upload()
                server.write(#"{"id":"n1","title":"Sent","body":"Body","likes":0,"color":"red"}"#, id: "n1")
                try await phone.pull()
                try phone.confirm(inFlight)
                #expect(try phone.row("n1")?.schema == nil)
                try phone.edit(note: "n1") { $0.body = "Edited" }
                try await phone.sync()
                let json: String = try #require(server.json("n1"))
                #expect(json.contains(#""color":"red""#))
                #expect(try server.note("n1")?.body == "Edited")
            }
        }

        /// An upload's answer arrives after a pull brought a version the app must not trust over what was sent: one
        /// naming another note, or with a field this version cannot read. The answer takes it unstamped and settles it
        /// at once: stamped `schemaMismatch`, never shown, and never uploaded over.
        @Test(arguments: [
            #"{"id":"other","title":"Sent","body":"Body","likes":0}"#,
            #"{"id":"n1","title":"Sent","body":"Body","likes":"many"}"#,
        ])
        func anUntrustedVersionTakenAtAnAnswerIsQuarantined(json: String) async throws {
            try await Scenarios.play(variant: json.contains("other") ? "another id" : "unreadable field") {
                let (server, phone, _): (TestServer, TestDevice, TestDevice) = try await Editing.synced()
                try phone.register()
                try phone.edit(note: "n1") { $0.title = "Sent" }
                let inFlight: [TestDevice.Upload] = try phone.upload()
                server.write(json, id: "n1")
                try await phone.pull()
                try phone.confirm(inFlight)
                let row: Database.Row = try #require(try phone.row("n1"))
                #expect(row.schema == nil)
                #expect(row.failure == .schemaMismatch)
                #expect(try phone.note("n1") == nil)
                #expect(try phone.waiting().isEmpty)
            }
        }
    }
}
