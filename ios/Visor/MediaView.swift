import SwiftUI
import VisorCore
import UIKit

struct MediaView: View {
    @ObservedObject var media: MediaModel
    @State private var seconds = 5

    @State private var selecting = false
    @State private var selection: Set<String> = []
    @State private var confirmDelete = false

    private var selected: [Capture] { media.captures.filter { selection.contains($0.handle) } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Button("Photo", systemImage: "camera") { media.photograph() }
                    Button("Video", systemImage: "video") { media.record(seconds: seconds) }
                }.buttonStyle(.bordered).disabled(media.busy)
                Stepper("Video length: \(seconds) s", value: $seconds, in: 1...30).disabled(media.busy)
                Divider()
                HStack {
                    Text("Glasses gallery").font(.headline)
                    Spacer()
                    Button("Refresh") { media.refresh() }.disabled(media.busy)
                }
                transferControls
                if media.busy {
                    if !media.batch.isEmpty { Text(media.batch).font(.caption) }
                    if let progress = media.progress { ProgressView(value: progress) }
                    else { ProgressView() }
                }
                HStack {
                    Text([media.route, media.status].filter { !$0.isEmpty }.joined(separator: " · ")).font(.subheadline).foregroundStyle(.secondary)
                    Spacer()
                    if media.canCancel { Button("Cancel") { media.cancel() } }
                }
                if let file = media.imported {
                    HStack {
                        Button("Save to Photos") { media.saveToPhotos() }.disabled(media.busy)
                        ShareLink(item: file) { Label("Share", systemImage: "square.and.arrow.up") }
                    }.buttonStyle(.bordered)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 110))], spacing: 12) {
                    ForEach(media.captures, id: \.handle) { item in
                        VStack(alignment: .leading) {
                            Button {
                                if selecting {
                                    if !selection.insert(item.handle).inserted { selection.remove(item.handle) }
                                } else { media.load(item) }
                            } label: {
                                VStack(alignment: .leading) {
                                    thumbnail(item).overlay(alignment: .topLeading) {
                                        if selecting {
                                            Image(systemName: selection.contains(item.handle) ? "checkmark.circle.fill" : "circle")
                                                .symbolRenderingMode(.palette).foregroundStyle(.white, .blue)
                                                .padding(4).background(.thinMaterial, in: Circle())
                                        }
                                    }
                                    Text(selecting ? (item.isVideo ? "Video" : "Photo") : (item.isVideo ? "Import video" : "Import photo")).font(.subheadline)
                                    if let ms = item.takenAtMillis {
                                        Text(Date(timeIntervalSince1970: Double(ms) / 1000).formatted(date: .abbreviated, time: .shortened))
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            if media.previewURL(item) == nil, item.preview != nil {
                                Button("Load preview") { media.preview(item) }.font(.caption)
                            }
                        }
                    }
                }.disabled(media.busy)
            }.padding()
        }
        .navigationTitle("Photos and videos")
        .onAppear { if media.captures.isEmpty { media.refresh() } }
    }

    @ViewBuilder
    private var transferControls: some View {
        Toggle("Import over Wi-Fi when available", isOn: $media.prefersWifi)
            .disabled(media.busy)
        if media.prefersWifi && media.wifiPath == nil {
            DisclosureGroup("Use a different Wi-Fi network") {
                TextField("Network or Personal Hotspot name", text: $media.wifiName)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField("Wi-Fi password", text: $media.wifiPassword)
                Text("Leave blank to use your saved Personal Hotspot. For this session only, you can enter the Wi-Fi network your iPhone is on.").font(.caption)
            }.disabled(media.busy)
        }
        if !media.captures.isEmpty {
            HStack {
                Button(selecting ? "Done" : "Select") { selecting.toggle(); selection.removeAll() }
                Spacer()
                Button("Save all to Photos") { media.importCaptures(media.captures, save: true) }
            }.disabled(media.busy)
        }
        if selecting {
            HStack {
                Button("Import selected (\(selected.count))") { media.importCaptures(selected) }
                Spacer()
                Button("Delete", role: .destructive) { confirmDelete = true }
            }.disabled(media.busy || selected.isEmpty)
            .confirmationDialog("Delete \(selected.count) from the glasses?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete from glasses", role: .destructive) {
                    media.deleteFromGlasses(selected.map(\.handle))
                    selection.removeAll()
                }
                Button("Cancel", role: .cancel) {}
            } message: { Text("This permanently removes the selected originals from the glasses.") }
        }
    }

    @ViewBuilder
    private func thumbnail(_ item: Capture) -> some View {
        if let url = media.previewURL(item), let image = UIImage(contentsOfFile: url.path) {
            Image(uiImage: image).resizable().scaledToFill()
                .frame(maxWidth: .infinity, minHeight: 110, maxHeight: 110).clipped()
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(alignment: .bottomTrailing) { if item.isVideo { Image(systemName: "play.circle.fill").foregroundStyle(.white).padding(4) } }
        } else {
            Image(systemName: item.isVideo ? "film" : "photo")
                .frame(maxWidth: .infinity, minHeight: 90)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
        }
    }
}
