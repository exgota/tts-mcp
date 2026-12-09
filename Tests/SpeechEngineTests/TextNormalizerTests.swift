import Testing
@testable import SpeechEngine

@Suite struct TextNormalizerTests {
    let normalizer = TextNormalizer()

    @Test func modelNameWithHyphenAndDecimalReadsAsPoint() {
        #expect(normalizer.normalize("GPT-6.2 Astra needs your approval.") == "G P T six point two Astra needs your approval.")
        #expect(normalizer.normalize("Opus-5.5 finished the review.") == "Opus five point five finished the review.")
    }

    @Test func fileNamesStillReadAsDot() {
        #expect(normalizer.normalize("Edit main.swift now.") == "Edit main dot swift now.")
        #expect(normalizer.normalize("Open build-log.txt.") == "Open build log dot text.")
    }

    @Test func versionsReadAsPoints() {
        #expect(normalizer.normalize("Release v1.2.3 is out.") == "Release version one point two point three is out.")
        #expect(normalizer.normalize("Shipped 1.2-beta today.") == "Shipped one point two beta today.")
    }
}
