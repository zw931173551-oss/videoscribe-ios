import Foundation
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
#if canImport(FoundationModels) && os(iOS)
import FoundationModels
#endif

enum BYOKProvider: String, CaseIterable, Identifiable, Codable, Sendable {
    case deepseek
    case doubao
    case gemini
    case minimax
    case custom

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .deepseek: return "DeepSeek"
        case .doubao: return "豆包 · 火山方舟"
        case .gemini: return "Gemini"
        case .minimax: return "MiniMax"
        case .custom: return "自定义 OpenAI 兼容"
        }
    }

    var defaultBaseURL: String {
        switch self {
        case .deepseek: return "https://api.deepseek.com/v1"
        case .doubao: return "https://ark.cn-beijing.volces.com/api/v3"
        case .gemini: return "https://generativelanguage.googleapis.com/v1beta/openai"
        case .minimax: return "https://api.minimaxi.com/v1"
        case .custom: return "https://api.openai.com/v1"
        }
    }

    var defaultModel: String {
        switch self {
        case .deepseek: return "deepseek-chat"
        case .doubao: return "doubao-1-5-pro-32k-250115"
        case .gemini: return "gemini-2.5-flash"
        case .minimax: return "MiniMax-Text-01"
        case .custom: return "gpt-4o-mini"
        }
    }

    var placeholderKey: String {
        switch self {
        case .deepseek: return "sk-..."
        case .doubao: return "Ark API Key / 访问密钥"
        case .gemini: return "AIza..."
        case .minimax: return "eyJ..."
        case .custom: return "Bearer API Key"
        }
    }

    var helpHint: String {
        switch self {
        case .deepseek: return "填写你在 DeepSeek 开放平台申请的 API Key，按实际 token 计费，直连官方接口。"
        case .doubao: return "填写火山方舟 API Key，模型名可替换为你的推理接入点 ID（ep-...）。"
        case .gemini: return "支持 Google Gemini 官方 OpenAI 兼容接口（https://generativelanguage.googleapis.com/v1beta/openai）。"
        case .minimax: return "填写 MiniMax 开放平台 API Key，支持 OpenAI 兼容对话协议。"
        case .custom: return "支持任何 OpenAI `/chat/completions` 兼容接口（如本地 Ollama、中转网关或自建服务）。"
        }
    }
}

@MainActor
final class BYOKSettingsStore: ObservableObject {
    private static let providerKey = "v10.byok.provider"
    private static let customWordsKey = "v10.compliance.customWords"

    @Published var provider: BYOKProvider {
        didSet {
            UserDefaults.standard.set(provider.rawValue, forKey: Self.providerKey)
            loadConfigForCurrentProvider()
        }
    }
    @Published var baseURL: String = ""
    @Published var modelName: String = ""
    @Published var apiKeyInput: String = ""
    @Published private(set) var hasSavedKey: Bool = false
    @Published var customForbiddenWordsText: String {
        didSet {
            UserDefaults.standard.set(customForbiddenWordsText, forKey: Self.customWordsKey)
        }
    }

    init() {
        let savedRaw = UserDefaults.standard.string(forKey: Self.providerKey) ?? BYOKProvider.deepseek.rawValue
        let initial = BYOKProvider(rawValue: savedRaw) ?? .deepseek
        self.provider = initial
        self.customForbiddenWordsText = UserDefaults.standard.string(forKey: Self.customWordsKey) ?? ""
        loadConfigForCurrentProvider()
    }

    var customForbiddenWords: [String] {
        customForbiddenWordsText
            .components(separatedBy: CharacterSet(charactersIn: ",，\n;；"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    var isAppleIntelligenceAvailable: Bool {
        #if canImport(FoundationModels) && os(iOS)
        if #available(iOS 26.0, *) {
            return SystemLanguageModel.default.availability == .available
        }
        #endif
        return false
    }

    var activeEngineSummary: String {
        if hasSavedKey {
            return "自备 Key · \(provider.displayName)"
        }
        if isAppleIntelligenceAvailable {
            return "Apple 智能（本机免费）"
        }
        return "本机规则免费引擎"
    }

    var savedAPIKey: String? {
        KeychainSecretStore.read(account: Self.keychainAccount(for: provider))
    }

    func draftConfig(for targetProvider: BYOKProvider) -> (baseURL: String, modelName: String, apiKey: String, hasSavedKey: Bool) {
        let defaults = UserDefaults.standard
        let storedURL = defaults.string(forKey: Self.baseURLKey(for: targetProvider)) ?? ""
        let storedModel = defaults.string(forKey: Self.modelKey(for: targetProvider)) ?? ""
        let key = KeychainSecretStore.read(account: Self.keychainAccount(for: targetProvider)) ?? ""
        return (
            storedURL.isEmpty ? targetProvider.defaultBaseURL : storedURL,
            storedModel.isEmpty ? targetProvider.defaultModel : storedModel,
            key,
            !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        )
    }

    private func loadConfigForCurrentProvider() {
        let draft = draftConfig(for: provider)
        baseURL = draft.baseURL
        modelName = draft.modelName
        apiKeyInput = draft.apiKey
        hasSavedKey = draft.hasSavedKey
    }

    func applyConfig(
        provider newProvider: BYOKProvider,
        baseURL rawURL: String,
        modelName rawModel: String,
        apiKeyInput rawKey: String,
        customForbiddenWordsText rawCustomWords: String
    ) throws {
        let defaults = UserDefaults.standard
        let cleanURL = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanModel = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalURL = cleanURL.isEmpty ? newProvider.defaultBaseURL : cleanURL
        _ = try CopywritingEngine.resolveEndpointURL(baseURL: finalURL)
        let finalModel = cleanModel.isEmpty ? newProvider.defaultModel : cleanModel
        defaults.set(finalURL, forKey: Self.baseURLKey(for: newProvider))
        defaults.set(finalModel, forKey: Self.modelKey(for: newProvider))

        let cleanKey = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanKey.isEmpty {
            KeychainSecretStore.delete(account: Self.keychainAccount(for: newProvider))
        } else {
            try KeychainSecretStore.save(cleanKey, account: Self.keychainAccount(for: newProvider))
        }

        customForbiddenWordsText = rawCustomWords
        if provider != newProvider {
            provider = newProvider
        } else {
            baseURL = finalURL
            modelName = finalModel
            apiKeyInput = rawKey
            hasSavedKey = !cleanKey.isEmpty
        }
    }

    func saveSettings() throws {
        try applyConfig(
            provider: provider,
            baseURL: baseURL,
            modelName: modelName,
            apiKeyInput: apiKeyInput,
            customForbiddenWordsText: customForbiddenWordsText
        )
    }

    func clearKey(for targetProvider: BYOKProvider? = nil) {
        let target = targetProvider ?? provider
        KeychainSecretStore.delete(account: Self.keychainAccount(for: target))
        if target == provider {
            apiKeyInput = ""
            hasSavedKey = false
        }
    }

    func testConnection(
        provider targetProvider: BYOKProvider? = nil,
        baseURL rawURL: String? = nil,
        modelName rawModel: String? = nil,
        apiKeyInput rawKey: String? = nil,
        customForbiddenWordsText rawCustomWords: String? = nil
    ) async -> Result<String, Error> {
        do {
            try applyConfig(
                provider: targetProvider ?? provider,
                baseURL: rawURL ?? baseURL,
                modelName: rawModel ?? modelName,
                apiKeyInput: rawKey ?? apiKeyInput,
                customForbiddenWordsText: rawCustomWords ?? customForbiddenWordsText
            )
            guard let key = savedAPIKey, !key.isEmpty else {
                return .failure(CopywritingError.missingAPIKey)
            }
            let out = try await CopywritingEngine.callOpenAICompatible(
                baseURL: baseURL,
                model: modelName,
                apiKey: key,
                systemPrompt: "你是简洁的接口连通性检测助手。",
                userPrompt: "请只回复：连接正常",
                timeoutSeconds: 20
            )
            return .success("连接成功（\(provider.displayName) · \(modelName)）：\(out)")
        } catch {
            return .failure(error)
        }
    }

    private static func keychainAccount(for provider: BYOKProvider) -> String { "byok.\(provider.rawValue)" }
    private static func baseURLKey(for provider: BYOKProvider) -> String { "v10.byok.url.\(provider.rawValue)" }
    private static func modelKey(for provider: BYOKProvider) -> String { "v10.byok.model.\(provider.rawValue)" }
}

struct ComplianceHit: Identifiable, Equatable, Sendable {
    let id: UUID
    let term: String
    let category: String
    let reason: String
    let suggestion: String
    let range: Range<String.Index>
}

enum ComplianceChecker {
    struct LexiconRule: Sendable {
        let term: String
        let category: String
        let reason: String
        let suggestion: String
    }

    /// 130+ pure-offline Chinese short-video sensitive / advertising compliance rules across 4 risk groups.
    static let builtInRules: [LexiconRule] = [
        // 1. 极限绝对词
        .init(term: "国家级", category: "极限绝对词", reason: "《广告法》明令禁用国家级背书用语", suggestion: "官方/行业标准"),
        .init(term: "最高级", category: "极限绝对词", reason: "极限修饰易触发限流或违规判定", suggestion: "高水准"),
        .init(term: "最佳", category: "极限绝对词", reason: "属于绝对化极限词", suggestion: "更合适/口碑很稳"),
        .init(term: "最优", category: "极限绝对词", reason: "属于绝对化极限词", suggestion: "很实用"),
        .init(term: "第一品牌", category: "极限绝对词", reason: "无权威统计数据时涉嫌绝对化宣称", suggestion: "热门品牌"),
        .init(term: "全网第一", category: "极限绝对词", reason: "绝对排名表述易被判定违规", suggestion: "很多人都在用"),
        .init(term: "全网最低", category: "极限绝对词", reason: "绝对价格对比容易踩审核红线", suggestion: "性价比很高"),
        .init(term: "历史最低", category: "极限绝对词", reason: "极限价格描述容易被限流", suggestion: "近期很划算"),
        .init(term: "永久有效", category: "极限绝对词", reason: "绝对承诺易触发消费误导审查", suggestion: "长期可用"),
        .init(term: "百分百", category: "极限绝对词", reason: "绝对比例词需极慎使用", suggestion: "绝大多数情况"),
        .init(term: "100%", category: "极限绝对词", reason: "绝对比例易被平台降权", suggestion: "基本都"),
        .init(term: "绝对", category: "极限绝对词", reason: "口播高频极限副词", suggestion: "非常/大概率"),
        .init(term: "史上最", category: "极限绝对词", reason: "典型极限夸张前缀", suggestion: "我用过最顺手的之一"),
        .init(term: "世界第一", category: "极限绝对词", reason: "极限排行用语", suggestion: "国际主流"),
        .init(term: "全国第一", category: "极限绝对词", reason: "极限排行用语", suggestion: "国内头部"),
        .init(term: "销量第一", category: "极限绝对词", reason: "无第三方佐证时禁止宣称", suggestion: "非常受欢迎"),
        .init(term: "全网独家", category: "极限绝对词", reason: "排他性极限宣称", suggestion: "少见的用法"),
        .init(term: "独家首创", category: "极限绝对词", reason: "未附专利证明易被判虚假宣传", suggestion: "很少见的做法"),
        .init(term: "天花板", category: "极限绝对词", reason: "商业推广语境中常被归为极限词", suggestion: "第一梯队水准"),
        .init(term: "顶级", category: "极限绝对词", reason: "极限级别形容词", suggestion: "高规格"),
        .init(term: "极致", category: "极限绝对词", reason: "极限夸张形容词", suggestion: "很到位"),
        .init(term: "终极", category: "极限绝对词", reason: "极限词缀", suggestion: "核心/常用"),
        .init(term: "万能", category: "极限绝对词", reason: "绝对功效词易限流", suggestion: "多场景通用"),
        .init(term: "零差评", category: "极限绝对词", reason: "绝对口碑描述易违背广告法", suggestion: "口碑不错"),
        .init(term: "无敌", category: "极限绝对词", reason: "口语极限夸张词", suggestion: "表现很稳"),
        .init(term: "霸主", category: "极限绝对词", reason: "极限竞争性称谓", suggestion: "代表选手"),
        .init(term: "鼻祖", category: "极限绝对词", reason: "无确证来源易踩红线", suggestion: "早期代表"),
        .init(term: "泰斗", category: "极限绝对词", reason: "极限人物背书词", suggestion: "资深前辈"),
        .init(term: "巅峰", category: "极限绝对词", reason: "绝对化程度词", suggestion: "高水准阶段"),
        .init(term: "独一无二", category: "极限绝对词", reason: "绝对排他性描述", suggestion: "很有辨识度"),
        .init(term: "不可替代", category: "极限绝对词", reason: "绝对化功效陈述", suggestion: "很省心"),
        .init(term: "永不", category: "极限绝对词", reason: "绝对时效承诺", suggestion: "平时基本不会"),
        .init(term: "绝无仅有", category: "极限绝对词", reason: "绝对稀缺性夸张", suggestion: "并不多见"),
        .init(term: "零副作用", category: "极限绝对词", reason: "绝对安全性断言高危", suggestion: "体感比较温和"),
        .init(term: "秒杀同行", category: "极限绝对词", reason: "贬低竞品与极限宣称双重违规", suggestion: "优势很明显"),
        .init(term: "吊打", category: "极限绝对词", reason: "贬低对比词易引投诉限流", suggestion: "明显更好用"),

        // 2. 医疗功效词
        .init(term: "包治百病", category: "医疗功效词", reason: "严重医疗虚假宣传红线", suggestion: "日常辅助改善"),
        .init(term: "药到病除", category: "医疗功效词", reason: "非药品禁涉疗效承诺", suggestion: "用起来更舒服"),
        .init(term: "根治", category: "医疗功效词", reason: "非医疗机构严禁使用根治字眼", suggestion: "缓解改善"),
        .init(term: "彻底治愈", category: "医疗功效词", reason: "违规医疗承诺词", suggestion: "明显好转"),
        .init(term: "防癌", category: "医疗功效词", reason: "普通内容/商品严禁涉疾病预防", suggestion: "健康管理"),
        .init(term: "抗癌", category: "医疗功效词", reason: "极高危医疗功效禁词", suggestion: "日常养护"),
        .init(term: "降三高", category: "医疗功效词", reason: "食品/普通日用品禁用疾病治疗词", suggestion: "清淡饮食辅助"),
        .init(term: "降血压", category: "医疗功效词", reason: "涉医疗疗效用语", suggestion: "保持作息平稳"),
        .init(term: "降血糖", category: "医疗功效词", reason: "涉医疗疗效用语", suggestion: "控糖生活习惯"),
        .init(term: "消炎杀菌", category: "医疗功效词", reason: "个护日化无消字号易违禁", suggestion: "温和清洁"),
        .init(term: "消炎", category: "医疗功效词", reason: "非药品尽量避免医疗术语", suggestion: "舒缓泛红"),
        .init(term: "杀菌率", category: "医疗功效词", reason: "需对应检测报告备案号", suggestion: "清洁体验"),
        .init(term: "提高免疫力", category: "医疗功效词", reason: "保健功效声明高危词", suggestion: "日常状态调整"),
        .init(term: "增强免疫", category: "医疗功效词", reason: "保健功能暗示词", suggestion: "日常养护"),
        .init(term: "燃脂", category: "医疗功效词", reason: "减脂夸张承诺高危", suggestion: "控制热量摄入"),
        .init(term: "暴瘦", category: "医疗功效词", reason: "极易被判定虚假瘦身宣传", suggestion: "身材管理更稳"),
        .init(term: "月瘦", category: "医疗功效词", reason: "具体体重下降承诺高危", suggestion: "循序渐进管理体重"),
        .init(term: "生发", category: "医疗功效词", reason: "需特妆批文，常规口播易限流", suggestion: "头皮护理"),
        .init(term: "治脱发", category: "医疗功效词", reason: "涉疾病治疗宣称", suggestion: "减少断发护理"),
        .init(term: "祛斑", category: "医疗功效词", reason: "需特字号许可，易被判夸大功效", suggestion: "均匀提亮肤感"),
        .init(term: "七天美白", category: "医疗功效词", reason: "具体天数效用承诺高危", suggestion: "坚持护理肤色更透亮"),
        .init(term: "永不反弹", category: "医疗功效词", reason: "绝对效果承诺禁词", suggestion: "维持状态更稳"),
        .init(term: "治疗失眠", category: "医疗功效词", reason: "涉医学诊断治疗词", suggestion: "帮助睡前放松"),
        .init(term: "排毒养颜", category: "医疗功效词", reason: "伪科学/功效夸张词易限流", suggestion: "日常保养"),
        .init(term: "疏通经络", category: "医疗功效词", reason: "养生内容常被判伪医疗宣称", suggestion: "日常拉伸放松"),
        .init(term: "调理内分泌", category: "医疗功效词", reason: "医学生理干预词", suggestion: "规律作息调节"),
        .init(term: "延年益寿", category: "医疗功效词", reason: "违规保健夸大宣称", suggestion: "保持健康节奏"),
        .init(term: "处方级", category: "医疗功效词", reason: "禁止借助医疗等级背书", suggestion: "高浓度配比"),
        .init(term: "医用级", category: "医疗功效词", reason: "无械字号备案禁提医用", suggestion: "洁净安心标准"),
        .init(term: "立竿见影", category: "医疗功效词", reason: "快速起效夸张承诺词", suggestion: "上手体验很快明显"),
        .init(term: "一次见效", category: "医疗功效词", reason: "功效保证禁词", suggestion: "用完感受比较直观"),

        // 3. 导流诱导词
        .init(term: "加微信", category: "导流诱导词", reason: "抖音/小红书极高危站外导流违禁词", suggestion: "评论区交流"),
        .init(term: "加我微信", category: "导流诱导词", reason: "直接触发私域导流限流/封号", suggestion: "留言告诉我"),
        .init(term: "加V", category: "导流诱导词", reason: "常见微信谐音变体仍会被识别限流", suggestion: "看置顶说明"),
        .init(term: "加v", category: "导流诱导词", reason: "常见微信谐音变体", suggestion: "看置顶说明"),
        .init(term: "微信号", category: "导流诱导词", reason: "站外联系方式高危词", suggestion: "站内沟通"),
        .init(term: "vx", category: "导流诱导词", reason: "常见导流缩写易被截断推荐", suggestion: "站内私信"),
        .init(term: "VX", category: "导流诱导词", reason: "常见导流缩写易被截断推荐", suggestion: "站内私信"),
        .init(term: "威信", category: "导流诱导词", reason: "微信同音导流变体", suggestion: "站内沟通"),
        .init(term: "卫星号", category: "导流诱导词", reason: "微信常见谐音替代已被风控识别", suggestion: "站内留言"),
        .init(term: "私信领", category: "导流诱导词", reason: "批量诱导私信易被判引流", suggestion: "看视频里演示的步骤"),
        .init(term: "私信我发你", category: "导流诱导词", reason: "常见引流话术易限流", suggestion: "我把要点放字幕里"),
        .init(term: "进群", category: "导流诱导词", reason: "站外社群导流风险词", suggestion: "一起交流"),
        .init(term: "扫码添加", category: "导流诱导词", reason: "诱导站外跳转", suggestion: "关注后续更新"),
        .init(term: "二维码", category: "导流诱导词", reason: "视频或文案提二维码易受风控检查", suggestion: "相关主页说明"),
        .init(term: "联系方式", category: "导流诱导词", reason: "涉站外交易联系方式导流", suggestion: "公开信息处了解"),
        .init(term: "电话联系", category: "导流诱导词", reason: "站外导流高危", suggestion: "平台内联系"),
        .init(term: "公众号", category: "导流诱导词", reason: "跨平台引流易降权", suggestion: "主页合集"),
        .init(term: "小红书搜", category: "导流诱导词", reason: "跨平台导流常遭限流", suggestion: "去合集里翻"),
        .init(term: "去淘宝", category: "导流诱导词", reason: "跨平台电商导流极易限流", suggestion: "按名字搜同款"),
        .init(term: "去拼多多", category: "导流诱导词", reason: "跨平台导流易限流", suggestion: "自行比价选择"),
        .init(term: "闲鱼搜", category: "导流诱导词", reason: "站外交易平台引导", suggestion: "对比二手成色"),
        .init(term: "点击左下角购买", category: "导流诱导词", reason: "未挂车口播诱导点击易判异常", suggestion: "感兴趣可自己对照看看"),
        .init(term: "必须点赞", category: "导流诱导词", reason: "强制互动/拟点赞违规引导", suggestion: "觉得实用可以留着对照"),
        .init(term: "不点赞", category: "导流诱导词", reason: "反向诱导互动易限流", suggestion: "按需收藏"),
        .init(term: "一键三连", category: "导流诱导词", reason: "跨平台诱导互动话术（非B站慎用）", suggestion: "方便的话点个关注"),
        .init(term: "转发给朋友领", category: "导流诱导词", reason: "诱导分享利诱话术", suggestion: "有需要可以保存备用"),
        .init(term: "免费送", category: "导流诱导词", reason: "无实体保障的诱导互动风险词", suggestion: "公开整理好给你参考"),
        .init(term: "白嫖", category: "导流诱导词", reason: "低俗营销感词汇", suggestion: "免费试用"),
        .init(term: "扣1发你", category: "导流诱导词", reason: "诱导评论刷量话术易被降权", suggestion: "疑问放评论区我们讨论"),
        .init(term: "评论区扣", category: "导流诱导词", reason: "套路刷评论引流话术", suggestion: "评论区聊聊你的做法"),

        // 4. 收益承诺词
        .init(term: "稳赚不赔", category: "收益承诺词", reason: "严重金融/副业虚假收益承诺", suggestion: "降低试错成本"),
        .init(term: "稳赚", category: "收益承诺词", reason: "绝对盈利承诺高危词", suggestion: "比较稳妥"),
        .init(term: "躺赚", category: "收益承诺词", reason: "极易被风控识别为割韭菜话术", suggestion: "减少重复手动操作"),
        .init(term: "日入过千", category: "收益承诺词", reason: "具体日收益承诺必限流/封号", suggestion: "提升接单效率"),
        .init(term: "日入过万", category: "收益承诺词", reason: "具体暴富承诺红线", suggestion: "做好稳定变现"),
        .init(term: "月入十万", category: "收益承诺词", reason: "具体高收入诱导词", suggestion: "放大规模产出"),
        .init(term: "月入过万", category: "收益承诺词", reason: "副业变现夸张承诺高频封禁词", suggestion: "多份稳定副业收入"),
        .init(term: "年入百万", category: "收益承诺词", reason: "暴富诱导红线词", suggestion: "把业务做扎实"),
        .init(term: "保本", category: "收益承诺词", reason: "涉非法金融承诺用语", suggestion: "控制投入成本"),
        .init(term: "保赚", category: "收益承诺词", reason: "违规收益保证词", suggestion: "先跑通最小样本"),
        .init(term: "零成本创业", category: "收益承诺词", reason: "零门槛致富诱导词", suggestion: "低起步门槛尝试"),
        .init(term: "零门槛赚钱", category: "收益承诺词", reason: "副业引流高频限流词", suggestion: "新手也能从头学"),
        .init(term: "有手就行", category: "收益承诺词", reason: "虚假低难度收益诱骗风险词", suggestion: "按步骤就能上手"),
        .init(term: "无脑操作", category: "收益承诺词", reason: "低俗夸张引流词", suggestion: "流程很顺手"),
        .init(term: "包回本", category: "收益承诺词", reason: "违规承诺收益回收", suggestion: "算清实际投入产出"),
        .init(term: "回本快", category: "收益承诺词", reason: "涉投资回报保证词", suggestion: "投入周期相对短"),
        .init(term: "翻倍收益", category: "收益承诺词", reason: "金融收益承诺高危词", suggestion: "明显提升回报率"),
        .init(term: "暴富", category: "收益承诺词", reason: "平台反炫富/反欺诈重点监控词", suggestion: "稳步攒经验"),
        .init(term: "财富自由", category: "收益承诺词", reason: "常见营销割韭菜联想词", suggestion: "拥有更从容的收入来源"),
        .init(term: "内幕消息", category: "收益承诺词", reason: "严重金融及信息违规词", suggestion: "公开信息分析"),
        .init(term: "带单", category: "收益承诺词", reason: "非法金融导流禁词", suggestion: "分享个人复盘"),
        .init(term: "副业刚需", category: "收益承诺词", reason: "高频知识付费套路词易被冷启动压制", suggestion: "业余技能补充"),
        .init(term: "包过", category: "收益承诺词", reason: "考试/资质担保承诺红线", suggestion: "提升通过概率"),
        .init(term: "百分百成交", category: "收益承诺词", reason: "销售绝对结果承诺", suggestion: "转化比之前更稳"),
        .init(term: "一夜爆红", category: "收益承诺词", reason: "夸大流量结果词", suggestion: "快速起量"),
        .init(term: "必火", category: "收益承诺词", reason: "流量结果绝对担保词", suggestion: "更容易拿到曝光"),
        .init(term: "保证爆款", category: "收益承诺词", reason: "代运营类高频违禁承诺", suggestion: "提高跑出爆款的几率"),
        .init(term: "十天学会变现", category: "收益承诺词", reason: "速成收益承诺词", suggestion: "用小项目快速跑通闭环"),
        .init(term: "闭眼冲", category: "收益承诺词", reason: "冲动消费诱导词（带货慎用）", suggestion: "按自己实际需求挑")
    ]

    static func scan(_ text: String, customTerms: [String] = []) -> [ComplianceHit] {
        guard !text.isEmpty else { return [] }
        var rules = builtInRules
        for custom in customTerms {
            let clean = custom.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { continue }
            rules.append(LexiconRule(
                term: clean,
                category: "自定义避讳词",
                reason: "命中你自定义添加的避讳词",
                suggestion: "（建议口语改写）"
            ))
        }
        // Scan longest terms first so compound terms match before shorter substrings.
        let sortedRules = rules.sorted { $0.term.count > $1.term.count }
        var hits: [ComplianceHit] = []
        for rule in sortedRules {
            var searchStart = text.startIndex
            while searchStart < text.endIndex,
                  let found = text.range(of: rule.term, options: [.caseInsensitive], range: searchStart..<text.endIndex) {
                let overlapsExisting = hits.contains { $0.range.overlaps(found) }
                if !overlapsExisting {
                    hits.append(ComplianceHit(
                        id: UUID(),
                        term: rule.term,
                        category: rule.category,
                        reason: rule.reason,
                        suggestion: rule.suggestion,
                        range: found
                    ))
                    searchStart = found.upperBound
                } else {
                    searchStart = found.lowerBound < text.endIndex ? text.index(after: found.lowerBound) : text.endIndex
                }
            }
        }
        return hits.sorted { $0.range.lowerBound < $1.range.lowerBound }
    }

    static func applySafeReplacements(to text: String, customTerms: [String] = []) -> (text: String, replacedCount: Int) {
        let hits = scan(text, customTerms: customTerms)
        guard !hits.isEmpty else { return (text, 0) }
        var mutable = text
        var replaced = 0
        for hit in hits.reversed() {
            if hit.category == "自定义避讳词" { continue }
            let replacement = hit.suggestion.components(separatedBy: "/").first ?? hit.suggestion
            mutable.replaceSubrange(hit.range, with: replacement)
            replaced += 1
        }
        return (mutable, replaced)
    }

    /// Formats a script into clean, short spoken lines suitable for comfortable teleprompter reading.
    static func formatForTeleprompter(_ text: String, maxCharsPerLine: Int = 16) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let limit = max(8, maxCharsPerLine)
        let separators = CharacterSet(charactersIn: "。！？；…!?\n")
        let clauses = trimmed.components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var lines: [String] = []
        for clause in clauses {
            let subParts = clause.components(separatedBy: CharacterSet(charactersIn: "，,"))
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            for part in subParts {
                if part.count <= limit {
                    lines.append(part)
                } else {
                    var current = ""
                    for ch in part {
                        current.append(ch)
                        if current.count >= limit {
                            lines.append(current)
                            current = ""
                        }
                    }
                    if !current.isEmpty {
                        lines.append(current)
                    }
                }
            }
        }
        return lines.joined(separator: "\n")
    }

    static func estimatedSpeakingSeconds(for text: String) -> Int {
        let spokenCount = text.filter { !$0.isWhitespace && !$0.isNewline && !$0.isPunctuation }.count
        guard spokenCount > 0 else { return 0 }
        return max(1, Int(ceil(Double(spokenCount) / 4.2)))
    }
}

enum CopywritingMode: String, CaseIterable, Identifiable, Sendable {
    case dedupRewrite = "口播去重改写"
    case hooks = "爆款开头钩子"
    case titlesAndTags = "标题与话题"
    case oralShorten = "精炼口语化"
    case complianceRewrite = "合规去敏改写"
    case custom = "自定义指令"

    var id: String { rawValue }

    var systemInstruction: String {
        switch self {
        case .dedupRewrite:
            return "你是资深短视频口播编辑。请保留原核心信息与真实细节，彻底重组句式、切换口语表达节奏以降低文案重复度，不编造原稿没有的数据。"
        case .hooks:
            return "你是短视频前3秒完播率顾问。请基于原稿核心痛点，生成 5 个不同切入角度（悬念、反常识、避坑、痛点共鸣、实测对比）的口播开头黄金句。"
        case .titlesAndTags:
            return "你是抖音/小红书运营编辑。请基于原稿生成 5 组高点击标题+合规标签组合，严禁使用极限词、导流词和收益承诺词。"
        case .oralShorten:
            return "你是口播节奏总监。请把输入文稿压缩成一口气能读顺的短句口播稿，每句尽量不超过15字，保留关键事实。"
        case .complianceRewrite:
            return "你是平台内容合规审核编辑。请将原稿中所有极限绝对词、医疗功效词、导流词、收益承诺词平滑替换为自然、合规且不损失表达力的口语说法。"
        case .custom:
            return "你是自媒体助手内置创作编辑。请严格按用户要求改写并输出可直接使用的中文文案，不要输出多余寒暄。"
        }
    }
}

enum CopywritingError: LocalizedError {
    case emptyInput
    case missingAPIKey
    case invalidEndpoint
    case insecureEndpoint
    case emptyResponse
    case serverError(Int, String)

    var errorDescription: String? {
        switch self {
        case .emptyInput:
            return "请先输入或导入需要二创的原始文案。"
        case .missingAPIKey:
            return "当前未配置该服务商的 API Key。"
        case .invalidEndpoint:
            return "模型接口地址格式无效，请检查是否以 https:// 或 http:// 开头。"
        case .insecureEndpoint:
            return "公网大模型接口必须使用 https:// 加密连接（仅本机 localhost 或局域网地址允许 http://）。"
        case .emptyResponse:
            return "模型返回为空，请更换指令或稍后重试。"
        case .serverError(let code, let detail):
            return detail.isEmpty ? "接口请求失败（HTTP \(code)）。" : "接口请求失败（HTTP \(code)）：\(detail)"
        }
    }
}

enum CopywritingEngine {
    struct Output: Sendable, Equatable {
        let text: String
        let engineLabel: String
        let usedOfflineFallback: Bool
    }

    struct ChatCompletionRequest: Encodable {
        struct Message: Encodable {
            let role: String
            let content: String
        }
        let model: String
        let messages: [Message]
        let temperature: Double
    }

    static func buildOpenAIChatBody(model: String, systemPrompt: String, userPrompt: String) throws -> Data {
        let payload = ChatCompletionRequest(
            model: model,
            messages: [
                .init(role: "system", content: systemPrompt),
                .init(role: "user", content: userPrompt)
            ],
            temperature: 0.7
        )
        return try JSONEncoder().encode(payload)
    }

    static func isLocalOrPrivateHost(_ rawHost: String) -> Bool {
        let host = rawHost.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if host == "localhost" || host == "127.0.0.1" || host == "::1" || host.hasSuffix(".local") {
            return true
        }
        let octets = host.split(separator: ".").compactMap { Int($0) }
        guard octets.count == 4, octets.allSatisfy({ (0...255).contains($0) }) else {
            return false
        }
        if octets[0] == 10 { return true }
        if octets[0] == 172 && (16...31).contains(octets[1]) { return true }
        if octets[0] == 192 && octets[1] == 168 { return true }
        if octets[0] == 127 { return true }
        return false
    }

    static func resolveEndpointURL(baseURL: String) throws -> URL {
        var cleaned = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasSuffix("/") { cleaned.removeLast() }
        if !cleaned.lowercased().hasSuffix("/chat/completions") {
            cleaned += "/chat/completions"
        }
        guard let url = URL(string: cleaned),
              let scheme = url.scheme?.lowercased(),
              ["https", "http"].contains(scheme),
              let host = url.host,
              !host.isEmpty else {
            throw CopywritingError.invalidEndpoint
        }
        if scheme == "http" && !isLocalOrPrivateHost(host) {
            throw CopywritingError.insecureEndpoint
        }
        return url
    }

    static func generate(
        input: String,
        mode: CopywritingMode,
        customInstruction: String,
        hits: [ComplianceHit],
        customTerms: [String],
        provider: BYOKProvider,
        baseURL: String,
        modelName: String,
        apiKey: String?
    ) async throws -> Output {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw CopywritingError.emptyInput }
        try Task.checkCancellation()

        let hitNote = hits.isEmpty
            ? "未检出内置违禁词。"
            : "已检出违禁词：" + hits.map(\.term).prefix(12).joined(separator: "、") + "，请务必替换合规说法。"
        let extra = customInstruction.trimmingCharacters(in: .whitespacesAndNewlines)
        let userPrompt = """
        任务模式：\(mode.rawValue)
        \(extra.isEmpty ? "" : "补充要求：\(extra)\n")合规提示：\(hitNote)
        原文如下：
        \(trimmed)
        """

        if let key = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            let trimmedModel = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
            let reply = try await callOpenAICompatible(
                baseURL: baseURL,
                model: trimmedModel.isEmpty ? provider.defaultModel : trimmedModel,
                apiKey: key,
                systemPrompt: mode.systemInstruction,
                userPrompt: userPrompt,
                timeoutSeconds: 60
            )
            return Output(text: reply, engineLabel: "自备 Key · \(provider.displayName)", usedOfflineFallback: false)
        }

        #if canImport(FoundationModels) && os(iOS)
        if #available(iOS 26.0, *), SystemLanguageModel.default.availability == .available {
            do {
                let session = LanguageModelSession(instructions: mode.systemInstruction)
                let response = try await session.respond(to: userPrompt)
                try Task.checkCancellation()
                let content = response.content.trimmingCharacters(in: .whitespacesAndNewlines)
                if !content.isEmpty {
                    return Output(text: content, engineLabel: "Apple 智能（本机）", usedOfflineFallback: false)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Guardrail / context / transient system-model errors fall back cleanly to deterministic offline rules.
            }
        }
        #endif

        let offline = offlineRuleGenerate(input: trimmed, mode: mode, customTerms: customTerms)
        return Output(text: offline, engineLabel: "本机规则免费版（未填外部 Key）", usedOfflineFallback: true)
    }

    static func callOpenAICompatible(
        baseURL: String,
        model: String,
        apiKey: String,
        systemPrompt: String,
        userPrompt: String,
        timeoutSeconds: TimeInterval = 60
    ) async throws -> String {
        let url = try resolveEndpointURL(baseURL: baseURL)
        var request = URLRequest(url: url, timeoutInterval: timeoutSeconds)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        request.httpBody = try buildOpenAIChatBody(model: cleanModel, systemPrompt: systemPrompt, userPrompt: userPrompt)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw CancellationError()
        }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else {
            throw CopywritingError.emptyResponse
        }
        guard (200...299).contains(http.statusCode) else {
            let errDetail = parseAPIErrorMessage(from: data)
            throw CopywritingError.serverError(http.statusCode, errDetail)
        }
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let baseResp = json["base_resp"] as? [String: Any],
           let statusCode = baseResp["status_code"] as? Int,
           statusCode != 0 {
            let msg = (baseResp["status_msg"] as? String) ?? ""
            throw CopywritingError.serverError(statusCode, String(msg.prefix(120)))
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let first = choices.first,
              let message = first["message"] as? [String: Any],
              let content = message["content"] as? String else {
            let errDetail = parseAPIErrorMessage(from: data)
            if !errDetail.isEmpty {
                throw CopywritingError.serverError(http.statusCode, errDetail)
            }
            throw CopywritingError.emptyResponse
        }
        let cleaned = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { throw CopywritingError.emptyResponse }
        return cleaned
    }

    static func parseAPIErrorMessage(from data: Data) -> String {
        guard let parsed = try? JSONSerialization.jsonObject(with: data) else { return "" }
        let dict: [String: Any]?
        if let obj = parsed as? [String: Any] {
            dict = obj
        } else if let arr = parsed as? [[String: Any]], let first = arr.first {
            dict = first
        } else {
            dict = nil
        }
        guard let json = dict else { return "" }
        if let err = json["error"] as? [String: Any], let msg = err["message"] as? String {
            return String(msg.prefix(120))
        }
        if let baseResp = json["base_resp"] as? [String: Any],
           let msg = baseResp["status_msg"] as? String, !msg.isEmpty {
            return String(msg.prefix(120))
        }
        if let msg = json["message"] as? String {
            return String(msg.prefix(120))
        }
        return ""
    }

    static func offlineRuleGenerate(input: String, mode: CopywritingMode, customTerms: [String]) -> String {
        let sanitized = ComplianceChecker.applySafeReplacements(to: input, customTerms: customTerms).text
        let lines = ComplianceChecker.formatForTeleprompter(sanitized, maxCharsPerLine: 16)
            .components(separatedBy: .newlines)
            .filter { !$0.isEmpty }
        let lead = lines.first ?? String(sanitized.prefix(18))

        switch mode {
        case .complianceRewrite:
            return sanitized
        case .oralShorten:
            return lines.joined(separator: "\n")
        case .hooks:
            return """
            1. 很多人做到「\(lead)」这一步就直接卡住了，其实换个顺序立刻顺很多。
            2. 先别急着照搬！关于「\(lead)」，我踩完坑才发现真正关键的是后面这一步。
            3. 如果你最近也在折腾「\(lead)」，这三条实操细节能少走一半弯路。
            4. 一句话讲透：做好「\(lead)」，核心不在堆时间，而在动作顺序对不对。
            5. 先看结果再动手——关于「\(lead)」，按这套本机方法走一遍你就懂了。
            """
        case .titlesAndTags:
            let shortLead = String(lead.prefix(16))
            return """
            1. \(shortLead)：这套少踩坑做法建议先收藏
            2. 亲测有用的干货：把\(shortLead)一次讲明白
            3. 别再白忙活！看懂\(shortLead)的3个关键点
            4. 手机上就能搞定：\(shortLead)实操记录
            5. 真实复盘｜\(shortLead)到底值不值得试？

            推荐话题：#干货分享 #实操记录 #效率工具 #口播避坑 #自媒体日常
            """
        case .dedupRewrite, .custom:
            let body = lines.enumerated().map { idx, line -> String in
                if idx == 0 { return "先把重点说在前面：" + line }
                if idx == lines.count - 1 { return "总结一下：" + line }
                return line
            }.joined(separator: "\n")
            return body + "\n\n（当前为离线规则重排版本；在右上角「AI 引擎配置」填入个人 DeepSeek / 豆包 Key 后，可生成更自然的深度语义改写。）"
        }
    }
}

struct CopywritingStudioView: View {
    @Binding var draftText: String
    let recentTranscripts: [SavedTranscript]
    let currentTranscriptText: String?
    @ObservedObject var byokStore: BYOKSettingsStore
    let isOnline: Bool
    let onSaveTranscript: (String, String) -> Bool
    let onSendToTeleprompter: (String) -> Void
    var onBYOKSheetChange: ((Bool) -> Void)? = nil

    @State private var mode: CopywritingMode = .dedupRewrite
    @State private var customInstruction = ""
    @State private var outputText = ""
    @State private var usedEngineLabel = ""
    @State private var statusMessage: String?
    @State private var errorMessage: String?
    @State private var showHitsDetail = false
    @State private var showBYOKSheet = false
    @State private var generatingTask: Task<Void, Never>?
    @State private var generateGeneration: UInt64 = 0
    @FocusState private var editorFocused: Bool

    private let accent = Color(red: 0.0, green: 0.478, blue: 1.0)

    private var complianceHits: [ComplianceHit] {
        ComplianceChecker.scan(draftText, customTerms: byokStore.customForbiddenWords)
    }

    private var outputComplianceHits: [ComplianceHit] {
        ComplianceChecker.scan(outputText, customTerms: byokStore.customForbiddenWords)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            sourceInputCard
            complianceCard
            modeAndEngineCard
            if !outputText.isEmpty {
                outputCard
            }
        }
        .sheet(isPresented: $showBYOKSheet) {
            BYOKSettingsSheet(store: byokStore)
        }
        .onChange(of: showBYOKSheet) { _, isOpen in
            onBYOKSheetChange?(isOpen)
        }
        .onDisappear {
            generatingTask?.cancel()
            generatingTask = nil
            onBYOKSheetChange?(false)
        }
    }

    private var sourceInputCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("原始文案", systemImage: "doc.text.fill")
                    .font(.subheadline.weight(.bold))
                Spacer()
                if let current = currentTranscriptText, !current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button("导入当前文案") {
                        draftText = current
                        statusMessage = "已载入当前提取文案。"
                    }
                    .font(.caption.weight(.semibold))
                }
                if !recentTranscripts.isEmpty {
                    Menu("从历史导入") {
                        ForEach(recentTranscripts.prefix(8)) { item in
                            Button(item.title) {
                                draftText = item.result.transcript
                                statusMessage = "已导入「\(item.title)」。"
                            }
                        }
                    }
                    .font(.caption.weight(.semibold))
                }
            }

            TextEditor(text: $draftText)
                .focused($editorFocused)
                .frame(minHeight: 130, maxHeight: 220)
                .padding(8)
                .background(Color(red: 0.96, green: 0.97, blue: 0.99), in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.black.opacity(0.08), lineWidth: 1))
                .overlay(alignment: .topLeading) {
                    if draftText.isEmpty {
                        Text("输入或粘贴你的口播文案，支持违禁词一键替换与去重改写…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 16)
                            .allowsHitTesting(false)
                    }
                }

            HStack {
                let secs = ComplianceChecker.estimatedSpeakingSeconds(for: draftText)
                Text("\(draftText.count) 字 · 约 \(secs) 秒口播")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                #if canImport(UIKit)
                Button("粘贴") {
                    if let s = UIPasteboard.general.string, !s.isEmpty {
                        draftText = s
                    }
                }
                .font(.caption.weight(.semibold))
                #endif
                if !draftText.isEmpty {
                    Button("清空", role: .destructive) {
                        draftText = ""
                        outputText = ""
                        statusMessage = nil
                    }
                    .font(.caption.weight(.semibold))
                }
                if editorFocused {
                    Button("收起键盘") { editorFocused = false }
                        .font(.caption.weight(.semibold))
                }
            }
        }
        .padding(14)
        .background(.white.opacity(0.92), in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.black.opacity(0.06), lineWidth: 1))
    }

    private var complianceCard: some View {
        let hits = complianceHits
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: hits.isEmpty ? "checkmark.shield.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(hits.isEmpty ? Color(red: 0.06, green: 0.65, blue: 0.44) : Color(red: 0.88, green: 0.46, blue: 0.08))
                Text(hits.isEmpty ? "本机违禁词检测：未发现高危词" : "本机检出 \(hits.count) 处敏感/违禁词")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if !hits.isEmpty {
                    Button("一键替换") {
                        let replaced = ComplianceChecker.applySafeReplacements(
                            to: draftText,
                            customTerms: byokStore.customForbiddenWords
                        )
                        draftText = replaced.text
                        statusMessage = replaced.replacedCount > 0 ? "已合规替换 \(replaced.replacedCount) 处词语。" : "自定义避讳词请手动调整说法。"
                    }
                    .font(.caption.weight(.bold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.orange.opacity(0.14), in: Capsule())
                }
            }
            if !hits.isEmpty {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { showHitsDetail.toggle() }
                } label: {
                    HStack {
                        Text(hits.prefix(4).map(\.term).joined(separator: "、") + (hits.count > 4 ? " 等" : ""))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Image(systemName: showHitsDetail ? "chevron.up" : "chevron.down")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)

                if showHitsDetail {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(hits.prefix(12)) { hit in
                            VStack(alignment: .leading, spacing: 2) {
                                HStack {
                                    Text("「\(hit.term)」")
                                        .font(.caption.bold())
                                        .foregroundStyle(.red)
                                    Text(hit.category)
                                        .font(.caption2)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.orange.opacity(0.12), in: Capsule())
                                    Spacer()
                                    Text("建议：\(hit.suggestion)")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(Color(red: 0.05, green: 0.50, blue: 0.35))
                                }
                                Text(hit.reason)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 3)
                        }
                    }
                }
            }
        }
        .padding(14)
        .background(.white.opacity(0.92), in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(hits.isEmpty ? Color.green.opacity(0.20) : Color.orange.opacity(0.32), lineWidth: 1))
    }

    private var modeAndEngineCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("二创目标")
                    .font(.subheadline.weight(.bold))
                Spacer()
                Button {
                    showBYOKSheet = true
                } label: {
                    Label(byokStore.activeEngineSummary, systemImage: "cpu")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(accent.opacity(0.10), in: Capsule())
                }
                .buttonStyle(.plain)
            }

            let modeColumns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 3)
            LazyVGrid(columns: modeColumns, spacing: 8) {
                ForEach(CopywritingMode.allCases) { item in
                    let selected = (mode == item)
                    Button {
                        mode = item
                    } label: {
                        Text(item.rawValue)
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.82)
                            .frame(maxWidth: .infinity, minHeight: 34)
                            .padding(.horizontal, 6)
                            .foregroundStyle(selected ? .white : Color(red: 0.12, green: 0.16, blue: 0.24))
                            .background(selected ? accent : Color(red: 0.94, green: 0.96, blue: 0.99), in: RoundedRectangle(cornerRadius: 10))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10)
                                    .stroke(selected ? accent : Color.black.opacity(0.06), lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }

            if mode == .custom {
                TextField("输入自定义要求（如：改成幽默探店语气、控制在150字内）", text: $customInstruction)
                    .textFieldStyle(.roundedBorder)
                    .font(.subheadline)
            }

            if byokStore.hasSavedKey && !isOnline {
                Text("当前处于离线状态，生成外部大模型文案需要网络连接，或清空 Key 使用本机引擎。")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            let isButtonDisabled = draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || generatingTask != nil
            HStack(spacing: 10) {
                Button {
                    startGenerate()
                } label: {
                    HStack {
                        if generatingTask != nil {
                            ProgressView().tint(Color(red: 0.30, green: 0.37, blue: 0.48))
                            Text("正在生成…")
                        } else {
                            Image(systemName: "sparkles")
                            Text(draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "请先输入或粘贴文案后生成" : "生成二创文案")
                        }
                    }
                    .font(.subheadline.bold())
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 44)
                    .foregroundStyle(isButtonDisabled ? Color(red: 0.30, green: 0.37, blue: 0.48) : .white)
                    .background {
                        if isButtonDisabled {
                            RoundedRectangle(cornerRadius: 12)
                                .fill(Color(red: 0.87, green: 0.90, blue: 0.96))
                        } else {
                            CopywritingActionSheenBackground(tint: accent, cornerRadius: 12)
                        }
                    }
                }
                .disabled(isButtonDisabled)

                if generatingTask != nil {
                    Button("取消", role: .cancel) {
                        generateGeneration &+= 1
                        generatingTask?.cancel()
                        generatingTask = nil
                        statusMessage = "已取消生成。"
                    }
                    .frame(minHeight: 44)
                    .padding(.horizontal, 14)
                    .background(Color.black.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
                }
            }

            if let errorMessage {
                Text(errorMessage).font(.footnote).foregroundStyle(.red)
            } else if let statusMessage {
                Text(statusMessage).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .background(.white.opacity(0.92), in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.black.opacity(0.06), lineWidth: 1))
    }

    private var outputCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("二创结果", systemImage: "wand.and.stars")
                    .font(.subheadline.weight(.bold))
                Spacer()
                if !usedEngineLabel.isEmpty {
                    Text(usedEngineLabel)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }

            Text(outputText)
                .font(.subheadline)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(Color(red: 0.96, green: 0.98, blue: 1.0), in: RoundedRectangle(cornerRadius: 12))

            let outHits = outputComplianceHits
            if !outHits.isEmpty {
                Text("提示：结果仍含 \(outHits.count) 处敏感词（\(outHits.prefix(3).map(\.term).joined(separator: "、"))），建议留意。")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }

            HStack(spacing: 10) {
                #if canImport(UIKit)
                Button {
                    UIPasteboard.general.string = outputText
                    statusMessage = "已复制二创文案。"
                } label: {
                    Label("复制结果", systemImage: "doc.on.doc")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 40)
                }
                .buttonStyle(.bordered)
                #endif

                Button {
                    if onSaveTranscript(outputText, "二创·\(mode.rawValue)") {
                        statusMessage = "已存入文稿记录。"
                        errorMessage = nil
                    } else {
                        errorMessage = "写入文稿记录失败，请检查存储空间后重试。"
                    }
                } label: {
                    Label("存为记录", systemImage: "tray.and.arrow.down")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 40)
                }
                .buttonStyle(.bordered)

                Button {
                    onSendToTeleprompter(outputText)
                } label: {
                    Label("送进提词器", systemImage: "text.viewfinder")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 40)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(14)
        .background(.white.opacity(0.95), in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(accent.opacity(0.24), lineWidth: 1))
    }

    private func startGenerate() {
        generatingTask?.cancel()
        generateGeneration &+= 1
        let gen = generateGeneration
        editorFocused = false
        errorMessage = nil
        statusMessage = nil
        let snapshot = draftText
        let currentMode = mode
        let instruction = customInstruction
        let hits = complianceHits
        let customTerms = byokStore.customForbiddenWords
        let provider = byokStore.provider
        let baseURL = byokStore.baseURL
        let modelName = byokStore.modelName
        let apiKey = byokStore.savedAPIKey

        generatingTask = Task {
            defer {
                if generateGeneration == gen {
                    generatingTask = nil
                }
            }
            do {
                let result = try await CopywritingEngine.generate(
                    input: snapshot,
                    mode: currentMode,
                    customInstruction: instruction,
                    hits: hits,
                    customTerms: customTerms,
                    provider: provider,
                    baseURL: baseURL,
                    modelName: modelName,
                    apiKey: apiKey
                )
                guard !Task.isCancelled, generateGeneration == gen else { return }
                outputText = result.text
                usedEngineLabel = result.engineLabel
                if result.usedOfflineFallback {
                    statusMessage = "已用本机规则引擎免费完成排版/改写。"
                }
            } catch is CancellationError {
            } catch let urlError as URLError where urlError.code == .cancelled {
            } catch {
                if generateGeneration == gen && !Task.isCancelled {
                    errorMessage = error.localizedDescription
                }
            }
        }
    }
}

struct BYOKSettingsSheet: View {
    @ObservedObject var store: BYOKSettingsStore
    @Environment(\.dismiss) private var dismiss
    @State private var draftProvider: BYOKProvider = .deepseek
    @State private var draftBaseURL = ""
    @State private var draftModelName = ""
    @State private var draftAPIKey = ""
    @State private var draftHasSavedKey = false
    @State private var draftCustomWords = ""
    @State private var loadedInitial = false
    @State private var testOutput: String?
    @State private var testIsError = false
    @State private var testing = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        Text("Apple 智能（系统端侧）")
                        Spacer()
                        Text(store.isAppleIntelligenceAvailable ? "已就绪 · 免费打底" : "当前设备暂不可用")
                            .font(.caption)
                            .foregroundStyle(store.isAppleIntelligenceAvailable ? .green : .secondary)
                    }
                    Text("不填写任何 API Key 时，默认优先使用 iOS 26+ Apple 智能，或纯本机违禁词与节奏引擎免费处理。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } header: { Text("免费打底引擎") }

                Section {
                    Picker("模型服务商", selection: $draftProvider) {
                        ForEach(BYOKProvider.allCases) { p in
                            Text(p.displayName).tag(p)
                        }
                    }
                    .disabled(testing)
                    .onChange(of: draftProvider) { _, newProvider in
                        guard loadedInitial else { return }
                        loadDraft(for: newProvider)
                    }
                    SecureField(draftProvider.placeholderKey, text: $draftAPIKey)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                        .disabled(testing)
                    TextField("接口地址 (Base URL)", text: $draftBaseURL)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        #endif
                        .disabled(testing)
                    TextField("模型名称", text: $draftModelName)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .disabled(testing)

                    Button {
                        Task {
                            testing = true
                            testOutput = nil
                            let res = await store.testConnection(
                                provider: draftProvider,
                                baseURL: draftBaseURL,
                                modelName: draftModelName,
                                apiKeyInput: draftAPIKey,
                                customForbiddenWordsText: draftCustomWords
                            )
                            testing = false
                            switch res {
                            case .success(let msg):
                                draftHasSavedKey = store.hasSavedKey
                                draftBaseURL = store.baseURL
                                draftModelName = store.modelName
                                testIsError = false
                                testOutput = msg
                            case .failure(let err):
                                testIsError = true
                                testOutput = err.localizedDescription
                            }
                        }
                    } label: {
                        if testing {
                            HStack { ProgressView(); Text("正在测试连接…") }
                        } else {
                            Text("保存并测试连接")
                        }
                    }
                    .disabled(testing)

                    if draftHasSavedKey {
                        Button("清除当前服务商 Key", role: .destructive) {
                            store.clearKey(for: draftProvider)
                            draftAPIKey = ""
                            draftHasSavedKey = false
                            testIsError = false
                            testOutput = "已从本机钥匙串移除 Key。"
                        }
                        .disabled(testing)
                    }
                    if let testOutput {
                        Text(testOutput)
                            .font(.caption)
                            .foregroundStyle(testIsError ? .red : .green)
                    }
                } header: {
                    Text("自备大模型 Key（BYOK）")
                } footer: {
                    Text(draftProvider.helpHint + "\n所有 Key 仅加密保存在你的 iPhone 系统钥匙串（Keychain）内，直连你配置的服务商接口，不经过任何中间服务器。")
                }

                Section {
                    TextField("自定义避讳词（用逗号或换行分隔）", text: $draftCustomWords, axis: .vertical)
                        .lineLimit(2...4)
                        .disabled(testing)
                } header: { Text("自定义违禁词库") }
            }
            .navigationTitle("AI 文案引擎配置")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .interactiveDismissDisabled(testing)
            .onAppear {
                guard !loadedInitial else { return }
                draftProvider = store.provider
                draftCustomWords = store.customForbiddenWordsText
                loadDraft(for: store.provider)
                loadedInitial = true
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                        .disabled(testing)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        do {
                            try store.applyConfig(
                                provider: draftProvider,
                                baseURL: draftBaseURL,
                                modelName: draftModelName,
                                apiKeyInput: draftAPIKey,
                                customForbiddenWordsText: draftCustomWords
                            )
                            dismiss()
                        } catch {
                            testIsError = true
                            testOutput = error.localizedDescription
                        }
                    }
                    .disabled(testing)
                }
            }
        }
    }

    private func loadDraft(for provider: BYOKProvider) {
        let draft = store.draftConfig(for: provider)
        draftBaseURL = draft.baseURL
        draftModelName = draft.modelName
        draftAPIKey = draft.apiKey
        draftHasSavedKey = draft.hasSavedKey
    }
}

private struct CopywritingActionSheenBackground: View {
    let tint: Color
    var cornerRadius: CGFloat = 12
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var sweepProgress: CGFloat = -1.15

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius)
            .fill(
                LinearGradient(
                    colors: [
                        Color(red: 0.05, green: 0.51, blue: 0.99),
                        tint,
                        Color(red: 0.0, green: 0.37, blue: 0.88)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .overlay {
                if !reduceMotion {
                    GeometryReader { proxy in
                        let w = max(proxy.size.width, 120)
                        let h = max(proxy.size.height, 44)
                        LinearGradient(
                            colors: [.clear, .white.opacity(0.20), .white.opacity(0.08), .clear],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: max(46, w * 0.32), height: h * 2.4)
                        .rotationEffect(.degrees(22))
                        .position(x: w * 0.5 + sweepProgress * w * 0.85, y: h * 0.5)
                    }
                    .clipped()
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius)
                    .stroke(
                        LinearGradient(
                            colors: [.white.opacity(0.42), .white.opacity(0.06)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.8
                    )
            )
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onAppear {
                guard !reduceMotion else { return }
                sweepProgress = -1.15
                withAnimation(.easeInOut(duration: 3.8).repeatForever(autoreverses: false)) {
                    sweepProgress = 1.15
                }
            }
    }
}
