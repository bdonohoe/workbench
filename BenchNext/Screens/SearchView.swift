import BenchKit
import SwiftUI

/// Sessions, projects, and words inside saved conversations, all from the
/// phone's own copy.
struct SearchView: View {
    @Environment(AppModel.self) private var model
    @Environment(Router.self) private var router
    @Environment(\.companionPalette) private var palette
    @State private var query = ""
    @State private var hits: [AppDatabase.Hit] = []

    var body: some View {
        List {
            if query.isEmpty {
                Text("Search sessions, projects and what was said in conversations saved on this device.")
                    .font(.subheadline).foregroundStyle(palette.inkMuted)
            } else {
                let sessions = model.allSessions.filter { $0.session.title.localizedCaseInsensitiveContains(query) }
                if !sessions.isEmpty {
                    Section("Sessions") {
                        ForEach(sessions.prefix(10)) { ref in
                            Button { router.open(.session(mac: ref.mac, id: ref.id)) } label: {
                                Label { Text(ref.session.title).foregroundStyle(palette.ink) } icon: { StateDot(activity: ref.session.activity) }
                            }
                        }
                    }
                }
                let projects = model.macs.flatMap { mac in mac.snapshot.projects.filter { $0.name.localizedCaseInsensitiveContains(query) }.map { (mac, $0) } }
                if !projects.isEmpty {
                    Section("Projects") {
                        ForEach(projects.prefix(10), id: \.1.id) { mac, project in
                            Button { router.open(.project(mac: mac.id, id: project.id)) } label: {
                                Label(project.name, systemImage: "folder").foregroundStyle(palette.ink)
                            }
                        }
                    }
                }
                if !hits.isEmpty {
                    Section("In conversations") {
                        ForEach(hits) { hit in
                            if let (mac, session, _) = model.session(hit.chat) {
                                Button { router.open(.session(mac: mac.id, id: hit.chat)) } label: {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(session.title).font(.caption.weight(.semibold)).foregroundStyle(palette.inkMuted)
                                        Text(hit.snippet).font(.subheadline).foregroundStyle(palette.ink).lineLimit(3)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .canvas(forest: true)
        .searchable(text: $query, prompt: "Sessions, projects, messages")
        .navigationTitle("Search")
        .task(id: query) {
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            let query = query, database = model.database
            hits = query.count < 2 ? [] : await Task.detached { database.search(query) }.value
        }
    }
}
