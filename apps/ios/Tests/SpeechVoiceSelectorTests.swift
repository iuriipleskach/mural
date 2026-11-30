import Testing
@testable import MuralCore

struct SpeechVoiceSelectorTests {
    @Test func prefersPremiumUSOverEnhancedAndDefault() {
        let candidates = [
            SpeechVoiceCandidate(identifier: "samantha-compact", name: "Samantha", language: "en-US", qualityRank: 1),
            SpeechVoiceCandidate(identifier: "nicky-enhanced", name: "Nicky", language: "en-US", qualityRank: 2),
            SpeechVoiceCandidate(identifier: "ava-premium", name: "Ava", language: "en-US", qualityRank: 3),
        ]

        #expect(SpeechVoiceSelector.selectBestVoiceIdentifier(from: candidates) == "ava-premium")
    }

    @Test func prefersUSWithinSameQualityTier() {
        let candidates = [
            SpeechVoiceCandidate(identifier: "stephanie-gb", name: "Stephanie", language: "en-GB", qualityRank: 3),
            SpeechVoiceCandidate(identifier: "zoe-us", name: "Zoe", language: "en-US", qualityRank: 3),
        ]

        #expect(SpeechVoiceSelector.selectBestVoiceIdentifier(from: candidates) == "zoe-us")
    }

    @Test func prefersOtherEnglishPremiumOverUSDefault() {
        let candidates = [
            SpeechVoiceCandidate(identifier: "samantha-compact", name: "Samantha", language: "en-US", qualityRank: 1),
            SpeechVoiceCandidate(identifier: "stephanie-gb-premium", name: "Stephanie", language: "en-GB", qualityRank: 3),
        ]

        #expect(SpeechVoiceSelector.selectBestVoiceIdentifier(from: candidates) == "stephanie-gb-premium")
    }

    @Test func excludesNoveltyPersonalAndNonEnglishVoices() {
        let candidates = [
            SpeechVoiceCandidate(identifier: "uk-premium", name: "Lesya", language: "uk-UA", qualityRank: 3),
            SpeechVoiceCandidate(identifier: "zarvox", name: "Zarvox", language: "en-US", qualityRank: 3, isNovelty: true),
            SpeechVoiceCandidate(identifier: "personal", name: "My Voice", language: "en-US", qualityRank: 3, isPersonal: true),
            SpeechVoiceCandidate(identifier: "evan-enhanced", name: "Evan", language: "en-US", qualityRank: 2),
        ]

        #expect(SpeechVoiceSelector.selectBestVoiceIdentifier(from: candidates) == "evan-enhanced")
    }

    @Test func returnsNilWhenNoEligibleUpgradedEnglishVoiceExists() {
        let candidates = [
            SpeechVoiceCandidate(identifier: "uk", name: "Lesya", language: "uk-UA", qualityRank: 3),
            SpeechVoiceCandidate(identifier: "aaron-compact", name: "Aaron", language: "en-US", qualityRank: 1),
            SpeechVoiceCandidate(identifier: "samantha-compact", name: "Samantha", language: "en-US", qualityRank: 1),
        ]

        #expect(SpeechVoiceSelector.selectBestVoiceIdentifier(from: candidates) == nil)
    }
}
