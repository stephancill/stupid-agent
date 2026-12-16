import StupidAgentCore
import Testing

struct SpokenTextTests {
    @Test func joinsStretchesSeparatedByPauses() {
        var spoken = SpokenText()
        spoken.add("Read the notes", start: 0)
        spoken.add(" ", start: 4)
        spoken.add("then make a list", start: 6.6)
        #expect(spoken.text == "Read the notes then make a list")
    }

    @Test func aResultCoveringEarlierStretchesReplacesThem() {
        var spoken = SpokenText()
        spoken.add("Read the notes", start: 0)
        spoken.add("then make a list", start: 6.6)
        spoken.add("Read the notes, then make a list.", start: 0)
        #expect(spoken.text == "Read the notes, then make a list.")
    }
}
