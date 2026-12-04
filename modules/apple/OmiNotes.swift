import Foundation

#if os(iOS)
import Network
import Speech
import UIKit

final class OmiNotes: ExactModule {
    private let file: LibraryFile
    private let speech = LocalSpeech()
    private var library: Library?
    private var pendant: Pendant?
    private var receiver: Receiver?
    private var captureError = ""
    private var syncError = ""
    private var phase = "idle"
    private var clip: ClipAudio?
    private var clipDate: Date?
    private var deadline = 0.0
    private var recognitionID: UUID?
    private var captureTimer: ExactTicket?
    private var speechTimer: ExactTicket?
    private var searchTimer: ExactTicket?
    private var retryTimer: ExactTicket?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var delivering: UUID?
    private var pairing = false
    private var path: NWPathMonitor?
    private var foreground: NSObjectProtocol?
    private var ended = false
    private var lastButton = -Double.infinity

    required init(context: ExactModuleContext) {
        file = LibraryFile(in: context.data)
        super.init(context: context)
        #if !targetEnvironment(simulator)
        if !context.agent { load() }
        #endif
    }

    private func load() {
        guard library == nil else { return }
        do {
            let loaded = try file.read()
            library = loaded
            captureError = ""

            let pendant = Pendant(preferred: loaded.pendant)
            self.pendant = pendant
            pendant.changed = { [weak self] in self?.changed() }
            pendant.lost = { [weak self] in self?.interrupted() }
            pendant.receivedAudio = { [weak self] in self?.receive($0) }
            pendant.tapped = { [weak self] in self?.buttonTapped() }
            pendant.audioFailed = { [weak self] in self?.captureFailed("Couldn’t subscribe to Omi audio. Try starting again.") }
            if loaded.pendant != nil { pendant.initialize() }
            do { receiver = try Receiver.load() }
            catch { syncError = error.localizedDescription }
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self] path in
                if path.status == .satisfied { DispatchQueue.main.async { self?.deliver() } }
            }
            monitor.start(queue: DispatchQueue(label: "omi-notes.network"))
            path = monitor
            foreground = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification,
                object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                if self.phase == "recording", ProcessInfo.processInfo.systemUptime >= self.deadline { self.finishClip() }
                if self.phase == "retry", self.captureError == Self.unlockMessage { self.transcribe() }
                self.deliver()
            }
            deliver()
        } catch {
            captureError = "Couldn’t open the local inbox. Unlock the iPhone and try again."
        }
    }

    override func destroy() {
        ended = true
        if let foreground { NotificationCenter.default.removeObserver(foreground) }
        path?.cancel()
        searchTimer?.stop()
        captureTimer?.stop()
        speechTimer?.stop()
        retryTimer?.stop()
        speech.cancel()
        pendant?.stopAudio()
        endBackgroundTask()
    }

    private func changed() {
        if !ended { context.changed("omi") }
    }

    private func update(_ change: (inout Library) throws -> Void) throws {
        guard var next = library else { throw OmiError("The local inbox is unavailable.") }
        try change(&next)
        try file.write(next)
        library = next
    }

    private func snapshot() -> [String: Any] {
        let unavailable: String
        #if targetEnvironment(simulator)
        unavailable = "Connect an Omi pendant using a physical iPhone."
        #else
        unavailable = context.agent ? "Connect an Omi pendant using a physical iPhone." : captureError
        #endif
        return [
            "connection": pendant?.connection ?? (captureError.isEmpty ? "Unavailable" : "Inbox unavailable"),
            "device": pendant?.name ?? "",
            "codec": pendant?.codecLabel ?? "",
            "candidates": pendant?.discovered ?? [],
            "buttonReady": pendant?.buttonReady ?? false,
            "armed": library?.armed ?? false,
            "phase": phase,
            "draft": library?.draft?.text ?? "",
            "captureError": unavailable,
            "notes": library?.notes.map(\.snapshot) ?? [],
            "receiver": receiver?.url.host ?? "",
            "syncError": syncError,
            "syncing": delivering != nil || pairing,
            "queued": library?.notes.filter { $0.delivery == .queued }.count ?? 0
        ]
    }

    override func later(_ request: [String: Any], reply: ExactReply) {
        let command = request["command"] as? String ?? ""
        let value = request["value"] as? String ?? ""
        if command == "snapshot" { reply.send(snapshot()); return }
        do {
            switch command {
            case "refresh":
                load()
            case "connect":
                guard let pendant else { throw OmiError("Bluetooth is unavailable on this device.") }
                captureError = ""
                pendant.find()
                searchTimer?.stop()
                searchTimer = context.after(12_000) { [weak self] in self?.pendant?.endSearch() }
            case "select":
                guard let pendant, let id = UUID(uuidString: value) else { throw OmiError("Choose a nearby pendant.") }
                try pendant.select(id) {
                    try update { $0.pendant = id; $0.armed = false }
                }
                searchTimer?.stop()
            case "openSettings":
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            case "disconnect":
                try update { $0.pendant = nil; $0.armed = false }
                interrupted()
                pendant?.disconnect()
            case "arm", "start":
                if command == "arm", value == "off" {
                    try update { $0.armed = false }
                } else {
                    authorize(command, reply: reply)
                    return
                }
            case "stop":
                guard phase == "recording" else { throw OmiError("There’s no active capture.") }
                finishClip()
            case "retry":
                guard phase == "retry" else { throw OmiError("There’s no clip to retry.") }
                transcribe()
            case "clearClip":
                guard phase == "retry" else { throw OmiError("There’s no clip to discard.") }
                clearClip()
                captureError = ""
            case "save":
                let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty, text.utf8.count <= 32_768 else { throw OmiError("Enter a transcript under 32 KB.") }
                try update {
                    guard let draft = $0.draft else { throw OmiError("There’s no draft to save.") }
                    $0.notes.insert(SavedNote(id: draft.id, createdAt: draft.createdAt, text: text), at: 0)
                    $0.draft = nil
                }
                captureError = ""
            case "discard":
                try update { $0.draft = nil }
                captureError = ""
            case "delete", "send", "cancelSend":
                try changeNote(command, id: value)
            case "pair":
                let candidate = try Receiver(address: value, fingerprint: request["fingerprint"] as? String ?? "",
                                             token: request["token"] as? String ?? "")
                try pair(candidate, reply: reply)
                return
            case "unpair":
                guard delivering == nil, !pairing else { throw OmiError("Wait for the current delivery to finish.") }
                try Receiver.store(nil)
                receiver = nil
                syncError = ""
            case "sync":
                guard receiver != nil else { throw OmiError("Pair the Mac receiver in Settings first.") }
                deliver()
            default:
                throw OmiError("Unknown action.")
            }
            changed()
            reply.send(["error": ""])
        } catch {
            reply.send(["error": error.localizedDescription])
        }
    }

    private func authorize(_ command: String, reply: ExactReply) {
        guard let pendant, pendant.connection == "Connected" else {
            reply.send(["error": "Connect your Omi pendant first."])
            return
        }
        if let reason = speech.unavailableReason { reply.send(["error": reason]); return }
        let finish: (SFSpeechRecognizerAuthorizationStatus) -> Void = { [weak self] authorization in
            guard let self, !self.ended else { reply.fail("Omi Notes closed."); return }
            guard authorization == .authorized else {
                reply.send(["error": "Allow Speech Recognition for Omi Notes in iPhone Settings."])
                return
            }
            do {
                if command == "arm" {
                    guard self.pendant?.buttonReady == true else { throw OmiError("This pendant’s button isn’t ready.") }
                    try self.update { $0.armed = true }
                } else {
                    try self.startClip()
                }
                self.changed()
                reply.send(["error": ""])
            } catch { reply.send(["error": error.localizedDescription]) }
        }
        if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
            SFSpeechRecognizer.requestAuthorization { authorization in
                DispatchQueue.main.async { finish(authorization) }
            }
        } else {
            finish(SFSpeechRecognizer.authorizationStatus())
        }
    }

    private func buttonTapped() {
        let now = ProcessInfo.processInfo.systemUptime
        guard library?.armed == true, pendant?.connection == "Connected",
              SFSpeechRecognizer.authorizationStatus() == .authorized, now - lastButton > 0.7 else { return }
        lastButton = now
        if phase == "recording" { finishClip(); return }
        guard phase == "idle", library?.draft == nil else { return }
        do { try startClip() } catch {
            captureError = error.localizedDescription
            changed()
        }
    }

    private func startClip() throws {
        guard library != nil, library?.draft == nil, phase == "idle" else {
            throw OmiError("Finish reviewing the current clip before starting another.")
        }
        guard let pendant, let codec = pendant.codec, let audio = ClipAudio(codec: codec) else {
            throw OmiError("The pendant’s codec isn’t ready.")
        }
        try pendant.startAudio()
        captureError = ""
        clip = audio
        clipDate = Date()
        phase = "recording"
        deadline = ProcessInfo.processInfo.systemUptime + 30
        captureTimer = context.after(30_000) { [weak self] in self?.finishClip() }
    }

    private func receive(_ bytes: Data) {
        guard phase == "recording", let clip else { return }
        if ProcessInfo.processInfo.systemUptime >= deadline { finishClip(); return }
        clip.append(bytes)
        if clip.samples.count >= ClipAudio.limit { finishClip() }
    }

    private func interrupted() {
        guard phase == "recording" else { return }
        captureFailed("The pendant disconnected during capture. Reconnect and start a new clip.")
    }

    private func captureFailed(_ message: String) {
        guard phase == "recording" else { return }
        pendant?.stopAudio()
        clearClip()
        captureError = message
        changed()
    }

    private func finishClip() {
        guard phase == "recording", let clip else { return }
        pendant?.stopAudio()
        captureTimer?.stop()
        clip.flush()
        guard clip.samples.count >= ClipAudio.sampleRate / 2 else {
            captureFailed("No usable audio arrived. Check that the pendant microphone is active and try again.")
            return
        }
        transcribe()
    }

    private static let unlockMessage = "Unlock the iPhone to finish transcribing this clip."

    private func transcribe() {
        guard let clip, let date = clipDate else { return }
        let id = UUID()
        recognitionID = id
        phase = "processing"
        captureError = ""
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Transcribe Omi clip") { [weak self] in
            self?.speechFailed(id, Self.unlockMessage)
        }
        speechTimer = context.after(30_000) { [weak self] in
            self?.speechFailed(id, "Transcription timed out. Try again.")
        }
        changed()
        do {
            try speech.transcribe(clip.samples) { [weak self] result in
                guard let self, self.recognitionID == id else { return }
                switch result {
                case .success(let text) where !text.isEmpty:
                    do {
                        try self.update { $0.draft = DraftNote(id: id, createdAt: date, text: text) }
                        self.captureError = clip.hasGaps ? "Some audio packets were missed. Check the transcript before saving." : ""
                        self.clearClip()
                        self.changed()
                    } catch { self.speechFailed(id, "Couldn’t save the draft. Try again.") }
                case .success:
                    self.clearClip()
                    self.captureError = "No words were recognized. Try a new clip."
                    self.changed()
                case .failure:
                    let message = UIApplication.shared.applicationState == .active
                        ? "On-device transcription couldn’t finish. Try again or discard the clip." : Self.unlockMessage
                    self.speechFailed(id, message)
                }
            }
        } catch {
            speechFailed(id, UIApplication.shared.applicationState == .active ? error.localizedDescription : Self.unlockMessage)
        }
    }

    private func speechFailed(_ id: UUID, _ message: String) {
        guard recognitionID == id else { return }
        stopSpeech()
        phase = "retry"
        captureError = message
        changed()
    }

    private func endBackgroundTask() {
        if backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
    }

    private func stopSpeech() {
        recognitionID = nil
        speechTimer?.stop()
        speech.cancel()
        endBackgroundTask()
    }

    private func clearClip() {
        stopSpeech()
        captureTimer?.stop()
        clip = nil
        clipDate = nil
        phase = "idle"
    }

    private func changeNote(_ command: String, id value: String) throws {
        guard let id = UUID(uuidString: value), delivering != id else {
            throw OmiError("Wait for this note’s delivery to finish.")
        }
        try update {
            guard let index = $0.notes.firstIndex(where: { $0.id == id }) else { throw OmiError("This note was removed.") }
            switch command {
            case "delete":
                $0.notes.remove(at: index)
            case "cancelSend":
                guard $0.notes[index].delivery == .queued else { return }
                $0.notes[index].delivery = .local
                $0.notes[index].destination = nil
            default:
                guard let receiver else { throw OmiError("Pair the Mac receiver in Settings first.") }
                guard $0.notes[index].delivery == .local else { return }
                $0.notes[index].delivery = .queued
                $0.notes[index].destination = receiver.fingerprint
            }
        }
        if command == "send" { deliver() }
    }

    private func pair(_ candidate: Receiver, reply: ExactReply) throws {
        guard library != nil else { throw OmiError("The local inbox is unavailable.") }
        guard delivering == nil, !pairing else { throw OmiError("Wait for the current delivery to finish.") }
        pairing = true
        changed()
        PinnedSession.send(candidate.request("health"), receiver: candidate) { [weak self] status in
            guard let self, !self.ended else { reply.fail("Omi Notes closed."); return }
            self.pairing = false
            do {
                guard status == 204 else {
                    throw OmiError(status == 401 ? "The pairing key was rejected." :
                        "Couldn’t verify the receiver. Check the home network, address and certificate fingerprint.")
                }
                try Receiver.store(candidate)
                self.receiver = candidate
                self.syncError = ""
                self.deliver()
                reply.send(["error": ""])
            } catch { reply.send(["error": error.localizedDescription]) }
            self.changed()
        }
    }

    private func deliver() {
        guard !ended, !pairing, delivering == nil, let receiver,
              let notes = library?.notes, notes.contains(where: { $0.delivery == .queued }) else { return }
        guard let note = notes.last(where: { $0.delivery == .queued && $0.destination == receiver.fingerprint }) else {
            syncError = "These notes are queued for a different receiver. Cancel delivery to choose this Mac."
            changed()
            return
        }
        retryTimer?.stop()
        delivering = note.id
        syncError = ""
        changed()
        let id = note.id.uuidString.lowercased()
        PinnedSession.send(receiver.request("notes/\(id)", note: note), receiver: receiver) { [weak self] status in
            guard let self, !self.ended else { return }
            self.delivering = nil
            switch status {
            case 200, 201:
                do {
                    try self.update {
                        if let index = $0.notes.firstIndex(where: { $0.id == note.id }) {
                            $0.notes[index].delivery = .sent
                        }
                    }
                    self.deliver()
                } catch { self.syncError = "The Mac received the note. Retry to confirm it in the iPhone inbox." }
            case 401:
                self.syncError = "The Mac rejected the pairing key. Pair the receiver again."
            case 409:
                self.syncError = "The Mac already has a different note with this ID."
            default:
                self.syncError = "The Mac couldn’t be reached. Delivery stays queued."
                self.retryTimer = self.context.after(30_000) { [weak self] in self?.deliver() }
            }
            self.changed()
        }
    }
}

let exactModule: ExactModule.Type = OmiNotes.self
#else
let exactModule: ExactModule.Type = ExactModule.self
#endif
