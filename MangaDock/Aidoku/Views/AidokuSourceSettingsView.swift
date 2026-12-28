import SwiftUI

/// 图源静态设置页（二期 P1）：渲染 settings.json 声明的设置项，
/// 改动直接写回该源的 defaults，源下次 get 就能读到。
/// login 项 P1 只展示占位（登录流 P3 接），button 同理。
struct AidokuSourceSettingsView: View {
    let source: InstalledAidokuSource
    /// 子页面（page 型）传入自己的 items；nil = 顶层 settings.json。
    var items: [AidokuSettingItem]?

    private var defaults: AidokuHostDefaults {
        AidokuHostDefaults(sourceID: source.id)
    }

    /// 改动后自增，强制整页按 defaults 最新值重渲染
    /// （requires 条件显隐也靠这个刷新）。
    @State private var revision = 0

    private var resolvedItems: [AidokuSettingItem] {
        items ?? source.settings
    }

    var body: some View {
        List {
            ForEach(Array(resolvedItems.enumerated()), id: \.offset) { _, item in
                if item.isVisible(defaults: defaults) {
                    section(for: item)
                }
            }
        }
        .id(revision)
        .navigationTitle(items == nil ? "\(source.name) 设置" : "设置")
        .navigationBarTitleDisplayMode(.inline)
    }

    // row 会递归调用自身（group 嵌套/page 子页），some View 推导
    // 会自引用报错，统一用 AnyView 断开
    private func section(for item: AidokuSettingItem) -> AnyView {
        if item.type == "group" {
            return AnyView(
            Section {
                ForEach(Array((item.items ?? []).enumerated()),
                        id: \.offset) { _, child in
                    if child.isVisible(defaults: defaults) {
                        row(for: child)
                    }
                }
            } header: {
                if let title = item.title { Text(title) }
            } footer: {
                if let footer = item.footer { Text(footer) }
            })
        } else {
            return AnyView(Section {
                row(for: item)
            } footer: {
                if let footer = item.footer { Text(footer) }
            })
        }
    }

    private func row(for item: AidokuSettingItem) -> AnyView {
        AnyView(rowContent(for: item))
    }

    @ViewBuilder
    private func rowContent(for item: AidokuSettingItem) -> some View {
        switch item.type {
        case "group":
            // group 嵌在 group 里时摊开渲染子项
            ForEach(Array((item.items ?? []).enumerated()),
                    id: \.offset) { _, child in
                if child.isVisible(defaults: defaults) {
                    row(for: child)
                }
            }
        case "page":
            NavigationLink {
                AidokuSourceSettingsView(source: source,
                                         items: item.items ?? [])
            } label: {
                titleLabel(item)
            }
        case "switch":
            Toggle(isOn: boolBinding(item)) {
                titleLabel(item)
            }
            .frame(minHeight: 44)
        case "text":
            AidokuTextSettingRow(item: item, defaults: defaults) {
                revision += 1
            }
        case "select":
            Picker(selection: stringBinding(item)) {
                ForEach(Array((item.values ?? []).enumerated()),
                        id: \.offset) { index, value in
                    Text(optionTitle(item, index: index, value: value))
                        .tag(value)
                }
            } label: {
                titleLabel(item)
            }
            .frame(minHeight: 44)
        case "segment":
            VStack(alignment: .leading, spacing: 8) {
                titleLabel(item)
                Picker(item.title ?? "", selection: intBinding(item)) {
                    ForEach(Array((item.values ?? []).enumerated()),
                            id: \.offset) { index, value in
                        Text(optionTitle(item, index: index, value: value))
                            .tag(index)
                    }
                }
                .pickerStyle(.segmented)
            }
            .padding(.vertical, 4)
        case "multi-select":
            AidokuMultiSelectSettingRow(item: item, defaults: defaults) {
                revision += 1
            }
        case "stepper":
            Stepper(value: doubleBinding(item),
                    in: (item.minimumValue ?? 0)...(item.maximumValue ?? 100),
                    step: item.stepValue ?? 1) {
                HStack {
                    titleLabel(item)
                    Spacer()
                    Text(stepperText(item))
                        .foregroundColor(.secondary)
                }
            }
            .frame(minHeight: 44)
        case "login":
            HStack {
                titleLabel(item)
                Spacer()
                Text("登录功能待接入")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
            .frame(minHeight: 44)
        case "link":
            if let urlString = item.url, let url = URL(string: urlString) {
                Link(destination: url) {
                    HStack {
                        titleLabel(item)
                        Spacer()
                        Image(systemName: "arrow.up.right")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
            } else {
                titleLabel(item)
            }
        case "editable-list":
            VStack(alignment: .leading, spacing: 4) {
                titleLabel(item)
                let values = stringArrayValue(item)
                Text(values.isEmpty ? "（空）" : values.joined(separator: "、"))
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
            .padding(.vertical, 4)
        default:
            // button 与未知类型：静态展示，不假装能点
            titleLabel(item)
                .frame(minHeight: 44)
        }
    }

    private func titleLabel(_ item: AidokuSettingItem) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(item.title ?? item.key ?? item.type)
            if let subtitle = item.subtitle {
                Text(subtitle)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
    }

    private func optionTitle(_ item: AidokuSettingItem,
                             index: Int, value: String) -> String {
        if let titles = item.titles, index < titles.count {
            return titles[index]
        }
        return value
    }

    // MARK: - defaults 绑定

    private func boolBinding(_ item: AidokuSettingItem) -> Binding<Bool> {
        Binding(
            get: {
                if let key = item.key,
                   case .bool(let value) = defaults.value(forKey: key) {
                    return value
                }
                if case .bool(let value) = item.defaultDefaultsValue {
                    return value
                }
                return false
            },
            set: { newValue in
                guard let key = item.key else { return }
                defaults.setValue(.bool(newValue), forKey: key)
                revision += 1
            })
    }

    private func stringBinding(_ item: AidokuSettingItem) -> Binding<String> {
        Binding(
            get: {
                if let key = item.key,
                   case .string(let value) = defaults.value(forKey: key) {
                    return value
                }
                if case .string(let value) = item.defaultDefaultsValue {
                    return value
                }
                return item.values?.first ?? ""
            },
            set: { newValue in
                guard let key = item.key else { return }
                defaults.setValue(.string(newValue), forKey: key)
                revision += 1
            })
    }

    private func intBinding(_ item: AidokuSettingItem) -> Binding<Int> {
        Binding(
            get: {
                if let key = item.key,
                   case .int(let value) = defaults.value(forKey: key) {
                    return Int(value)
                }
                if case .int(let value) = item.defaultDefaultsValue {
                    return Int(value)
                }
                return 0
            },
            set: { newValue in
                guard let key = item.key,
                      let value = Int32(exactly: newValue) else { return }
                defaults.setValue(.int(value), forKey: key)
                revision += 1
            })
    }

    private func doubleBinding(_ item: AidokuSettingItem) -> Binding<Double> {
        Binding(
            get: { stepperValue(item) },
            set: { newValue in
                guard let key = item.key else { return }
                // 整数步进存 Int、小数存 Float，与注入类型保持一致
                if case .float = item.defaultDefaultsValue {
                    defaults.setValue(.float(Float(newValue)), forKey: key)
                } else if let value = Int32(exactly: Int(newValue.rounded())) {
                    defaults.setValue(.int(value), forKey: key)
                }
                revision += 1
            })
    }

    private func stepperValue(_ item: AidokuSettingItem) -> Double {
        if let key = item.key {
            switch defaults.value(forKey: key) {
            case .int(let value): return Double(value)
            case .float(let value): return Double(value)
            default: break
            }
        }
        switch item.defaultDefaultsValue {
        case .int(let value): return Double(value)
        case .float(let value): return Double(value)
        default: return item.minimumValue ?? 0
        }
    }

    private func stepperText(_ item: AidokuSettingItem) -> String {
        let value = stepperValue(item)
        if value == value.rounded() {
            return String(Int(value))
        }
        return String(format: "%.2f", value)
    }

    private func stringArrayValue(_ item: AidokuSettingItem) -> [String] {
        if let key = item.key,
           case .stringArray(let value) = defaults.value(forKey: key) {
            return value
        }
        if case .stringArray(let value) = item.defaultDefaultsValue {
            return value
        }
        return []
    }
}

/// text 型：本地编辑状态，提交或失焦时写回 defaults。
/// relayToken 这类凭据键由 HostDefaults 自动进 Keychain。
private struct AidokuTextSettingRow: View {
    let item: AidokuSettingItem
    let defaults: AidokuHostDefaults
    var onCommit: () -> Void

    @State private var text = ""
    @State private var loaded = false
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(item.title ?? item.key ?? "")
            if let subtitle = item.subtitle {
                Text(subtitle)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            TextField(item.placeholder ?? "", text: $text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .focused($focused)
                .onSubmit { commit() }
                .frame(minHeight: 44)
        }
        .padding(.vertical, 4)
        .onAppear {
            guard !loaded else { return }
            loaded = true
            if let key = item.key,
               case .string(let value) = defaults.value(forKey: key) {
                text = value
            } else if case .string(let value) = item.defaultDefaultsValue {
                text = value
            }
        }
        .onChange(of: focused) { _, isFocused in
            if !isFocused { commit() }
        }
    }

    private func commit() {
        guard let key = item.key else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        defaults.setValue(.string(trimmed), forKey: key)
        onCommit()
    }
}

/// multi-select 型：每个选项一个开关，选中集合存 StringArray。
private struct AidokuMultiSelectSettingRow: View {
    let item: AidokuSettingItem
    let defaults: AidokuHostDefaults
    var onChange: () -> Void

    @State private var revision = 0

    private var selected: [String] {
        if let key = item.key,
           case .stringArray(let value) = defaults.value(forKey: key) {
            return value
        }
        if case .stringArray(let value) = item.defaultDefaultsValue {
            return value
        }
        return []
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(item.title ?? item.key ?? "")
            if let subtitle = item.subtitle {
                Text(subtitle)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            ForEach(Array((item.values ?? []).enumerated()),
                    id: \.offset) { index, value in
                Toggle(isOn: binding(for: value)) {
                    Text(optionTitle(index: index, value: value))
                }
                .frame(minHeight: 44)
            }
        }
        .padding(.vertical, 4)
        .id(revision)
    }

    private func optionTitle(index: Int, value: String) -> String {
        if let titles = item.titles, index < titles.count {
            return titles[index]
        }
        return value
    }

    private func binding(for value: String) -> Binding<Bool> {
        Binding(
            get: { selected.contains(value) },
            set: { isOn in
                guard let key = item.key else { return }
                var next = selected
                if isOn {
                    if !next.contains(value) { next.append(value) }
                } else {
                    next.removeAll(where: { $0 == value })
                }
                defaults.setValue(.stringArray(next), forKey: key)
                revision += 1
                onChange()
            })
    }
}
