import XCTest
@testable import CrossBarUsage

final class ModelIdentityTests: XCTestCase {
    func test_autoReviewIDIsItsOwnNormalizedID() {
        XCTAssertEqual(ModelIdentity.autoReviewID, "codex-auto-review")
        XCTAssertEqual(ModelIdentity.id(ModelIdentity.autoReviewID), ModelIdentity.autoReviewID)
    }

    func test_matchesChroniclesWeb() {
        let cases: [(String, String, String, (Int, Int, Int))] = [
            ("claude-3-5-haiku-20241022", "claude-haiku-3.5-20241022", "Haiku 3.5.20241022", (78, 70, 80)),
            ("claude-opus-4-6", "claude-opus-4.6", "Opus 4.6", (276, 70, 84)),
            ("Claude-Sonnet-4-5", "claude-sonnet-4.5", "Sonnet 4.5", (34, 70, 72)),
            ("gpt-5.3-codex", "gpt-5.3-codex", "GPT-5.3 codex", (218, 70, 83)),
            ("gpt-6.1-terra", "gpt-6.1-terra", "GPT-6.1 Terra", (54, 70, 43)),
            ("gemini-3-flash-preview", "gemini-3-flash-preview", "Gemini 3 Flash preview", (184, 70, 84)),
            ("copilot/gpt-5.4", "gpt-5.4", "GPT-5.4", (218, 70, 75)),
            ("glm-5.3-flashx", "glm-5.3-flashx", "GLM-5.3 FlashX", (72, 70, 55)),
        ]
        for (raw, id, name, hsl) in cases {
            XCTAssertEqual(ModelIdentity.id(raw), id, raw)
            XCTAssertEqual(ModelIdentity.displayName(raw), name, raw)
            let c = ModelIdentity.hsl(raw)
            XCTAssertEqual([c.hue, c.saturation, c.lightness], [hsl.0, hsl.1, hsl.2], raw)
        }
    }

    /// Expected values were printed by Chronicles' modelId/modelName/modelColor (src/web/analytics.mjs)
    /// for every price-table key and alias plus unusual names.
    /// The two 300-character names overflow JS's Double hash to Infinity, so Chronicles emits the invalid
    /// color "hsl(NaN 70% 55%)"; CrossBar falls back to the default hue 220 there.
    func test_matchesChroniclesWebBroadSample() {
        let cases: [(String, String, String, (Int, Int, Int))] = [
        ("gpt-6.1-sol", "gpt-6.1-sol", "GPT-6.1 Sol", (218, 70, 43)),
        ("gpt-6.1-terra", "gpt-6.1-terra", "GPT-6.1 Terra", (54, 70, 43)),
        ("gpt-6-sol", "gpt-6-sol", "GPT-6 Sol", (218, 70, 51)),
        ("gpt-6-astra", "gpt-6-astra", "GPT-6 Astra", (352, 70, 51)),
        ("gpt-6-luna", "gpt-6-luna", "GPT-6 Luna", (148, 70, 51)),
        ("gpt-5.6-sol", "gpt-5.6-sol", "GPT-5.6 Sol", (218, 70, 59)),
        ("gpt-5.6-terra", "gpt-5.6-terra", "GPT-5.6 Terra", (54, 70, 59)),
        ("gpt-5.6-luna", "gpt-5.6-luna", "GPT-5.6 Luna", (148, 70, 59)),
        ("gpt-5.5", "gpt-5.5", "GPT-5.5", (218, 70, 67)),
        ("gpt-5.4", "gpt-5.4", "GPT-5.4", (218, 70, 75)),
        ("gpt-5.3-codex", "gpt-5.3-codex", "GPT-5.3 codex", (218, 70, 83)),
        ("gpt-5.2-codex", "gpt-5.2-codex", "GPT-5.2 codex", (218, 70, 83)),
        ("gpt-5.2", "gpt-5.2", "GPT-5.2", (218, 70, 83)),
        ("claude-opus-5.5", "claude-opus-5.5", "Opus 5.5", (276, 70, 48)),
        ("claude-sonnet-5.5", "claude-sonnet-5.5", "Sonnet 5.5", (34, 70, 48)),
        ("claude-opus-5", "claude-opus-5", "Opus 5", (276, 70, 60)),
        ("claude-fable-5", "claude-fable-5", "Fable 5", (322, 70, 55)),
        ("claude-fable-5.1", "claude-fable-5.1", "Fable 5.1", (322, 70, 55)),
        ("claude-fable-5.2", "claude-fable-5.2", "Fable 5.2", (322, 70, 55)),
        ("claude-mythos-5", "claude-mythos-5", "Mythos 5", (16, 70, 55)),
        ("claude-mythos-5.1", "claude-mythos-5.1", "Mythos 5.1", (256, 70, 55)),
        ("claude-opus-4.8", "claude-opus-4.8", "Opus 4.8", (276, 70, 72)),
        ("claude-opus-4.7", "claude-opus-4.7", "Opus 4.7", (276, 70, 84)),
        ("claude-opus-4.6", "claude-opus-4.6", "Opus 4.6", (276, 70, 84)),
        ("claude-opus-4.5", "claude-opus-4.5", "Opus 4.5", (276, 70, 84)),
        ("claude-sonnet-5", "claude-sonnet-5", "Sonnet 5", (34, 70, 60)),
        ("claude-sonnet-4.6", "claude-sonnet-4.6", "Sonnet 4.6", (34, 70, 72)),
        ("claude-sonnet-4.5", "claude-sonnet-4.5", "Sonnet 4.5", (34, 70, 72)),
        ("claude-haiku-4.5", "claude-haiku-4.5", "Haiku 4.5", (78, 70, 72)),
        ("claude-haiku-5.5", "claude-haiku-5.5", "Haiku 5.5", (78, 70, 48)),
        ("gemini-4-argon", "gemini-4-argon", "Gemini 4 Argon", (246, 70, 61)),
        ("gemini-4-neon", "gemini-4-neon", "Gemini 4 Neon", (246, 70, 48)),
        ("gemini-4-hydrogen", "gemini-4-hydrogen", "Gemini 4 Hydrogen", (184, 70, 42)),
        ("Gemini 4 Hydrogen tiered high", "gemini-4-hydrogen", "Gemini 4 Hydrogen", (184, 70, 42)),
        ("gemini-4-carbon", "gemini-4-carbon", "Gemini 4 Carbon", (14, 70, 52)),
        ("gemini-3.8-flash", "gemini-3.8-flash", "Gemini 3.8 Flash", (184, 70, 49)),
        ("gemini-3.8-flash-k", "gemini-3.8-flash", "Gemini 3.8 Flash", (184, 70, 49)),
        ("Gemini 3.8 Flash (medium)", "gemini-3.8-flash", "Gemini 3.8 Flash", (184, 70, 49)),
        ("gemini-3.8-flash-cyber", "gemini-3.8-flash-cyber", "Gemini 3.8 Flash cyber", (184, 70, 49)),
        ("gemini-3.7-flash", "gemini-3.7-flash", "Gemini 3.7 Flash", (184, 70, 56)),
        ("gemini-3.6-flash", "gemini-3.6-flash", "Gemini 3.6 Flash", (184, 70, 63)),
        ("gemini-3.5-flash", "gemini-3.5-flash", "Gemini 3.5 Flash", (184, 70, 70)),
        ("gemini-3-flash-preview", "gemini-3-flash-preview", "Gemini 3 Flash preview", (184, 70, 84)),
        ("gemini-3.5-flash-lite", "gemini-3.5-flash-lite", "Gemini 3.5 Flash lite", (184, 70, 70)),
        ("gemini-3.1-flash-lite", "gemini-3.1-flash-lite", "Gemini 3.1 Flash lite", (184, 70, 77)),
        ("gemini-3.1-pro-preview", "gemini-3.1-pro-preview", "Gemini 3.1 Pro preview", (246, 70, 74)),
        ("grok-4.7", "grok-4.7", "Grok 4.7", (183, 70, 55)),
        ("grok-4.6", "grok-4.6", "Grok 4.6", (182, 70, 55)),
        ("grok-4.5", "grok-4.5", "Grok 4.5", (181, 70, 55)),
        ("grok-4.3", "grok-4.3", "Grok 4.3", (179, 70, 55)),
        ("grok-build-0.1", "grok-build-0.1", "Grok build 0.1", (176, 70, 55)),
        ("kimi-k3", "kimi-k3", "Kimi K3", (179, 70, 55)),
        ("kimi-k3.1-pro", "kimi-k3.1-pro", "Kimi K3.1 pro", (160, 70, 55)),
        ("kimi-k3.1-pro-highspeed", "kimi-k3.1-pro-highspeed", "Kimi K3.1 pro highspeed", (160, 70, 55)),
        ("kimi-k2.7-code", "kimi-k2.7-code", "Kimi K2.7 Code", (8, 70, 55)),
        ("kimi-k2.6", "kimi-k2.6", "Kimi K2.6", (98, 70, 55)),
        ("glm-5.3", "glm-5.3", "GLM-5.3", (245, 70, 55)),
        ("glm-5.3-flash", "glm-5.3-flash", "GLM-5.3 Flash", (320, 70, 55)),
        ("glm-5.3-flashx", "glm-5.3-flashx", "GLM-5.3 FlashX", (72, 70, 55)),
        ("glm-5.3-flashx-legal", "glm-5.3-flashx-legal", "GLM-5.3 FlashX-LEGAL", (56, 70, 55)),
        ("glm-5.2", "glm-5.2", "GLM-5.2", (244, 70, 55)),
        ("glm-5.1", "glm-5.1", "GLM-5.1", (243, 70, 55)),
        ("glm-5", "glm-5", "GLM-5", (328, 70, 55)),
        ("glm-4.7", "glm-4.7", "GLM-4.7", (8, 70, 55)),
        ("glm-4.6", "glm-4.6", "GLM-4.6", (7, 70, 55)),
        ("glm-4.7-flash", "glm-4.7-flash", "GLM-4.7 Flash", (232, 70, 55)),
        ("glm-4.5-flash", "glm-4.5-flash", "GLM-4.5 Flash", (320, 70, 55)),
        ("deepseek-flash", "deepseek-flash", "DeepSeek Flash", (200, 70, 55)),
        ("deepseek-v4-pro", "deepseek-v4-pro", "DeepSeek v4 Pro", (256, 70, 55)),
        ("meta-models/muse-spark-open-816b-a42b", "meta-models/muse-spark-open-816b-a42b", "Muse Spark Open", (248, 70, 55)),
        ("meta-llama/llama-3.3-70b-instruct-turbo", "meta-llama/llama-3.3-70b-instruct-turbo", "Llama 3.3 70B Turbo", (72, 70, 55)),
        ("muse-spark-open", "muse-spark-open", "Muse Spark Open", (296, 70, 55)),
        ("gemini-3.1-pro", "gemini-3.1-pro", "Gemini 3.1 Pro", (246, 70, 74)),
        ("gemini-3.1-pro-preview-customtools", "gemini-3.1-pro-preview-customtools", "Gemini 3.1 Pro preview customtools", (246, 70, 74)),
        ("gemini-3.8-flash", "gemini-3.8-flash", "Gemini 3.8 Flash", (184, 70, 49)),
        ("gemini-3-flash-a", "gemini-3-flash-a", "Gemini 3 Flash a", (184, 70, 84)),
        ("gemini-3-flash", "gemini-3-flash", "Gemini 3 Flash", (184, 70, 84)),
        ("claude-opus-4.6-thinking", "claude-opus-4.6-thinking", "Opus 4.6 thinking", (276, 70, 84)),
        ("deepseek-v4-flash", "deepseek-v4-flash", "DeepSeek v4 Flash", (72, 70, 55)),
        ("deepseek-v4-flash-vision-exp", "deepseek-v4-flash-vision-exp", "DeepSeek v4 Flash vision exp", (192, 70, 55)),
        ("deepseek-v4.1-flash-1017", "deepseek-v4.1-flash-1017", "DeepSeek v4.1 Flash 1017", (80, 70, 55)),
        ("deepseek-v4-pro-0813", "deepseek-v4-pro-0813", "DeepSeek v4 Pro 0813", (64, 70, 55)),
        ("Claude-3-5-Sonnet-20241022", "claude-3-5-sonnet-20241022", "Claude-3-5-Sonnet-20241022", (34, 70, 48)),
        ("claude-opus-4-1", "claude-opus-4.1", "Opus 4.1", (276, 70, 84)),
        ("claude-3-7-sonnet-20250219", "claude-3-7-sonnet-20250219", "claude-3-7-sonnet-20250219", (34, 70, 48)),
        ("claude-3-haiku-20240307", "claude-haiku-3-20240307", "Haiku 3.20240307", (78, 70, 88)),
        ("claude-haiku-4-5-20251001", "claude-haiku-4.5-20251001", "Haiku 4.5.20251001", (78, 70, 72)),
        ("claude-opus-4-6[1m]", "claude-opus-4-6[1m]", "Opus 4 6[1m]", (276, 70, 84)),
        ("anthropic/claude-sonnet-4-5", "anthropic/claude-sonnet-4.5", "anthropic/claude-sonnet-4-5", (34, 70, 72)),
        ("o3", "o3", "o3", (252, 70, 55)),
        ("gpt-4o-mini", "gpt-4o-mini", "GPT-4o mini", (218, 70, 83)),
        ("GPT-5.5", "gpt-5.5", "GPT-5.5", (218, 70, 67)),
        ("gpt-5", "gpt-5", "GPT-5", (218, 70, 83)),
        ("unknown", "unknown", "unknown", (34, 70, 55)),
        ("<synthetic>", "<synthetic>", "<synthetic>", (152, 70, 55)),
        ("", "", "", (0, 70, 55)),
        ("héllo-모델", "héllo-모델", "héllo-모델", (87, 70, 55)),
        ("copilot/claude-opus-4.6", "claude-opus-4.6", "Opus 4.6", (276, 70, 84)),
        ("github.copilot-chat/gpt-5.4", "gpt-5.4", "GPT-5.4", (218, 70, 75)),
        ("gemini-2.5-pro", "gemini-2.5-pro", "Gemini 2.5 Pro", (246, 70, 84)),
        ("Gemini 3 Flash", "gemini 3 flash", "Gemini 3 Flash", (184, 70, 84)),
        ("GLM-4.5", "glm-4.5", "GLM-4.5", (6, 70, 55)),
        ("deepseek-reasoner", "deepseek-reasoner", "DeepSeek reasoner", (296, 70, 55)),
        ("fable-5", "fable-5", "Fable 5", (322, 70, 55)),
        ("claude-fable-5-2", "claude-fable-5.2", "Fable 5.2", (322, 70, 55)),
        ("claude-mythos-5-1", "claude-mythos-5.1", "Mythos 5.1", (256, 70, 55)),
        ("claude-opus-5-5-20261001", "claude-opus-5.5-20261001", "Opus 5.5.20261001", (276, 70, 48)),
        ("opus-4-6", "opus-4-6", "Opus 4.6", (276, 70, 84)),
        ("sonnet", "sonnet", "sonnet", (34, 70, 84)),
        ("claude-sonnet-4-5-20250929", "claude-sonnet-4.5-20250929", "Sonnet 4.5.20250929", (34, 70, 72)),
        ("x-ai/grok-4.5", "x-ai/grok-4.5", "x-ai/grok-4.5", (208, 70, 55)),
        ("moonshotai/kimi-k2.6", "moonshotai/kimi-k2.6", "moonshotai/kimi-k2.6", (256, 70, 55)),
        ("z-ai/glm-4.7", "z-ai/glm-4.7", "z-ai/glm-4.7", (208, 70, 55)),
        ("openai/gpt-5.4", "openai/gpt-5.4", "openai/gpt-5.4", (218, 70, 75)),
        ("google/gemini-3.5-flash", "google/gemini-3.5-flash", "google/gemini-3.5-flash", (184, 70, 70)),
        ("llama-3-70b", "llama-3-70b", "llama-3-70b", (104, 70, 55)),
        ("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", (220, 70, 55)),
        ("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", (312, 70, 55)),
        ("model-with-a-name-of-medium-length-model-with-a-name-of-medium-length-model-with-a-name-of-medium-length-model-with-a-name-of-medium-length-", "model-with-a-name-of-medium-length-model-with-a-name-of-medium-length-model-with-a-name-of-medium-length-model-with-a-name-of-medium-length-", "model-with-a-name-of-medium-length-model-with-a-name-of-medium-length-model-with-a-name-of-medium-length-model-with-a-name-of-medium-length-", (88, 70, 55)),
        ("xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx", "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx", "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx", (240, 70, 55)),
        ("some-very-long-model-name-some-very-long-model-name-some-very-long-model-name-some-very-long-model-name-some-very-long-model-name-some-very-long-model-name-some-very-long-model-name-some-very-long-model-name-some-very-long-model-name-some-very-long-model-name-some-very-long-model-name-some-very-long-model-name-zz", "some-very-long-model-name-some-very-long-model-name-some-very-long-model-name-some-very-long-model-name-some-very-long-model-name-some-very-long-model-name-some-very-long-model-name-some-very-long-model-name-some-very-long-model-name-some-very-long-model-name-some-very-long-model-name-some-very-long-model-name-zz", "some-very-long-model-name-some-very-long-model-name-some-very-long-model-name-some-very-long-model-name-some-very-long-model-name-some-very-long-model-name-some-very-long-model-name-some-very-long-model-name-some-very-long-model-name-some-very-long-model-name-some-very-long-model-name-some-very-long-model-name-zz", (220, 70, 55)),
        ]
        for (raw, id, name, hsl) in cases {
            XCTAssertEqual(ModelIdentity.id(raw), id, raw)
            XCTAssertEqual(ModelIdentity.displayName(raw), name, raw)
            let c = ModelIdentity.hsl(raw)
            XCTAssertEqual([c.hue, c.saturation, c.lightness], [hsl.0, hsl.1, hsl.2], raw)
        }
    }
}
