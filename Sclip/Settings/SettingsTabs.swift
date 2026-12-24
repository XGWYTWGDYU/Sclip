import SwiftUI
import ApplicationServices
import AVFoundation
import Combine

// MARK: - 截图

struct CaptureSettingsView: View {
    @ObservedObject var preferences: Preferences
    var body: some View {
        Form {
            Section("截图") {
                FolderPicker(title: "保存位置", path: $preferences.saveDirectory)
                Toggle("窗口截图包含阴影", isOn: $preferences.windowShadow)
                Toggle("播放快门声", isOn: $preferences.captureSound)
                Toggle("截图后自动复制到剪贴板", isOn: $preferences.copyAfterCapture)
                Picker("浮窗自动关闭", selection: $preferences.thumbnailAutoClose) {
                    Text("永不").tag(0)
                    Text("10 秒").tag(10)
                    Text("30 秒").tag(30)
                    Text("1 分钟").tag(60)
                    Text("5 分钟").tag(300)
                }
            }
            Section("文字识别（OCR）") {
                Text("PaddleOCR · PP-OCRv5")
            }
            Section("录屏") {
                Toggle("显示鼠标指针", isOn: $preferences.recordCursor)
                Toggle("高亮鼠标点击", isOn: $preferences.recordClicks)
                Toggle("录制系统声音", isOn: $preferences.recordSystemAudio)
                Toggle("录制麦克风", isOn: $preferences.recordMicrophone)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - 翻译

struct TranslationSettingsView: View {
    @ObservedObject var preferences: Preferences
    var body: some View {
        Form {
            Section {
                Picker("首选语言", selection: $preferences.primary) { languageOptions }
                Picker("第二语言", selection: $preferences.secondary) { languageOptions }
            } header: { Text("语言") } footer: {
                SettingsCaption("原文是首选语言时译为第二语言，其他语言都译为首选语言。")
            }
            if !preferences.enabledProviders.isEmpty {
                Section {
                    ServiceOrderList(preferences: preferences)
                } header: { Text("服务顺序") } footer: {
                    SettingsCaption("拖动调整结果顺序。在翻译窗口里折叠的服务不会发送请求。")
                }
            }
            ForEach([TranslationProvider.google, .deepL]) { serviceConfiguration($0) }
            ForEach(preferences.serviceOrder.filter(\.needsKey)) { serviceConfiguration($0) }
        }
        .formStyle(.grouped)
        .onChange(of: preferences.primary) { _, value in
            if value.sameBase(as: preferences.secondary) { preferences.secondary = value.sameBase(as: .en) ? .zhHans : .en }
        }
        .onChange(of: preferences.secondary) { _, value in
            if value.sameBase(as: preferences.primary) { preferences.secondary = preferences.primary.sameBase(as: .en) ? .zhHans : .en }
        }
    }

    private var languageOptions: some View {
        ForEach(Language.allCases.filter { $0 != .auto }) { Text($0.name).tag($0) }
    }

    private func serviceConfiguration(_ provider: TranslationProvider) -> some View {
        Section {
            Toggle(isOn: serviceBinding(provider, \.enabled)) {
                HStack(spacing: 8) {
                    Image(provider.rawValue).resizable().scaledToFit().frame(width: 18, height: 18)
                    Text(provider.rawValue)
                }
            }
            if preferences.configuration(provider).enabled {
                if provider.needsKey || provider == .deepL {
                    CredentialField(account: provider.rawValue, title: provider == .deepL ? "API Key（可选，填写后使用官方接口）" : "API Key")
                }
                if provider.needsKey {
                    InputRow(title: "API 地址", prompt: provider.defaultEndpoint, text: serviceBinding(provider, \.endpoint))
                    InputRow(title: "模型", prompt: provider.defaultModel, text: serviceBinding(provider, \.model))
                }
                if provider == .google { InputRow(title: "Google 翻译地址", prompt: provider.defaultEndpoint, text: serviceBinding(provider, \.endpoint)) }
            }
        }
    }

    private func serviceBinding<Value>(_ provider: TranslationProvider, _ path: WritableKeyPath<ServiceConfiguration, Value>) -> Binding<Value> {
        Binding(get: { preferences.configuration(provider)[keyPath: path] }, set: { value in
            var config = preferences.configuration(provider)
            config[keyPath: path] = value
            preferences.services[provider.rawValue] = config
        })
    }
}

/// A labelled, bordered text field: the title above, the field across the full row width.
private struct InputRow: View {
    let title: String
    var prompt: String = ""
    @Binding var text: String
    var secure = false
    var note: String?
    @State private var revealed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
            HStack(spacing: 6) {
                Group {
                    if secure && !revealed {
                        SecureField(title, text: $text, prompt: Text(prompt))
                    } else {
                        TextField(title, text: $text, prompt: Text(prompt))
                    }
                }
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .font(secure ? .system(.body, design: .monospaced) : .body)
                if secure {
                    Button { revealed.toggle() } label: {
                        Image(systemName: revealed ? "eye.slash" : "eye").frame(width: 18)
                    }
                    .buttonStyle(.borderless)
                    .help(revealed ? "隐藏" : "显示")
                }
            }
            if let note { SettingsCaption(note) }
        }
        .padding(.vertical, 2)
    }
}

/// API key stored in the Keychain; saved automatically shortly after typing stops.
private struct CredentialField: View {
    let account: String
    let title: String
    var prompt = "粘贴 API Key"
    @State private var value = ""
    @State private var loaded = false
    @State private var message: String?

    var body: some View {
        InputRow(title: title, prompt: prompt, text: $value, secure: true, note: message ?? "保存在本机钥匙串中。")
            .onAppear { value = CredentialStore.read(account); loaded = true }
            .task(id: value) {
                guard loaded else { return }
                try? await Task.sleep(nanoseconds: 600_000_000)
                guard !Task.isCancelled else { return }
                save()
            }
    }

    private func save() {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != CredentialStore.read(account) else { return }
        do { try CredentialStore.write(trimmed, account: account); message = trimmed.isEmpty ? "已从钥匙串移除。" : "已保存到钥匙串。" }
        catch { message = error.localizedDescription }
    }
}

// MARK: - 剪贴板

struct ClipboardSettingsView: View {
    @ObservedObject var preferences: Preferences
    @ObservedObject var rules: RuleStore
    @State private var editing: FixRule?
    @State private var parametersText = ""

    var body: some View {
        Form {
            Section {
                Toggle("记录剪贴板历史", isOn: $preferences.clipboardEnabled)
                Picker("保存时长", selection: $preferences.historyDays) {
                    Text("1 天").tag(1)
                    Text("1 周").tag(7)
                    Text("1 个月").tag(30)
                    Text("3 个月").tag(90)
                    Text("1 年").tag(365)
                    Text("永久").tag(0)
                }
                Picker("最多保留", selection: $preferences.historyLimit) {
                    ForEach([100, 300, 1000, 3000, 10000], id: \.self) { Text("\($0) 条").tag($0) }
                }
                LabeledContent("清空历史") {
                    Button("清空…") {
                        confirmClear("清空剪贴板历史？") { ClipboardStore.shared.clearUnpinned() }
                    }
                }
            } header: { Text("历史记录") } footer: {
                SettingsCaption("超过保存时长或最多保留条数，任一条件满足就删除。收藏不受限制。")
            }
            Section {
                Picker("最多保留", selection: $preferences.translationLimit) {
                    ForEach([100, 300, 1000, 3000, 10000], id: \.self) { Text("\($0) 条").tag($0) }
                    Text("不限").tag(0)
                }
                LabeledContent("清除记录") {
                    Button("清除全部…") {
                        confirmClear("清除全部翻译记录？") { ClipboardStore.shared.clearArchive(.translation, keepingFavorites: true) }
                    }
                }
            } header: { Text("翻译记录") } footer: {
                SettingsCaption("超过条数时从最早的开始删除。收藏不受限制。")
            }
            Section {
                Picker("最多保留", selection: $preferences.captureLimit) {
                    ForEach([50, 100, 300, 1000, 3000], id: \.self) { Text("\($0) 条").tag($0) }
                    Text("不限").tag(0)
                }
                Picker("占用空间上限", selection: $preferences.captureSizeLimitMB) {
                    Text("500 MB").tag(500)
                    ForEach([1, 2, 5, 10, 20], id: \.self) { Text("\($0) GB").tag($0 * 1000) }
                    Text("不限").tag(0)
                }
                LabeledContent("清除记录") {
                    Button("清除全部…") {
                        confirmClear("清除全部截图和录制记录？") { ClipboardStore.shared.clearArchive(.capture, keepingFavorites: true) }
                    }
                }
            } header: { Text("截图与录制记录") } footer: {
                SettingsCaption("任一上限超出就删除：超过条数时删最早的，超过空间时删最大的（单个文件超过上限也会被删除）。收藏不受限制，也不计入。")
            }
            Section {
                Picker("出现位置", selection: $preferences.panelPosition) {
                    ForEach(ClipboardPanelPosition.allCases) { position in
                        Label(position.title, systemImage: position.symbol).tag(position)
                    }
                }
                Toggle("选择后直接粘贴到当前应用", isOn: $preferences.pasteDirectly)
            } header: { Text("面板") } footer: {
                SettingsCaption("直接粘贴需要辅助功能权限。面板中回车粘贴，⇧回车粘贴纯文本，⌘1–9 快速粘贴，⌘D 收藏，⌘⌫ 删除。")
            }
            Section {
                Toggle("自动清理复制的链接", isOn: $preferences.linkCleanerEnabled)
            } header: { Text("链接清理") } footer: {
                SettingsCaption("展开短链接、转换为规范链接并去除跟踪参数，不会弹出提示。")
            }
            if preferences.linkCleanerEnabled {
                Section("站点规则") {
                    ForEach(rules.rules) { rule in
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(rule.name)
                                Text(rule.triggerContains).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer(minLength: 8)
                            if !rule.isBuiltIn { Text("自定义").font(.caption2).padding(.horizontal, 5).padding(.vertical, 1).background(Capsule().fill(Color.accentColor.opacity(0.15))) }
                            Button("编辑") { editing = rule }.buttonStyle(.borderless)
                            Toggle("启用", isOn: Binding(get: { rule.isEnabled }, set: { rules.setEnabled($0, for: rule) }))
                                .labelsHidden().toggleStyle(.switch).controlSize(.small)
                        }
                    }
                    HStack {
                        Button("添加规则") {
                            editing = FixRule(id: UUID().uuidString, name: "新规则", isEnabled: true, isBuiltIn: false, triggerContains: "", resolveBeforeMatching: false, matchRegex: "", replacementTemplate: "")
                        }
                        Spacer()
                        Button("恢复内置规则") { rules.resetBuiltIns() }
                    }
                }
                Section("跟踪参数") {
                    TextEditor(text: $parametersText).font(.system(size: 11, design: .monospaced)).frame(height: 70)
                        .onChange(of: parametersText) { _, value in
                            preferences.trackingParameters = value.split(whereSeparator: { $0 == "," || $0.isNewline }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                        }
                    HStack {
                        SettingsCaption("用逗号或换行分隔，支持 utm_* 这样的前缀通配。")
                        Spacer()
                        Button("恢复默认") { parametersText = Preferences.defaultTrackingParameters.joined(separator: ", ") }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            parametersText = preferences.trackingParameters.joined(separator: ", ")
        }
        .sheet(item: $editing) { rule in
            RuleEditor(rule: rule, onSave: { rules.save($0); editing = nil }, onDelete: { rules.delete($0); editing = nil }, onCancel: { editing = nil })
        }
    }

    private func confirmClear(_ title: String, action: () -> Void) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = "除收藏以外的记录会被永久删除，无法恢复。"
        alert.addButton(withTitle: "清除")
        alert.addButton(withTitle: "取消")
        if alert.runModal() == .alertFirstButtonReturn { action() }
    }
}

private struct RuleEditor: View {
    @State var rule: FixRule
    let onSave: (FixRule) -> Void
    let onDelete: (FixRule) -> Void
    let onCancel: () -> Void
    private var regexValid: Bool { (try? NSRegularExpression(pattern: rule.matchRegex)) != nil && !rule.matchRegex.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section("规则") {
                    TextField("名称", text: $rule.name)
                    TextField("链接包含（逗号分隔）", text: $rule.triggerContains, prompt: Text("vt.tiktok.com, vm.tiktok.com"))
                    Toggle("匹配前先展开短链接", isOn: $rule.resolveBeforeMatching)
                }
                Section {
                    TextField("匹配正则", text: $rule.matchRegex, prompt: Text(#"https?://example\.com/item/\d+"#)).font(.system(.body, design: .monospaced))
                    if !rule.matchRegex.isEmpty && !regexValid { Text("正则表达式无效").font(.caption).foregroundStyle(.red) }
                    TextField("输出模板", text: $rule.replacementTemplate, prompt: Text("留空 = 使用匹配到的文本")).font(.system(.body, design: .monospaced))
                } header: { Text("匹配与输出") } footer: { SettingsCaption("输出模板可用 $1、$2 引用正则捕获组。") }
            }
            .formStyle(.grouped)
            HStack {
                if !rule.isBuiltIn { Button("删除规则", role: .destructive) { onDelete(rule) } }
                Spacer()
                Button("取消", action: onCancel).keyboardShortcut(.cancelAction)
                Button("保存") { onSave(rule) }.keyboardShortcut(.defaultAction).disabled(!regexValid || rule.name.isEmpty)
            }
            .padding(16)
        }
        .frame(width: 480, height: 420)
    }
}

// MARK: - 中转站

struct ShelfSettingsView: View {
    @ObservedObject var preferences: Preferences

    var body: some View {
        Form {
            Section {
                Toggle("启用中转站", isOn: $preferences.shelfEnabled)
            } footer: {
                SettingsCaption("把文件、图片、链接或文字拖向屏幕顶部的刘海，靠近时刘海会伸展并吸附，松手即放入。有文件时刘海左侧会显示标志，指针移上去即可展开并拖出文件。没有刘海的屏幕会在顶部中央显示。")
            }

            if preferences.shelfEnabled {
                Section {
                    Toggle("拖出文件后自动从列表中移除", isOn: $preferences.shelfRemoveAfterDrag)
                    Toggle("放入时播放提示音", isOn: $preferences.shelfSoundEnabled)
                } header: { Text("行为") } footer: {
                    SettingsCaption("拖动左上角的标题可一次取出全部文件；右键文件可拷贝、隔空投送、共享、选择打开方式或快速查看。退出 Sclip 后中转站会清空。")
                }

                Section {
                    LabeledContent("快速测试") {
                        Button("展开中转站") { NotchShelfController.shared.toggle() }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - 通用

struct GeneralSettingsView: View {
    @ObservedObject var preferences: Preferences
    @StateObject private var permissions = PermissionsModel()
    private let timer = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    var body: some View {
        Form {
            Section {
                LoginItemSettings()
                Toggle("隐藏菜单栏图标", isOn: $preferences.hideMenuBarIcon)
            } header: { Text("启动") } footer: {
                SettingsCaption("隐藏后，再次打开 Sclip 即可回到设置。")
            }
            Section {
                permissionRow("屏幕录制", detail: "截图、录屏、截图识别文字", granted: permissions.screenCapture) {
                    CGRequestScreenCaptureAccess()
                    permissions.open("com.apple.preference.security?Privacy_ScreenCapture")
                }
                permissionRow("辅助功能", detail: "划词翻译、直接粘贴、自动滚动长截图", granted: permissions.accessibility) {
                    SelectionReader.requestPermission()
                    permissions.open("com.apple.preference.security?Privacy_Accessibility")
                }
                permissionRow("麦克风", detail: "录屏时录制麦克风", granted: permissions.microphone) {
                    Task { _ = await AVCaptureDevice.requestAccess(for: .audio); await permissions.refresh() }
                }
            } header: { Text("权限") } footer: {
                SettingsCaption("授权屏幕录制后，系统可能要求重新打开 Sclip。")
            }
        }
        .formStyle(.grouped)
        .task { await permissions.refresh() }
        .onReceive(timer) { _ in Task { await permissions.refresh() } }
    }

    private func permissionRow(_ title: String, detail: String, granted: Bool, action: @escaping () -> Void) -> some View {
        HStack {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(granted ? .green : .orange).font(.system(size: 16))
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if granted {
                Text("已授权").foregroundStyle(.secondary)
            } else {
                Button("授权…", action: action)
            }
        }
    }
}

@MainActor
final class PermissionsModel: ObservableObject {
    @Published var accessibility = false
    @Published var screenCapture = false
    @Published var microphone = false
    func refresh() async {
        accessibility = AXIsProcessTrusted()
        screenCapture = CGPreflightScreenCaptureAccess()
        microphone = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }
    func open(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:" + pane) { NSWorkspace.shared.open(url) }
    }
}

// MARK: - 关于

struct AboutView: View {
    var body: some View {
        VStack(spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 96, height: 96)
            Text("Sclip").font(.system(size: 24, weight: .semibold))
            Text("版本 \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")")
                .font(.callout).foregroundStyle(.secondary)
            Text("截图、录屏、翻译与剪贴板").padding(.top, 4)
            Spacer().frame(height: 12)
            Text("翻译界面源自 Easydict，文字识别使用 PaddleOCR 与 ONNX Runtime。\n以 GPL-3.0 发布，第三方许可见应用内的 THIRD_PARTY_NOTICES。")
                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
