import SwiftUI
import VisorCore
import UIKit

struct MediaView: View {
    @ObservedObject var media: MediaModel
    @State private var seconds = 5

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
                if media.busy {
                    if let progress = media.progress { ProgressView(value: progress) }
                    else { ProgressView() }
                }
                HStack {
                    Text(media.status).font(.subheadline).foregroundStyle(.secondary)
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
                            Button { media.load(item) } label: {
                                VStack(alignment: .leading) {
                                    thumbnail(item)
                                    Text(item.isVideo ? "Import video" : "Import photo").font(.subheadline)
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
