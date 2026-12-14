//
//  TrackTagEditorView.swift
//  Cosmos Music Player
//
//  Tag editor for individual tracks: writes title, artist, album, and track
//  number physically into the audio file via TrackTagWriter (TagLib), then
//  re-indexes the file into SQLite and updates the live player if playing.
//

import SwiftUI
import GRDB

struct TrackTagEditorView: View {
    let track: Track

    @Environment(\.dismiss) private var dismiss

    @State private var title: String
    @State private var artistName: String = ""
    @State private var albumTitle: String = ""
    @State private var trackNo: String
    @State private var isSaving = false
    @State private var errorMessage: String?

    init(track: Track) {
        self.track = track
        _title = State(initialValue: track.title)
        _trackNo = State(initialValue: track.trackNo.map(String.init) ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Название", text: $title)
                    TextField("Исполнитель", text: $artistName)
                    TextField("Альбом", text: $albumTitle)
                    TextField("Номер трека", text: $trackNo)
                        .keyboardType(.numberPad)
                } header: {
                    Text("Метаданные трека")
                } footer: {
                    Text("Теги записываются непосредственно в аудиофайл без перекодирования.")
                }
            }
            .scrollContentBackground(.visible)
            .navigationTitle("Изменить теги")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") {
                        dismiss()
                    }
                    .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        save()
                    } label: {
                        if isSaving {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Text("Сохранить")
                                .fontWeight(.semibold)
                        }
                    }
                    .disabled(isSaving || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .alert(
                "Ошибка сохранения",
                isPresented: Binding(
                    get: { errorMessage != nil },
                    set: { if !$0 { errorMessage = nil } }
                )
            ) {
                Button("ОК", role: .cancel) { }
            } message: {
                Text(errorMessage ?? "")
            }
            .task {
                await loadInitialMetadata()
            }
        }
    }

    private func loadInitialMetadata() async {
        let fetchedArtist = try? DatabaseManager.shared.getArtistDisplayName(
            forTrackStableId: track.stableId,
            fallbackArtistId: track.artistId
        )
        let fetchedAlbum: String? = if let albumId = track.albumId {
            try? DatabaseManager.shared.read { db in
                try Album.fetchOne(db, key: albumId)?.title
            }
        } else {
            nil
        }

        if let fetchedArtist, !fetchedArtist.isEmpty {
            artistName = fetchedArtist
        }
        if let fetchedAlbum, !fetchedAlbum.isEmpty {
            albumTitle = fetchedAlbum
        }
    }

    private func save() {
        let trimmedTrackNo = trackNo.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedTrackNo: Int?
        if trimmedTrackNo.isEmpty {
            parsedTrackNo = nil
        } else if let num = Int(trimmedTrackNo), num >= 0 {
            parsedTrackNo = num
        } else {
            errorMessage = TrackTagWriter.WriteError.invalidTrackNumber.localizedDescription
            return
        }

        isSaving = true
        let filePath = track.path
        let newTitle = title
        let newArtist = artistName
        let newAlbum = albumTitle
        let stableId = track.stableId

        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    try TrackTagWriter.writeTags(
                        toPath: filePath,
                        title: newTitle,
                        artist: newArtist,
                        album: newAlbum,
                        trackNumber: parsedTrackNo
                    )
                }.value

                _ = await LibraryIndexer.shared.processExternalFile(
                    URL(fileURLWithPath: filePath),
                    allowExcludedReimport: true
                )

                if let updatedTrack = try? DatabaseManager.shared.getTrack(byStableId: stableId) {
                    PlayerEngine.shared.refreshCurrentTrackMetadata(updatedTrack)
                }

                NotificationCenter.default.post(
                    name: NSNotification.Name("LibraryNeedsRefresh"),
                    object: nil
                )
                isSaving = false
                dismiss()
            } catch {
                isSaving = false
                errorMessage = error.localizedDescription
            }
        }
    }
}
