import SwiftUI
import ReplayKit

struct SettingsView: View {
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var engine: SubtitleEngine

    var body: some View {
        NavigationStack {
            Form {
                languageSection
                audioSection
                translateSection
                captionSection
                recognizeSection
                floatingSection
                aboutSection
            }
            .scrollContentBackground(.hidden)
            .background(Theme.backdrop)
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    // MARK: 语言

    private var languageSection: some View {
        Section {
            HStack {
                Label("日语", systemImage: "character.book.closed")
                    .foregroundStyle(.white)
                Spacer()
                Text("固定")
                    .font(.footnote)
                    .foregroundStyle(Theme.secondaryText)
            }
            HStack {
                Label("简体中文", systemImage: "character.bubble")
                    .foregroundStyle(.white)
                Spacer()
                Text("译文")
                    .font(.footnote)
                    .foregroundStyle(Theme.secondaryText)
            }
        } header: {
            Text("语言")
        } footer: {
            Text("这个版本只做日语 → 简体中文这条链路，识别、断句、翻译都按日语调过，换成别的语言反而更差。")
        }
        .listRowBackground(Theme.card)
    }

    // MARK: 声音来源

    private var audioSection: some View {
        Section {
            Picker("音源", selection: $settings.audioSource) {
                ForEach(AudioSourceKind.allCases) { kind in
                    Text(kind.title).tag(kind)
                }
            }
            .pickerStyle(.segmented)

            Text(settings.audioSource.detail)
                .font(.footnote)
                .foregroundStyle(Theme.secondaryText)

            if settings.audioSource == .system {
                BroadcastPickerRow()
            } else {
                Picker("收音灵敏度", selection: $settings.micSensitivity) {
                    ForEach(MicSensitivity.allCases) { level in
                        Text(level.title).tag(level)
                    }
                }
                Text(settings.micSensitivity.detail)
                    .font(.footnote)
                    .foregroundStyle(Theme.secondaryText)

                Picker("用哪路麦克风", selection: $settings.micPosition) {
                    ForEach(MicPosition.allCases) { position in
                        Text(position.title).tag(position)
                    }
                }
                Text(settings.micPosition.detail)
                    .font(.footnote)
                    .foregroundStyle(Theme.secondaryText)
            }

            Button {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            } label: {
                Label("去系统设置下载日语离线包", systemImage: "arrow.down.circle")
                    .foregroundStyle(Theme.accent)
            }
        } header: {
            Text("声音来源")
        } footer: {
            Text(settings.audioSource == .system
                 ? "系统音频：点上面那个图标 → 在弹出来的面板里选「LiveSub 声音采集」→ 开始直播，然后切到迅雷放片。字幕跟音量无关，也没有回声和环境噪音。不看了就点状态栏红条停掉。\n\n注意：受版权保护（DRM）的片源可能抓到的是静音。"
                 : "麦克风：手机外放，App 用麦克风听。灵敏度越高越能听清小声的台词，但环境噪音也会一起放大。平放桌上时可以试试换「正面麦」。")
        }
        .listRowBackground(Theme.card)
    }

    // MARK: 翻译

    private var translateSection: some View {
        Section {
            Picker("翻译方式", selection: $settings.translatorKind) {
                ForEach(TranslatorKind.allCases) { kind in
                    Text(kind.title).tag(kind)
                }
            }

            Text(settings.translatorKind.detail)
                .font(.footnote)
                .foregroundStyle(Theme.secondaryText)

            if settings.translatorKind == .remote {
                TextField("接口地址", text: $settings.apiBaseURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .font(.system(size: 14))
                TextField("模型名", text: $settings.apiModel)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.system(size: 14))
                SecureField("API Key", text: $settings.apiKey)
                    .font(.system(size: 14))

                Picker("译文风格", selection: $settings.translationStyle) {
                    ForEach(TranslationStyle.allCases) { style in
                        Text(style.title).tag(style)
                    }
                }
            }
        } header: {
            Text("翻译")
        } footer: {
            Text("默认走 Apple 端侧翻译，不联网、延迟低，第一次要先在系统「翻译」App 里下载对应语言包；端侧翻译失败会自动回落到在线接口。")
        }
        .listRowBackground(Theme.card)
    }

    // MARK: 字幕外观

    private var captionSection: some View {
        Section {
            HStack {
                Text("译文字号")
                Slider(value: $settings.fontSize, in: 18...34, step: 1)
                Text("\(Int(settings.fontSize))")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 26, alignment: .trailing)
            }
            Toggle("显示原文", isOn: $settings.showOriginal)
            Toggle("边识别边出预览译文", isOn: $settings.translatePartialPreview)
            Toggle("译文逐字淡入", isOn: $settings.typewriterEffect)
        } header: {
            Text("字幕外观")
        } footer: {
            Text("关闭「预览译文」可以更省电，但一句话说完才看到译文；打开则边说边译，字幕更跟手。")
        }
        .listRowBackground(Theme.card)
    }

    // MARK: 识别

    private var recognizeSection: some View {
        Section {
            Picker("识别引擎", selection: $settings.recognitionEngine) {
                ForEach(RecognitionEngine.allCases) { engine in
                    Text(engine.title).tag(engine)
                }
            }
            Picker("收音灵敏度", selection: $settings.micSensitivity) {
                ForEach(MicSensitivity.allCases) { level in
                    Text(level.title).tag(level)
                }
            }
            Text(settings.micSensitivity.detail)
                .font(.footnote)
                .foregroundStyle(Theme.secondaryText)
            Toggle("译文缓存（重复台词零延迟）", isOn: $settings.cacheTranslations)
            Toggle("带上一两句上下文翻译", isOn: $settings.useContext)

            VStack(alignment: .leading, spacing: 6) {
                Text("热词（人名、专有名词）")
                    .font(.footnote)
                    .foregroundStyle(Theme.secondaryText)
                TextField("用逗号分隔，例如：検事, 取調べ", text: $settings.contextPhrases, axis: .vertical)
                    .font(.system(size: 14))
                    .lineLimit(2...4)
            }

            Menu {
                ForEach(PhrasePreset.allCases) { preset in
                    Button(preset.title) { settings.applyPreset(preset) }
                }
            } label: {
                Label("套用热词预设", systemImage: "text.badge.plus")
                    .foregroundStyle(Theme.accent)
            }
        } header: {
            Text("识别")
        } footer: {
            Text("端侧识别最快且离线可用；如果某些语言系统没有端侧模型，会自动退回在线识别。热词能明显提升人名、术语的命中率。")
        }
        .listRowBackground(Theme.card)
    }

    // MARK: 悬浮

    private var floatingSection: some View {
        Section {
            Toggle("App 内悬浮字幕窗", isOn: $settings.floatingEnabled)
            if settings.floatingEnabled {
                HStack {
                    Text("背景透明度")
                    Slider(value: $settings.floatingOpacity, in: 0.2...1)
                    Text("\(Int(settings.floatingOpacity * 100))%")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.secondaryText)
                        .frame(width: 40, alignment: .trailing)
                }
                HStack {
                    Text("字号")
                    Slider(value: $settings.floatingFontSize, in: 14...40, step: 1)
                    Text("\(Int(settings.floatingFontSize))")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.secondaryText)
                        .frame(width: 30, alignment: .trailing)
                }
                Stepper("窗口最多 \(settings.floatingLines) 行", value: $settings.floatingLines, in: 1...6)
                Toggle("双语（原文 + 译文）", isOn: $settings.floatingBilingual)
                Button {
                    settings.resetFloatingFrame()
                } label: {
                    Label("恢复默认大小与位置", systemImage: "arrow.counterclockwise")
                        .foregroundStyle(Theme.accent)
                }
            }
            Toggle("画中画跨 App 悬浮", isOn: $settings.pipEnabled)
        } header: {
            Text("悬浮字幕")
        } footer: {
            Text("iOS 不允许普通 App 覆盖在别的 App 上，跨 App 只能用系统画中画；「App 内悬浮窗」可以自由调透明度和字号，但不能浮到迅雷上面。")
        }
        .listRowBackground(Theme.card)
    }

    // MARK: 关于

    private var aboutSection: some View {
        Section {
            HStack {
                Text("版本")
                Spacer()
                Text("2.0")
                    .foregroundStyle(Theme.secondaryText)
            }
            Link(destination: URL(string: "https://github.com/XHDD1/livesub")!) {
                Label("项目主页", systemImage: "link")
            }
            Button {
                if engine.isRunning { engine.stop() }
                engine.clear()
            } label: {
                Label("清空当前字幕", systemImage: "trash")
                    .foregroundStyle(.red)
            }
        } header: {
            Text("关于")
        } footer: {
            Text("识别与翻译优先在本机完成，不上传音频。系统音频只在你主动开始屏幕广播后才会被捕获。")
        }
        .listRowBackground(Theme.card)
    }
}


/// 系统的「开始直播」按钮。RPSystemBroadcastPickerView 是唯一能合法发起屏幕广播的入口，
/// 而且必须真的挂进界面才能点。
struct BroadcastPickerRow: UIViewRepresentable {

    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let picker = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 60, height: 60))
        picker.showsMicrophoneButton = false
        if let button = picker.subviews.compactMap({ $0 as? UIButton }).first {
            button.imageView?.contentMode = .scaleAspectFit
            button.tintColor = UIColor(Theme.accent)
        }
        return picker
    }

    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {}
}
