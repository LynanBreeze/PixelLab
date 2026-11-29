import Foundation
import ImageIO

/// Calls the company Anthropic-compatible gateway and turns a natural-language
/// request into structured parameter changes for the selected photos.
enum Agent {
    struct Settings {
        let key: String
        let base: String   // e.g. https://api.anthropic.com
        var model: String
        /// Model used to look at photos for suggestions; nil = not chosen.
        var vision: String?
        var visionModel: String { vision ?? Agent.defaultVision }
    }

    /// Order: the user's own key, then the bundled one once unlocked, then ~/.claude/settings.json.
    static func loadSettings() -> Settings? {
        let d = UserDefaults.standard
        let chosen = nonEmpty(d.string(forKey: "agent.model"))
        let vision = nonEmpty(d.string(forKey: "agent.visionModel"))
        if nonEmpty(SecretStore.get()) == nil, let v = Vault.unlocked() {
            let m = chosen ?? v.model
            return Settings(key: v.key, base: v.base, model: m, vision: vision)
        }
        let fb = claudeEnv()
        let key = nonEmpty(SecretStore.get()) ?? fb["ANTHROPIC_API_KEY"]
        var base = nonEmpty(d.string(forKey: "agent.base")) ?? fb["ANTHROPIC_BASE_URL"] ?? "https://api.anthropic.com"
        while base.hasSuffix("/") { base.removeLast() }
        let model = chosen ?? "claude-opus-5-5"
        guard let key, !key.isEmpty else { return nil }
        return Settings(key: key, base: base, model: model, vision: vision)
    }

    static func claudeEnv() -> [String: String] {
        let path = NSHomeDirectory() + "/.claude/settings.json"
        guard let data = FileManager.default.contents(atPath: path),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let env = obj["env"] as? [String: Any]
        else { return [:] }
        return env.compactMapValues { $0 as? String }
    }

    private static func nonEmpty(_ s: String?) -> String? {
        guard let s = s?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return nil }
        return s
    }

    /// The skill shipped in the app bundle; falls back to this short prompt.
    static var skill: String {
        if let u = Bundle.main.url(forResource: "agent-skill", withExtension: "md"),
           let t = try? String(contentsOf: u, encoding: .utf8) { return t }
        return fallbackPrompt
    }

    static let fallbackPrompt = """
    You control PixelLab, a macOS RAW photo editor built on Apple RAW (CIRAWFilter).
    Parameters (units like Lightroom):
    hdr true/false (preserve highlight headroom for EDR displays and HDR exports); hdrHeadroom 0..4 EV (highlight ceiling above SDR white, default 2.0);
    exposure EV -5..5 (0 = as shot); contrast -1..1; boost 0..1 (RAW base curve, default 1);
    highlights/shadows/whites/blacks -1..1; temperature Kelvin 2000..12000 (absolute white balance);
    tint -150..150 (absolute); saturation/vibrance -1..1; sharpness/detail/luminanceNR/colorNR/defringePurple/defringeGreen/defringeRadius 0..1; film grain grainAmount/grainSize/grainRoughness 0..1;
    straighten degrees -15..15; vignette -1..1; style one of none|autumn_film|cool_matte|japanese|teal_orange|bw_classic|fade (a look template: it writes its own changes into the sliders, curves and selective colour); styleAmount 0..1 (template strength).
    You can also use op "curve" with points in 0..1 (or 0..1.5 when hdr is true, where 1.0..1.5 covers HDR highlights +0..+4 EV).
    The user message lists each selected image with its current values.
    Respond ONLY with JSON: {"reply":"<short Chinese reply>","actions":[{"op":"set","image":"<name or *>", <param>:<value>, ...}]}
    Values are absolute targets, not deltas. "image":"*" means every selected image; use per-image actions when images need different values.
    Only include parameters to change. Reply under 40 Chinese characters.
    """

    static func send(userText: String, settings: Settings) async throws -> String {
        extractJSON(try await call(system: skill, content: userText, maxTokens: 2000, settings: settings))
    }

    /// Looks at the current preview and proposes one grading direction, phrased
    /// as something the user could send straight to the chat.
    static func suggest(_ image: CGImage, settings: Settings) async throws -> String {
        guard let jpeg = jpegData(image, maxEdge: 768) else { return "" }
        let content: [[String: Any]] = [
            ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg",
                                         "data": jpeg.base64EncodedString()]],
            ["type": "text", "text": Loc.isChinese ? suggestPrompt : suggestPromptEN],
        ]
        var v = settings
        v.model = settings.visionModel
        let sys = "你是资深调色师，回答简短。"
        let t: String
        do { t = try await call(system: sys, content: content, maxTokens: 120, settings: v) }
        catch where settings.vision == nil {
            // The default vision model may not exist on this endpoint.
            t = try await call(system: sys, content: content, maxTokens: 120, settings: settings)
        }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "「」\"“”"))
            .components(separatedBy: .newlines).first ?? ""
    }

    /// Fast enough (about 2.5 s) for suggestions; falls back to the chat model.
    static let defaultVision = "claude-sonnet-4-6"

    /// Model ids the endpoint offers (GET /v1/models, Anthropic format).
    static func listModels(base: String, key: String) async throws -> [String] {
        var b = base
        while b.hasSuffix("/") { b.removeLast() }
        guard let url = URL(string: b + "/v1/models?limit=1000") else {
            throw NSError(domain: "Agent", code: 2, userInfo: [NSLocalizedDescriptionKey: L("Base URL 无效")])
        }
        var req = URLRequest(url: url)
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue(key, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        let (data, resp) = try await URLSession.shared.data(for: req)
        if let h = resp as? HTTPURLResponse, h.statusCode >= 400 {
            throw NSError(domain: "Agent", code: h.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: L("获取失败（%d）", h.statusCode)])
        }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = obj["data"] as? [[String: Any]] else {
            throw NSError(domain: "Agent", code: 1, userInfo: [NSLocalizedDescriptionKey: L("无法解析模型列表")])
        }
        return list.compactMap { $0["id"] as? String }
    }

    static let suggestPrompt = """
    这是一张正在调色的照片（已包含当前的调整）。看清画面内容和现在的曝光、白平衡、色彩问题，\
    给出最值得做的调色方向。用一句不超过 30 个字的中文，写成用户对调色助手说的话，\
    例如：压暗过曝的天空，提亮人物，整体暖一点。只输出这句话。
    """

    static let suggestPromptEN = """
    This photo is being graded (current edits included). Look at its content and its exposure, \
    white balance and colour problems, and give the single most worthwhile grading direction, \
    as one short sentence (under 12 words) the user would say to a grading assistant, \
    e.g. Darken the blown sky, lift the subject, warm it up a little. Output only that sentence.
    """

    static func jpegData(_ cg: CGImage, maxEdge: Int) -> Data? {
        let small = Renderer.downscale(cg, maxEdge: maxEdge) ?? cg
        let d = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(d, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dst, small, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        return CGImageDestinationFinalize(dst) ? d as Data : nil
    }

    static func call(system: String, content: Any, maxTokens: Int, settings: Settings) async throws -> String {
        guard let url = URL(string: settings.base + "/v1/messages") else {
            throw NSError(domain: "Agent", code: 2, userInfo: [NSLocalizedDescriptionKey: L("Base URL 无效")])
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(settings.key)", forHTTPHeaderField: "Authorization")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        let body: [String: Any] = [
            "model": settings.model,
            "max_tokens": maxTokens,
            "system": system,
            "messages": [["role": "user", "content": content]],
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, resp) = try await URLSession.shared.data(for: req)
        if let h = resp as? HTTPURLResponse, h.statusCode >= 400 {
            throw NSError(domain: "Agent", code: h.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: L("网关返回 %d", h.statusCode)])
        }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = obj["content"] as? [[String: Any]],
              let text = content.first(where: { ($0["type"] as? String) == "text" })?["text"] as? String
        else {
            throw NSError(domain: "Agent", code: 1, userInfo: [NSLocalizedDescriptionKey: L("无法解析网关响应")])
        }
        return text
    }

    /// Strip markdown fences / surrounding prose to isolate the JSON object.
    private static func extractJSON(_ s: String) -> String {
        if let start = s.firstIndex(of: "{"), let end = s.lastIndex(of: "}") {
            return String(s[start...end])
        }
        return s
    }
}
