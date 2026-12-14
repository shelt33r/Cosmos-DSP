//
//  LyricsEditorView.swift
//  Cosmos Music Player
//
//  Offline .lrc editor with live playback timestamp insertion,
//  0.1s batch timestamp shifting, and .lrc file import.
//

import SwiftUI
import UniformTypeIdentifiers

struct LyricsEditorView: View {
    let track: Track

    @Environment(\.dismiss) private var dismiss
    @State private var text: String = ""
    @State private var isLoading = true
    @State private var showLRCImporter = false
    @State private var errorMessage: String?

    private static let lrcContentTypes: [UTType] = [
        UTType(filenameExtension: "lrc") ?? .plainText,
        .text
    ]

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                toolbarStrip

                Divider()

                if let errorMessage {
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                }

                if isLoading {
                    Spacer()
                    ProgressView()
                    Spacer()
                } else {
                    TextEditor(text: $text)
                        .font(.system(.body, design: .monospaced))
                        .scrollContentBackground(.visible)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                }
            }
            .navigationTitle("Редактор .lrc")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Сохранить") {
                        saveLyrics()
                    }
                    .fontWeight(.semibold)
                }
            }
            .fileImporter(
                isPresented: $showLRCImporter,
                allowedContentTypes: Self.lrcContentTypes,
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    if let url = urls.first {
                        importLRCFile(from: url)
                    }
                case .failure(let error):
                    errorMessage = error.localizedDescription
                }
            }
            .task {
                text = await LyricsFileManager.loadEditableLyrics(for: track)
                isLoading = false
            }
        }
    }

    private var toolbarStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Button {
                    insertCurrentTimestamp()
                } label: {
                    Label("Вставить таймкод", systemImage: "clock.badge.plus")
                }

                Button {
                    text = LyricsFileManager.shiftTimestamps(in: text, by: -0.1)
                } label: {
                    Label("Сдвиг -0.1с", systemImage: "minus.circle")
                }

                Button {
                    text = LyricsFileManager.shiftTimestamps(in: text, by: 0.1)
                } label: {
                    Label("Сдвиг +0.1с", systemImage: "plus.circle")
                }

                Button {
                    showLRCImporter = true
                } label: {
                    Label("Импорт .lrc", systemImage: "doc.badge.plus")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
    }

    private func insertCurrentTimestamp() {
        let stamp = LyricsFileManager.formatTimestamp(PlayerEngine.shared.playbackTime)
        if text.isEmpty {
            text = "\(stamp) "
        } else if text.hasSuffix("\n") {
            text += "\(stamp) "
        } else {
            text += "\n\(stamp) "
        }
    }

    private func importLRCFile(from url: URL) {
        let hasScope = url.startAccessingSecurityScopedResource()
        defer {
            if hasScope {
                url.stopAccessingSecurityScopedResource()
            }
        }

        do {
            let data = try Data(contentsOf: url)
            if let decoded = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16) {
                text = decoded
                errorMessage = nil
            } else {
                errorMessage = "Не удалось прочитать кодировку файла .lrc."
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func saveLyrics() {
        do {
            try LyricsFileManager.saveLRC(text, for: track)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
