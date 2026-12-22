import AppKit
import SwiftUI

struct RecordingLibraryView: View {
    @EnvironmentObject private var capture: CaptureController
    @Environment(\.dismiss) private var dismiss
    @State private var selectedURL: URL?
    @State private var renamedText = ""
    @State private var message = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("作品库").font(.title2.weight(.bold))
                    Text(capture.outputDirectory.path)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Button("完成") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(18)
            Divider()
            if capture.libraryRecordings.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "film.stack").font(.largeTitle)
                    Text("还没有作品").font(.headline)
                    Text("完成一次录制后会显示在这里。").font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $selectedURL) {
                    ForEach(capture.libraryRecordings, id: \.self) { url in
                        RecordingLibraryRow(url: url)
                            .tag(url)
                            .onTapGesture(count: 2) { capture.openRecentRecording(url) }
                    }
                }
                .onChange(of: selectedURL) { url in
                    guard let url else { return }
                    renamedText = url.deletingPathExtension().lastPathComponent
                    message = ""
                }
            }
            Divider()
            HStack(spacing: 10) {
                TextField("选择作品后输入新名称", text: $renamedText)
                    .textFieldStyle(.roundedBorder)
                    .disabled(selectedURL == nil)
                Button("打开") {
                    if let selectedURL { capture.openRecentRecording(selectedURL) }
                }
                .disabled(selectedURL == nil)
                Button("重命名") {
                    guard let selectedURL else { return }
                    do {
                        let newURL = try capture.renameRecording(selectedURL, to: renamedText)
                        self.selectedURL = newURL
                        message = "已重命名为 \(newURL.lastPathComponent)"
                    } catch {
                        message = "重命名失败：\(error.localizedDescription)"
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(selectedURL == nil || renamedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(16)
            if !message.isEmpty {
                Text(message).font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 18).padding(.bottom, 12)
            }
        }
        .frame(minWidth: 680, minHeight: 480)
        .onAppear { capture.refreshRecentRecordings() }
    }
}

private struct RecordingLibraryRow: View {
    let url: URL

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: iconName)
                .font(.title3).foregroundStyle(.blue).frame(width: 32)
            VStack(alignment: .leading, spacing: 3) {
                Text(url.lastPathComponent).font(.headline).lineLimit(1)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Text(byteText).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
        .padding(.vertical, 5)
    }

    private var iconName: String {
        switch url.pathExtension.lowercased() {
        case "m4a": return "waveform"
        case "mp4": return "film"
        default: return "video"
        }
    }

    private var detail: String {
        let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return "\(url.pathExtension.uppercased()) · \(formatter.string(from: date))"
    }

    private var byteText: String {
        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}
