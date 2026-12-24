import SwiftUI
import UniformTypeIdentifiers

struct ShareSettings: View {
    @State private var share = FileShare.current
    @State private var picking = false
    @State private var folder = false
    @State private var problem: String?

    var body: some View {
        Form {
            Section {
                if let share {
                    Label(share.name, systemImage: "doc")
                    Toggle("Allow Mac edits", isOn: Binding(get: { share.writable }, set: { value in
                        self.share?.writable = value
                        FileShare.current = self.share
                    }))
                    Button("Stop Sharing", role: .destructive) {
                        FileShare.current = nil
                        self.share = nil
                    }
                } else {
                    Button("Choose File") { folder = false; picking = true }
                    Button("Choose Folder") { folder = true; picking = true }
                }
                if let problem { Text(problem).foregroundStyle(.red) }
            } header: {
                Text("Share from iPhone")
            } footer: {
                Text("Available to apps running under your Mac account during Video and Trackpad sessions. Choose a downloaded item in Files. A shared folder includes its subfolders. Edits overwrite bytes in place.")
            }
            Section("Browse from iPhone") {
                Text("Choose File Sharing in the Mac helper menu. While connected, tap the sliders, then Mac Files.")
            }
        }
        .navigationTitle("File Sharing")
        .fileImporter(isPresented: $picking, allowedContentTypes: folder ? [.folder] : [.item]) { result in
            do {
                share = try FileShare(result.get())
                FileShare.current = share
                problem = nil
            } catch { problem = error.localizedDescription }
        }
    }
}

struct MacFilesView: View {
    let link: FileLink
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            MacItem(link: link, path: "")
                .toolbar { Button("Done") { dismiss() } }
        }
    }
}

private struct MacItem: View {
    let link: FileLink
    let path: String
    @State private var info: FileReply?
    /// The bytes shown, when this is a file.
    @State private var page: Data?
    @State private var offset = "0"
    @State private var loaded: Int64 = 0
    @State private var draft = ""
    @State private var binary = false
    @State private var busy = false
    @State private var problem: String?
    @State private var confirm = false

    private var patch: Data? {
        if !binary { return Data(draft.utf8) }
        let hex = draft.filter { !$0.isWhitespace }
        guard hex.allSatisfy(\.isHexDigit), hex.count.isMultiple(of: 2) else { return nil }
        var data = Data()
        var rest = hex[...]
        while !rest.isEmpty {
            guard let byte = UInt8(rest.prefix(2), radix: 16) else { return nil }
            data.append(byte)
            rest = rest.dropFirst(2)
        }
        return data
    }

    var body: some View {
        List {
            if let problem { Text(problem).foregroundStyle(.red) }
            if let info, let entries = info.entries {
                if entries.isEmpty { Text("Empty folder").foregroundStyle(.secondary) }
                ForEach(entries, id: \.self) { item in
                    let folder = item.hasSuffix("/")
                    let name = folder ? String(item.dropLast()) : item
                    NavigationLink {
                        MacItem(link: link, path: path.isEmpty ? name : path + "/" + name)
                    } label: {
                        Label(name, systemImage: folder ? "folder" : "doc")
                    }
                }
                if let next = info.next {
                    Button("More") { list(next, version: info.version) }
                }
            } else if let info, let data = page {
                Section {
                    Text("\(info.size ?? 0) bytes · \(info.writable == true ? "Editable" : "Read-only")")
                    HStack {
                        TextField("Byte offset", text: $offset).keyboardType(.numberPad)
                        Button("Go") { read(Int64(offset) ?? -1) }
                    }
                    HStack {
                        Button("Previous") { read(max(0, loaded - 4096)) }.disabled(loaded == 0)
                        Spacer()
                        Button("Next") { read(loaded + Int64(data.count)) }
                            .disabled(loaded + Int64(data.count) >= (info.size ?? 0))
                    }.buttonStyle(.borderless)
                }
                Section {
                    TextEditor(text: $draft)
                        .font(.system(.footnote, design: .monospaced))
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .frame(minHeight: 240).disabled(info.writable != true)
                    if info.writable == true {
                        Button("Overwrite \(data.count) bytes") { confirm = true }
                            .disabled(patch?.count != data.count || patch == data)
                            .confirmationDialog("Overwrite the original at byte \(loaded)?", isPresented: $confirm) {
                                Button("Overwrite", role: .destructive) { save() }
                            }
                    }
                } header: {
                    Text("\(binary ? "Hex" : "UTF-8") · \(data.count) bytes at \(loaded)")
                } footer: {
                    Text("Keep the same byte count. Moving to another range or refreshing discards edits.")
                }
            }
            if busy { ProgressView() }
        }
        .disabled(busy)
        .navigationTitle(info?.name ?? "Mac Files")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { Button("Refresh", systemImage: "arrow.clockwise") { refresh() }.disabled(busy) }
        .onAppear { if info == nil { refresh() } }
    }

    private func run(_ request: FileRequest, body: Data = Data(), then: @escaping (FileReply, Data) -> Void) {
        busy = true
        problem = nil
        link.fetch(request, body: body) { reply, data in
            busy = false
            if let error = reply.error { problem = error } else { then(reply, data) }
        }
    }

    private func refresh() {
        run(FileRequest(op: .stat, path: path)) { reply, _ in
            if reply.directory == true { list(0, version: reply.version) }
            else { read(loaded) }
        }
    }

    private func list(_ start: Int64, version: String?) {
        run(FileRequest(op: .list, path: path, version: version, offset: start)) { reply, _ in
            var listing = reply
            if start > 0 { listing.entries = (info?.entries ?? []) + (reply.entries ?? []) }
            info = listing
            page = nil
        }
    }

    private func read(_ start: Int64) {
        guard start >= 0 else { problem = "Enter a byte offset."; return }
        run(FileRequest(op: .read, path: path, ranges: [[start, 4096]])) { reply, data in
            if data.isEmpty && start > 0 {
                problem = "Offset is past the last byte."
                return
            }
            loaded = start
            offset = String(start)
            info = reply
            page = data
            let text = String(data: data, encoding: .utf8)
            binary = text == nil || data.contains(0)
            draft = binary ? data.map { String(format: "%02x", $0) }.joined(separator: " ") : text ?? ""
        }
    }

    private func save() {
        guard let patch else { return }
        run(FileRequest(op: .write, path: path, version: info?.version, offset: loaded, count: patch.count),
            body: patch) { _, _ in
            read(loaded)
        }
    }
}
