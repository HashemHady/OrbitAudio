import SwiftUI

struct LibraryPanel:View {
    @ObservedObject var m:Studio
    @State private var selected = ""
    @State private var newName = ""
    @State private var query = ""
    @State private var destination = ""
    @State private var part = SceneFile.Part.full
    @State private var amount = 0.0
    @State private var issue = ""
    private var matches:[String] {
        m.saved.keys.filter { n in
            let a = m.library[n] ?? SceneNotes()
            return query.isEmpty || [n,a.folder,a.tags,a.notes].joined(separator:" ").localizedCaseInsensitiveContains(query)
        }.sorted { x,y in
            let a = m.library[x]?.favorite ?? false, b = m.library[y]?.favorite ?? false
            return a == b ? x < y : a
        }
    }
    private func field<T>(_ key:WritableKeyPath<SceneNotes,T>) -> Binding<T> {
        let name = selected
        return Binding(get:{ (m.library[name] ?? SceneNotes())[keyPath:key] },set:{ value in
            guard m.saved[name] != nil else { return }
            var entry = m.library[name] ?? SceneNotes(); entry[keyPath:key] = value; m.library[name] = entry
        })
    }
    private func transfer(_ exporting:Bool) {
        do {
            if exporting {
                let panel = NSSavePanel(); panel.nameFieldStringValue = "Orbit.scene"
                guard panel.runModal() == .OK, let url = panel.url else { return }
                let data = try SceneFile(scene:m.state).encode()
                try data.write(to:url,options:.atomic)
                guard try Data(contentsOf:url)==data else { throw SceneFile.Problem.invalid }
            } else {
                let panel = NSOpenPanel(); panel.allowsMultipleSelection = false
                guard panel.runModal() == .OK, let url = panel.url else { return }
                guard (try url.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? Int.max)<=8388608 else { throw SceneFile.Problem.invalid }
                m.state = try SceneFile.decode(Data(contentsOf:url),into:m.state,part:part)
            }
            issue = ""
        } catch { issue = error.localizedDescription }
    }
    var body:some View {
        Section("Scene library") {
            Toggle("Pin current sound · ignore app and device triggers",isOn:$m.pin).keyboardShortcut("k",modifiers:[.command,.shift])
            HStack {
                Button("Export current…") { transfer(true) }
                Picker("Import",selection:$part) { ForEach(SceneFile.Part.allCases,id:\.self){Text($0.rawValue).tag($0)} }
                Button("Choose scene…") { transfer(false) }
            }
            Text("Native scenes embed IR samples. Device triggers stay local. APO only carries supported EQ settings.").font(.caption)
            TextField("Search name, folder, tags or notes",text:$query)
            Picker("Edit preset",selection:$selected) {
                Text("Choose…").tag("")
                ForEach(matches,id:\.self) { n in Text((m.library[n]?.favorite == true ? "★ " : "")+n).tag(n) }
            }
            if let source = m.saved[selected] {
                HStack {
                    Toggle("Favorite",isOn:field(\.favorite))
                    TextField("New name",text:$newName)
                    Button("Rename") { let old = selected; m.renameScene(old,newName); if m.saved[old] == nil { selected = newName; newName = "" } }
                }
                TextField("Folder",text:field(\.folder)); TextField("Tags",text:field(\.tags)); TextField("Notes",text:field(\.notes))
                HStack {
                    Button("Save current as new version") { m.saveScene(selected) }
                    Menu("Recall earlier version") {
                        ForEach(Array((m.library[selected]?.versions ?? []).enumerated()),id:\.offset) { i,scene in Button("\(i+1) back") { m.state = scene } }
                    }.disabled(m.library[selected]?.versions.isEmpty != false)
                }
                Picker("Morph toward",selection:$destination) {
                    Text("Choose compatible preset…").tag("")
                    ForEach(m.saved.keys.sorted(),id:\.self){ Text($0).tag($0) }
                }
                if let target = m.saved[destination] {
                    Slider(value:$amount,in:0...1,step:0.01) { Text("Morph") }.onChange(of:amount) { _,t in
                        do { m.state = try SceneFile.morph(source,target,t); issue = "" } catch { issue = error.localizedDescription }
                    }
                }
            }
            if !issue.isEmpty { Label(issue,systemImage:"exclamationmark.triangle").foregroundStyle(.white) }
        }
    }
}