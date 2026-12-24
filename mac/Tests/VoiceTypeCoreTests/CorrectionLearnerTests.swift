import Testing
@testable import VoiceTypeCore

@Suite struct CorrectionLearnerTests {
    static let vocabulary: Set<String> = ["the", "and", "fix", "fixes", "report", "reports", "affect", "effect", "then", "there",
                                          "their", "walk", "walked", "it", "works", "build", "get", "hub", "push", "to", "today"]

    func learn(_ typed: String, _ now: String, before: String = "Hi. ", after: String = "") -> [String] {
        CorrectionLearner.corrections(typed: typed, before: before, after: after, now: before + now + after,
                                      isWord: { Self.vocabulary.contains($0) }).map { "\($0.from)→\($0.to)" }
    }

    @Test func sentenceCapitalNotLearned() { #expect(learn("It works the build passed.", "It works. The build passed.").isEmpty) }
    @Test func grammarNotLearned() {
        #expect(learn("Please fix the bug.", "Please fixes the bug.").isEmpty)
        #expect(learn("I walk there.", "I walked there.").isEmpty)
        #expect(learn("It will affect us.", "It will effect us.").isEmpty)
        #expect(learn("Put it then.", "Put it there.").isEmpty)
    }
    @Test func innerCapitalLearned() { #expect(learn("Buy an iphone now.", "Buy an iPhone now.") == ["iphone→iPhone"]) }

    @Test func shortenedName() { #expect(learn("Let's send this draft to Shashi.", "Let's send this draft to Sasi.", before: "") == ["Shashi→Sasi"]) }
    @Test func shortenedNameInChatBox() { #expect(learn("send this draft to Sashi", "send this draft to Sasi", before: "") == ["Sashi→Sasi"]) }
    @Test func wordStuckOnNotLearned() {
        #expect(learn("send this draft to Shashi", "send this draft to ShashiSasi", before: "").isEmpty)
        #expect(learn("ping Rishabh today", "ping Rish today", before: "").isEmpty)
    }
    /// Learned once, "hai" came out as "hai.a" 186 times in one meeting.
    @Test func slipOfTheKeysNotLearned() {
        for now in ["ye theek hai.a", "ye theek hai.a kal", "ye theek hai,kal"] {
            let typed = now.hasSuffix(" kal") ? "ye theek hai kal" : "ye theek hai"
            let r = CorrectionLearner.analyze(typed: typed, before: "", after: "", now: now, isWord: { _ in false })
            #expect(r.isEmpty, "\(now)")
        }
        #expect(!CorrectionLearner.isRespelling(["thek", "hai"], ["theek", "hai.a"], isWord: { _ in false }))
        #expect(!CorrectionLearner.isRespelling(["thek", "hai", "kal"], ["theek", "hai.kal"], isWord: { _ in false }))
        // Two words joined by a mark: most likely the next sentence. Asked, never learned by itself.
        let joined = CorrectionLearner.analyze(typed: "theek hai kal", before: "", after: "", now: "theek hai.kal", isWord: { _ in false })
        #expect(joined.auto.isEmpty && joined.ask == [.init("hai kal", "hai.kal")])
    }
    @Test func dottedNameLearned() {
        for (from, to) in [("node js", "node.js"), ("next js", "Next.js"), ("socket io", "socket.io"), ("rexera com", "rexera.com")] {
            #expect(learn("we use \(from) here", "we use \(to) here") == ["\(from)→\(to)"])
        }
        #expect(learn("ye theek hai", "ye theek hai.js").isEmpty) // a word grew an ending: a slip
        #expect(learn("we use node js here", "we use node,js here").isEmpty)
    }
    @Test func cutShortNotLearned() { #expect(learn("Thanks Rishab for the fix.", "Thanks Rish for the fix.").isEmpty) }
    @Test func namesCheckedInLowerCase() {
        // The macOS checker accepts most capitalised names; only the lower-case form is asked.
        let checker: (String) -> Bool = { $0.first?.isUppercase == true || Self.vocabulary.contains($0) }
        #expect(CorrectionLearner.corrections(typed: "send it to Shashi", before: "", after: "", now: "send it to Sasi",
                                              isWord: checker).map(\.to) == ["Sasi"])
    }
    @Test func dictationStillThere() {
        #expect(CorrectionLearner.dictationStillThere("Hi. send it to Sasi", before: "Hi. ", after: ""))
        #expect(!CorrectionLearner.dictationStillThere("", before: "", after: "")) // chat box sent
        #expect(!CorrectionLearner.dictationStillThere("Hi. ", before: "Hi. ", after: "")) // dictation deleted
        #expect(!CorrectionLearner.dictationStillThere("Hello. send it", before: "Hi. ", after: "")) // text before changed
        #expect(!CorrectionLearner.dictationStillThere("Hi. send it", before: "Hi. ", after: " Bye")) // text after changed
    }
    @Test func sentChatBoxReadsAsLineBreak() {
        // An empty rich-text box (Slack, T3 Code) reads as a line break after Return.
        #expect(!CorrectionLearner.dictationStillThere("\n", before: "", after: ""))
        #expect(!CorrectionLearner.dictationStillThere("Hi.\n \n", before: "Hi.", after: ""))
        #expect(CorrectionLearner.dictationStillThere("Kritant\n", before: "", after: ""))
    }
    @Test func pasteLocatedInEmptyRichTextBox() {
        // Empty Slack/T3 box: "\n" with the cursor before it; the line break is gone once there is text.
        let spot = CorrectionLearner.locate("Hi, my name is Kreta nt.", was: "\n", now: "Hi, my name is Kreta nt.")
        #expect(spot?.before == "" && spot?.middle == "Hi, my name is Kreta nt." && spot?.after == "")
    }
    @Test func pasteLocatedOnSecondLine() {
        // Chromium puts the cursor one short per line break above it ("…\nHi|." ): the text says where the paste went.
        let was = "Hi, my name is Rishabh.\nHi."
        let spot = CorrectionLearner.locate("Hi, my name is Kreta nt.", was: was, now: was + "Hi, my name is Kreta nt.")
        #expect(spot?.before == was && spot?.after == "")
        let fixed = was + "Hi, my name is Kritant."
        #expect(CorrectionLearner.corrections(typed: spot!.middle, before: spot!.before, after: spot!.after, now: fixed)
                    .map { "\($0.from)→\($0.to)" } == ["Kreta nt→Kritant"])
    }
    @Test func pasteLocatedMidText() {
        let spot = CorrectionLearner.locate(" and Rishab", was: "Ask Sasi today.", now: "Ask Sasi and Rishab today.")
        // Where a space goes is ambiguous; either way the three parts make up the field.
        #expect(spot?.before == "Ask Sasi " && spot?.middle == "and Rishab " && spot?.after == "today.")
        // A paste that turned line breaks into paragraphs, or spacing changed, still counts.
        #expect(CorrectionLearner.locate("one\ntwo", was: "", now: "one\n\ntwo") != nil)
    }
    @Test func pasteNotLandedYet() {
        #expect(CorrectionLearner.locate("Hi there", was: "\n", now: "\n") == nil)
        #expect(CorrectionLearner.locate("Hi there", was: "", now: "Hi th") == nil)
        #expect(CorrectionLearner.locate("Hi there", was: "Draft", now: "Draft something else") == nil)
    }
    @Test func fixOfLearnedWordChangesTheEntry() {
        let d = PersonalDictionary([.init("Kreta nt", "Kritnat"), .init("get hub", "GitHub")])
        #expect(d.learning(.init("Kritnat", "Kritant")).entries == [.init("get hub", "GitHub"), .init("Kreta nt", "Kritant")])
        // Back to what was heard: the entry goes, nothing turns "Rishabh" into "Rishab" from now on.
        #expect(PersonalDictionary([.init("Rishab", "Rishabh")]).learning(.init("Rishabh", "Rishab")).isEmpty)
        #expect(PersonalDictionary.empty.learning(.init("Shashi", "Sasi")).entries == [.init("Shashi", "Sasi")])
    }
    @Test func secondDictationInSameField() {
        // First dictation "send this to Shashi", fixed to "Sasi", then " and copy Rishab" dictated after it.
        let joined = CorrectionLearner.joinDictations(before: "Hi. ", newBefore: "Hi. send this to Sasi", typed: " and copy Rishab")
        #expect(joined == "send this to Sasi and copy Rishab")
        // The second one fixed later: learned, and the earlier fix isn't learned twice.
        #expect(learn(joined!, "send this to Sasi and copy Rishabh") == ["Rishab→Rishabh"])
        #expect(CorrectionLearner.joinDictations(before: "Hi. ", newBefore: "Hello. send", typed: "x") == nil)
    }
    @Test func realWordNotTurnedIntoName() {
        // An entry rewrites every later "her", "the", "see": a fix of a real word is never learned.
        let vocabulary = Self.vocabulary.union(["her", "see", "this", "send", "ask", "will"])
        let learn: (String, String) -> [String] = { typed, now in
            CorrectionLearner.corrections(typed: typed, before: "", after: "", now: now, isWord: { vocabulary.contains($0) }).map(\.to)
        }
        #expect(learn("ask her to send it", "ask Hersh to send it").isEmpty)
        #expect(learn("the will see this", "Thej will Seema Thisha").isEmpty)
        #expect(learn("send it to the ask", "send it to Theask").isEmpty) // real words joined into a name
        #expect(learn("ask Rishab to send it", "ask Rishabh to send it") == ["Rishabh"]) // not a real word: learned
    }
    @Test func allCapitalsNotLearnedForRealWords() {
        let vocabulary = Self.vocabulary.union(["am", "us", "very"])
        let learn: (String, String) -> [String] = { typed, now in
            CorrectionLearner.corrections(typed: typed, before: "", after: "", now: now, isWord: { vocabulary.contains($0) }).map(\.to)
        }
        #expect(learn("meet at 10 am", "meet at 10 AM").isEmpty)
        #expect(learn("tell us", "tell US").isEmpty)
        #expect(learn("deploy on aws", "deploy on AWS") == ["AWS"]) // not a word in lower case: a name
        #expect(learn("buy an iphone", "buy an iPhone") == ["iPhone"])
    }
    @Test func joiningRealWordsNotLearned() {
        let vocabulary = Self.vocabulary.union(["may", "be", "maybe", "every", "one", "everyone", "you", "tube", "youtube", "fine"])
        let learn: (String, String) -> [String] = { typed, now in
            CorrectionLearner.corrections(typed: typed, before: "", after: "", now: now, isWord: { vocabulary.contains($0) }).map(\.to)
        }
        #expect(learn("it may be fine", "it maybe fine").isEmpty)
        #expect(learn("thanks every one", "thanks everyone").isEmpty)
        #expect(learn("it maybe fine", "it may be fine").isEmpty) // split
        #expect(learn("watch it on you tube", "watch it on YouTube") == ["YouTube"]) // a product name
        #expect(learn("push it to get hub", "push it to GitHub") == ["GitHub"])
    }
    @Test func nameRespelling() { #expect(learn("Thanks Rishab for the fix.", "Thanks Rishabh for the fix.") == ["Rishab→Rishabh"]) }
    @Test func splitWordJoined() { #expect(learn("Push it to get hub today.", "Push it to GitHub today.") == ["get hub→GitHub"]) }
    @Test func capitalsOnly() { #expect(learn("We use kubernetes here.", "We use Kubernetes here.") == ["kubernetes→Kubernetes"]) }
    @Test func rewriteIsNotLearned() { #expect(learn("Send the report tomorrow.", "Send the invoice tomorrow.").isEmpty) }
    @Test func smallWordsIgnored() { #expect(learn("Put it in a box.", "Put it in the box.").isEmpty) }
    @Test func additionsAndDeletionsIgnored() {
        #expect(learn("Call me later.", "Call me much later please.").isEmpty)
        #expect(learn("Call me later today.", "Call me.").isEmpty)
    }
    @Test func unchangedTeachesNothing() { #expect(learn("All good.", "All good.").isEmpty) }
    @Test func surroundingTextChangedMeansNoGuess() {
        #expect(CorrectionLearner.corrections(typed: "Rishab", before: "Hi ", after: "", now: "Hello Rishabh").isEmpty)
    }
    @Test func textAfterCursorKept() { #expect(learn("ask Rishab", "ask Rishabh", before: "Please ", after: " now.") == ["Rishab→Rishabh"]) }
    @Test func punctuationAroundWordsIgnored() { #expect(learn("Ping Rishab, please.", "Ping Rishabh, please.") == ["Rishab→Rishabh"]) }
    @Test func knownEntrySkipped() {
        let known = PersonalDictionary([.init("Rishab", "Rishabh")])
        #expect(CorrectionLearner.corrections(typed: "Rishab", before: "", after: "", now: "Rishabh", known: known).isEmpty)
    }

    // MARK: Option A — one-click prompt for real-word fixes

    func analyze(_ typed: String, _ now: String, vocab: Set<String> = Self.vocabulary,
                 known: PersonalDictionary = .empty) -> (auto: [String], ask: [String], remove: [String]) {
        let r = CorrectionLearner.analyze(typed: typed, before: "", after: "", now: now,
                                          known: known, isWord: { vocab.contains($0) })
        return (r.auto.map { "\($0.from)→\($0.to)" },
                r.ask.map { "\($0.from)→\($0.to)" },
                r.remove.map { "\($0.from)→\($0.to)" })
    }

    @Test func realWordHomophonePromptsInsteadOfAutoLearning() {
        let vocab = Self.vocabulary.union(["lean", "liens", "lien", "integration", "clod", "cloud", "croc", "for", "use", "with"])
        // "lean" → "liens": never auto-learned, offered as a one-click prompt.
        let r1 = analyze("for the lean integration", "for the liens integration", vocab: vocab)
        #expect(r1.auto.isEmpty && r1.ask == ["lean→liens"])
        // Sentence-start title case normalises ordinary words to lower case, keeps proper nouns capitalised.
        let r2 = analyze("Lean integration works", "Liens integration works", vocab: vocab)
        #expect(r2.auto.isEmpty && r2.ask == ["lean→liens"])
        let r3 = analyze("Clod works well", "Claude works well", vocab: vocab)
        #expect(r3.auto.isEmpty && r3.ask == ["clod→Claude"])
        let r4 = analyze("use croc for review", "use Grok for review", vocab: vocab)
        #expect(r4.auto.isEmpty && r4.ask == ["croc→Grok"])
    }

    @Test func realWordProperNounKeepsCapitalAndJoinedBrandPrompts() {
        let vocab = Self.vocabulary.union(["post", "in", "slag", "slack", "ask", "grease", "grace",
                                           "sales", "force", "drop", "box", "may", "be", "maybe", "pay", "off", "payoff"])
        // Proper nouns that are also common English words keep the capital the user typed.
        let r1 = analyze("post it in slag today", "post it in Slack today", vocab: vocab)
        #expect(r1.auto.isEmpty && r1.ask == ["slag→Slack"])
        let r2 = analyze("ask grease today", "ask Grace today", vocab: vocab)
        #expect(r2.auto.isEmpty && r2.ask == ["grease→Grace"])
        // Joined brand names without an inner capital prompt; ordinary joined words stay silent.
        let r3 = analyze("sync sales force today", "sync Salesforce today", vocab: vocab)
        #expect(r3.auto.isEmpty && r3.ask == ["sales force→Salesforce"])
        let r4 = analyze("put in drop box", "put in Dropbox", vocab: vocab)
        #expect(r4.auto.isEmpty && r4.ask == ["drop box→Dropbox"])
        let r5 = analyze("it will pay off", "it will payoff", vocab: vocab)
        #expect(r5.auto.isEmpty && r5.ask.isEmpty)
    }

    @Test func realWordTurnedIntoNamePromptsInsteadOfAutoLearning() {
        let vocab = Self.vocabulary.union(["her", "see", "my", "ask", "send"])
        let r1 = analyze("ask her to send it", "ask Hersh to send it", vocab: vocab)
        #expect(r1.auto.isEmpty && r1.ask == ["her→Hersh"])
        let r2 = analyze("ask see my today", "ask Seema today", vocab: vocab)
        #expect(r2.auto.isEmpty && r2.ask == ["see my→Seema"])
    }

    @Test func editsGrammarAndFunctionWordsNeverPrompt() {
        let vocab = Self.vocabulary.union(["then", "there", "their", "this", "that", "were", "where", "her", "his",
                                           "send", "sent", "build", "built", "meet", "met", "invoice", "tomorrow",
                                           "may", "be", "maybe", "am", "us", "good", "great", "call", "email", "lean", "leans",
                                           "worked", "fixed", "know", "known", "take", "taken", "you", "your", "can", "can't",
                                           "now", "not", "cat", "car", "users", "user's", "write", "wrote", "begin", "begun",
                                           "drink", "drank", "forget", "forgot", "tries", "tried", "using", "used", "man", "men",
                                           "ship", "shipped", "user", "for", "four", "hear", "here", "form", "from", "bit", "but",
                                           "forgive", "forgave", "fight", "fought", "rewrite", "rewrote", "arise", "arose",
                                           "overcome", "overcame", "mouse", "mice"])
        for (a, b) in [
            ("Put it then.", "Put it there."),
            ("Check there work.", "Check their work."),
            ("Fix this bug.", "Fix that bug."),
            ("Where were they?", "Where where they?"),
            ("Ask her today.", "Ask his today."),
            ("Please fix the bug.", "Please fixes the bug."),
            ("I walk there.", "I walked there."),
            ("It works today.", "It worked today."),
            ("It works the build passed.", "It worked. The build passed."),
            ("We ship then we test.", "We shipped. Then we test."),
            ("Check there users today.", "Check their user today."),
            ("He fixes bugs.", "He fixed bugs."),
            ("Tell the users.", "Tell the user's."),
            ("She tries hard.", "She tried hard."),
            ("Keep using it.", "Keep used it."),
            ("It leans left.", "It lean left."),
            ("I send the report.", "I sent the report."),
            ("We build it today.", "We built it today."),
            ("I write notes.", "I wrote notes."),
            ("I rewrite code.", "I rewrote code."),
            ("We begin now.", "We begun now."),
            ("I drink tea.", "I drank tea."),
            ("I forget that.", "I forgot that."),
            ("Please forgive me.", "Please forgave me."),
            ("They fight bugs.", "They fought bugs."),
            ("Issues arise fast.", "Issues arose fast."),
            ("We overcome it.", "We overcame it."),
            ("You know this.", "You known this."),
            ("Please take it.", "Please taken it."),
            ("Tell you now.", "Tell your now."),
            ("We can ship.", "We can't ship."),
            ("Do it now.", "Do it not."),
            ("Check the cat.", "Check the car."),
            ("Ask the man.", "Ask the men."),
            ("Move the mouse.", "Move the mice."),
            ("Wait for it.", "Wait four it."),
            ("Can you hear?", "Can you here?"),
            ("Fill the form.", "Fill the from."),
            ("Just a bit.", "Just a but."),
            ("Send the report tomorrow.", "Send the invoice tomorrow."),
            ("It works good.", "It works great."),
            ("It may be fine.", "It maybe fine."),
            ("Meet at 10 am.", "Meet at 10 AM."),
            ("Tell us today.", "Tell US today."),
            ("It works the build passed.", "It works. The build passed."),
            ("Put it in a box.", "Put it in the box."),
        ] {
            let r = analyze(a, b, vocab: vocab)
            #expect(r.auto.isEmpty && r.ask.isEmpty && r.remove.isEmpty, "\(a) -> \(b) produced \(r)")
        }
    }

    @Test func reverseKnownEntryOffersRemovalInsteadOfChaining() {
        let vocab = Self.vocabulary.union(["lean", "liens", "leans", "code"])
        let known = PersonalDictionary([.init("lean", "liens")])
        // User changed "liens" back to "lean": offer to remove the confirmed entry, don't prompt "Add liens → lean?".
        let r = analyze("liens code", "lean code", vocab: vocab, known: known)
        #expect(r.auto.isEmpty && r.ask.isEmpty && r.remove == ["lean→liens"])
        // Changing "liens" to a third word ("leans") does not chain or remove.
        let rChain = analyze("liens code", "leans code", vocab: vocab, known: known)
        #expect(rChain.auto.isEmpty && rChain.ask.isEmpty && rChain.remove.isEmpty)
        // Already known entry is also skipped.
        let r2 = analyze("lean integration", "liens integration", vocab: vocab, known: known)
        #expect(r2.auto.isEmpty && r2.ask.isEmpty && r2.remove.isEmpty)
        // Reverting a confirmed multi-word entry ("see my" → "Seema") offers Remove instead of auto-adding "see my".
        let vocab2 = Self.vocabulary.union(["see", "my", "ask"])
        let known2 = PersonalDictionary([.init("see my", "Seema")])
        let r3 = analyze("ask Seema today", "ask see my today", vocab: vocab2, known: known2)
        #expect(r3.auto.isEmpty && r3.ask.isEmpty && r3.remove == ["see my→Seema"])
    }

    @Test func autoAndPromptCanCoexistInOneEdit() {
        let vocab = Self.vocabulary.union(["lean", "liens", "ask", "about"])
        let r = analyze("ask Rishab about lean", "ask Rishabh about liens", vocab: vocab)
        #expect(r.auto == ["Rishab→Rishabh"] && r.ask == ["lean→liens"] && r.remove.isEmpty)
    }
}
