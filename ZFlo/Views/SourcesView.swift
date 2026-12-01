import SwiftUI

/// 片源管理：订阅源列表 + 添加/刷新/翻页
struct SourcesView: View {
    @State private var sources: [SourceItem] = []
    @State private var refreshing = false
    @State private var showingAdd = false
    @State private var refreshProgress: (current: Int, total: Int)?

    var body: some View {
        NavigationStack {
            List {
                ForEach(sources, id: \.id) { source in
                    SourceRow(source: source)
                        .swipeActions(edge: .trailing) {
                            Button("删除", role: .destructive) {
                                SourceService.shared.deleteSource(id: source.id)
                                reload()
                            }
                            Button("刷新") {
                                Task { await refreshOne(source) }
                            }
                        }
                }
            }
            .listStyle(.insetGrouped)
            .overlay {
                if sources.isEmpty {
                    EmptyStateView(icon: "antenna.radiowaves.left.and.right",
                                   title: "添加片源",
                                   subtitle: "支持采集接口（苹果CMS）、M3U/TXT 直播源",
                                   actionTitle: "添加源") { showingAdd = true }
                }
            }
            .navigationTitle("片源")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 16) {
                        if refreshing {
                            ProgressView()
                        }
                        Button { Task { await refreshAll() } } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        Button { showingAdd = true } label: {
                            Image(systemName: "plus")
                        }
                    }
                }
            }
        }
        .sheet(isPresented: $showingAdd) {
            AddSourceSheet { source in
                Database.shared.upsertSource(source)
                reload()
                Task { await SourceService.shared.refresh(source: source) }
            }
        }
        .onAppear(perform: reload)
    }

    private func reload() {
        sources = Database.shared.allSources()
    }

    private func refreshOne(_ source: SourceItem) async {
        _ = await SourceService.shared.refresh(source: source)
        reload()
    }

    private func refreshAll() async {
        refreshing = true
        await SourceService.shared.refreshAll()
        refreshing = false
        reload()
    }
}

struct SourceRow: View {
    let source: SourceItem

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: statusIcon)
                .foregroundColor(statusColor)
                .font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                Text(source.name).font(.subheadline.weight(.medium))
                HStack(spacing: 6) {
                    Text(typeLabel).font(.caption2).foregroundColor(.textSecondary)
                    Text("\(source.itemCount) 条").font(.caption2).foregroundColor(.textSecondary)
                    if source.lastUpdated > 0 {
                        Text("更新于 " + Formatters.date(source.lastUpdated)).font(.caption2).foregroundColor(.textTertiary)
                    }
                }
                if let err = source.lastError, source.status == "error" {
                    Text(err).font(.caption2).foregroundColor(.danger)
                }
            }
            Spacer()
            if source.enabled {
                Text("启用").font(.caption2).foregroundColor(.success)
            }
        }
        .padding(.vertical, 2)
    }

    private var statusIcon: String {
        switch source.status {
        case "active": return "checkmark.circle.fill"
        case "error": return "exclamationmark.triangle.fill"
        case "refreshing": return "arrow.triangle.2.circlepath"
        default: return "circle"
        }
    }

    private var statusColor: Color {
        switch source.status {
        case "active": return .success
        case "error": return .danger
        case "refreshing": return .warning
        default: return .textTertiary
        }
    }

    private var typeLabel: String {
        switch source.type {
        case "live": return "直播"
        case "subscription": return "订阅"
        default: return "点播"
        }
    }
}

struct AddSourceSheet: View {
    @Environment(\.dismiss) var dismiss
    let onAdd: (SourceItem) -> Void

    @State private var name = ""
    @State private var url = ""
    @State private var type = "vod"
    @State private var referer = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("基本信息") {
                    TextField("源名称", text: $name)
                    TextField("订阅地址 URL", text: $url)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                    Picker("类型", selection: $type) {
                        Text("点播").tag("vod")
                        Text("直播").tag("live")
                        Text("数据订阅").tag("subscription")
                    }
                }
                Section("可选") {
                    TextField("Referer（防盗链）", text: $referer)
                }
                Section {
                    Text("支持：\n• 采集接口 https://host/api.php/provide/vod\n• M3U 直播源 https://host/list.m3u8\n• TXT 频道列表\n• JSON 数据源")
                        .font(.caption)
                        .foregroundColor(.textSecondary)
                }
            }
            .navigationTitle("添加片源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("添加") {
                        guard !url.isEmpty else { return }
                        let source = SourceItem(
                            id: UUID().uuidString,
                            name: name.isEmpty ? url : name,
                            type: type,
                            url: url,
                            protocolType: SourceParser.detectProtocol(url: url, explicit: nil),
                            headers: referer.isEmpty ? [:] : ["Referer": referer],
                            createdAt: Date().timeIntervalSince1970,
                            updatedAt: Date().timeIntervalSince1970
                        )
                        onAdd(source)
                        dismiss()
                    }
                    .disabled(url.isEmpty)
                }
            }
        }
    }
}
