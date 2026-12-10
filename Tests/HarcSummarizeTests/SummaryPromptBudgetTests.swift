import XCTest
@testable import HarcSummarize

final class SummaryPromptBudgetTests: XCTestCase {

    func test_budgetWords_forGemma4E2B_returnsPositiveWordCount() {
        // Bound operational prefill below the model's advertised 32k context:
        //   budgetTokens = min(32000, 8192) - 1200 - 1024  = 5968
        //   budgetWords  = 5968 / 1.3                      = 4590
        let budget = SummaryPrompt.budgetWords(contextTokens: 32_000)
        XCTAssertEqual(budget, 4_590,
            "The operating cap must keep a single Gemma prefill within the 8k window.")
    }

    func test_budgetWords_clampsOperational8kCap() {
        // Larger advertised contexts must not increase Harc's single-pass
        // memory exposure. Longer transcripts use bounded full-coverage passes.
        let budget32k = SummaryPrompt.budgetWords(contextTokens: 32_000)
        let budget128k = SummaryPrompt.budgetWords(contextTokens: 128_000)
        XCTAssertEqual(budget32k, budget128k,
            "Models with larger context are still clamped at the 8k operating cap.")
    }

    func test_budgetWords_forTinyContext_returnsNonNegative() {
        // Pathologically small context (shouldn't happen in prod, but
        // the function shouldn't underflow).
        let budget = SummaryPrompt.budgetWords(contextTokens: 1_000)
        XCTAssertGreaterThanOrEqual(budget, 0,
            "A tiny context window must not underflow the budget.")
    }
}
