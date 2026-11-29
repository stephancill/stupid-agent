import Foundation
import PiAI
@testable import StupidAgentCore
import Testing

@Suite struct LFM3PromptTests {
    let timer = Tool(name: "set_timer", description: "Start a timer \"now\" — fast.", parameters: [
        "properties": ["label": ["type": "string"], "seconds": ["minimum": 1, "type": "integer"]],
        "required": ["seconds"],
        "type": "object",
    ])
    let note = Tool(name: "note", description: "Note.", parameters: ["properties": [:], "type": "object"])

    func assistant(_ content: [AssistantContent], stop: StopReason = .stop) -> Message {
        .assistant(AssistantMessage(content: content, api: "x", provider: "x", model: "x", stopReason: stop))
    }

    /// llama-server b12774 rendering LFM3-1.7B's own template for the same conversation (with
    /// `enable_thinking: false`), except `meta`'s keys, which the request listed unsorted and we sort.
    @Test func matchesTheModelsTemplate() {
        let messages: [Message] = [
            .user(UserMessage(text: "timer 2 min and note")),
            assistant([
                .text(TextContent(text: "On it.")),
                .toolCall(ToolCall(id: "c1", name: "set_timer", arguments: ["label": "tea \"hot\" é", "loud": true, "ratio": 1.5, "seconds": 120, "tags": ["a", 1, nil]])),
                .toolCall(ToolCall(id: "c2", name: "note", arguments: ["meta": ["b": 2, "a": "x/y"], "text": "two\nlines"])),
            ], stop: .toolUse),
            .toolResult(ToolResultMessage(toolCallId: "c1", toolName: "set_timer", content: [.text(TextContent(text: "Done."))], isError: false)),
            .toolResult(ToolResultMessage(toolCallId: "c2", toolName: "note", content: [.text(TextContent(text: "Saved."))], isError: false)),
            assistant([.text(TextContent(text: "Both done."))]),
            .user(UserMessage(text: "thanks")),
        ]
        let context = TranscriptContext(normalizing: Context(systemPrompt: "Be brief. Café/naïve\nline two", messages: messages, tools: [timer, note]))
        let expected = #"""
        <|startoftext|><|im_start|>system
        Be brief. Café/naïve
        line two

        <tools>
        {"name": "set_timer", "description": "Start a timer \"now\" — fast.", "parameters": {"properties": {"label": {"type": "string"}, "seconds": {"minimum": 1, "type": "integer"}}, "required": ["seconds"], "type": "object"}}
        {"name": "note", "description": "Note.", "parameters": {"properties": {}, "type": "object"}}
        </tools><|im_end|>
        <|im_start|>user
        timer 2 min and note<|im_end|>
        <|im_start|>assistant
        <think></think>On it.<tool_call>
        <function=set_timer>
        <parameter=label>
        tea "hot" é
        </parameter>
        <parameter=loud>
        true
        </parameter>
        <parameter=ratio>
        1.5
        </parameter>
        <parameter=seconds>
        120
        </parameter>
        <parameter=tags>
        ["a", 1, null]
        </parameter>
        </function>
        </tool_call>

        <tool_call>
        <function=note>
        <parameter=meta>
        {"a": "x/y", "b": 2}
        </parameter>
        <parameter=text>
        two
        lines
        </parameter>
        </function>
        </tool_call><|im_end|>
        <|im_start|>tool
        <tool_response>
        Done.
        </tool_response><|im_end|>
        <|im_start|>tool
        <tool_response>
        Saved.
        </tool_response><|im_end|>
        <|im_start|>assistant
        <think></think>Both done.<|im_end|>
        <|im_start|>user
        thanks<|im_end|>
        <|im_start|>assistant
        <think></think>
        """#
        let segments = LFM3Prompt.segments(context: context, thinking: false)
        #expect(segments.joined() == expected)
        // One segment for the system turn, one per message, one for the generation prompt.
        #expect(segments.count == 1 + messages.count + 1)
    }

    @Test func extendsThePreviousPromptExactly() {
        let first: [Message] = [.user(UserMessage(text: "timer 2 min"))]
        let call = ToolCall(id: "c1", name: "set_timer", arguments: ["seconds": 120])
        let second = first + [
            assistant([.toolCall(call)], stop: .toolUse),
            .toolResult(ToolResultMessage(toolCallId: "c1", toolName: "set_timer", content: [.text(TextContent(text: "Done."))], isError: false)),
        ]
        let render = { (messages: [Message]) in
            LFM3Prompt.segments(context: TranscriptContext(normalizing: Context(systemPrompt: "s", messages: messages, tools: [self.timer])), thinking: false)
        }
        let a = render(first)
        let b = render(second)
        // Everything but the generation prompt carries over, segment for segment.
        #expect(Array(b.prefix(a.count - 1)) == Array(a.dropLast()))
    }

    @Test func opensThinkingWhenAsked() {
        let context = TranscriptContext(normalizing: Context(systemPrompt: nil, messages: [.user(UserMessage(text: "hi"))]))
        let segments = LFM3Prompt.segments(context: context, thinking: true)
        #expect(segments.first == LFM3Prompt.bos)
        #expect(segments.last == "<|im_start|>assistant\n<think>")
    }

    @Test func keepsThinkingOnlyForTheTurnInProgress() {
        let thought = assistant([.thinking(ThinkingContent(thinking: "plan")), .toolCall(ToolCall(id: "c", name: "note", arguments: [:]))], stop: .toolUse)
        let result = Message.toolResult(ToolResultMessage(toolCallId: "c", toolName: "note", content: [.text(TextContent(text: "ok"))], isError: false))
        let inProgress = LFM3Prompt.segments(context: TranscriptContext(normalizing: Context(messages: [.user(UserMessage(text: "a")), thought, result])), thinking: false).joined()
        #expect(inProgress.contains("<think>plan</think><tool_call>"))
        let earlier = LFM3Prompt.segments(context: TranscriptContext(normalizing: Context(messages: [.user(UserMessage(text: "a")), thought, result, .user(UserMessage(text: "b"))])), thinking: false).joined()
        #expect(!earlier.contains("plan"))
        #expect(earlier.contains("<think></think><tool_call>"))
    }

    @Test func standsInForImagesAndSkipsEmptyResponses() {
        let messages: [Message] = [
            .user(UserMessage(content: [.text(TextContent(text: "what's this")), .image(ImageContent(data: "AA==", mimeType: "image/png"))])),
            assistant([], stop: .aborted),
            .user(UserMessage(text: "hello?")),
        ]
        let prompt = LFM3Prompt.segments(context: TranscriptContext(normalizing: Context(messages: messages)), thinking: false).joined()
        #expect(prompt.contains("what's this\n\(LFM3Prompt.imageOmitted)<|im_end|>"))
        #expect(!prompt.contains("<|im_start|>assistant\n<think></think><|im_end|>"))
    }

    @Test func writesJSONLikeTheTemplate() {
        #expect(LFM3Prompt.json(["b": [1, 2.5, "x"], "a": ["c": nil, "d": false]]) == #"{"a": {"c": null, "d": false}, "b": [1, 2.5, "x"]}"#)
        #expect(LFM3Prompt.json("tab\there \u{01} \\ \"q\" /") == #""tab\there \u0001 \\ \"q\" /""#)
    }
}

@Suite struct LFM3ResponseTests {
    let timer = Tool(name: "set_timer", description: "", parameters: [
        "type": "object",
        "properties": ["seconds": ["type": "integer"], "label": ["type": "string"]],
    ])
    let model = OnDeviceModel.lfm3.model

    /// Feeds `text` one character at a time, as tokens can split anywhere, and returns the events and final message.
    func run(_ text: String, thinking: Bool = false, stop: StopReason = .stop) -> (events: [AssistantMessageEvent], message: AssistantMessage) {
        var events: [AssistantMessageEvent] = []
        let response = LFM3Response(model: model, tools: [timer], thinking: thinking) { events.append($0) }
        response.start()
        for character in text {
            response.feed(String(character))
        }
        response.finish(stopReason: stop, usage: Usage(input: 10, output: 5, totalTokens: 15))
        return (events, response.output)
    }

    @Test func parsesAToolCallAfterText() throws {
        let (events, message) = run("Sure.<tool_call>\n<function=set_timer>\n<parameter=seconds>\n720\n</parameter>\n<parameter=label>\n7\n</parameter>\n</function>\n</tool_call>")
        #expect(message.text == "Sure.")
        let call = try #require(message.toolCalls.first)
        #expect(call.name == "set_timer")
        #expect(call.arguments["seconds"] == 720)
        // A string parameter stays a string even when it looks like a number.
        #expect(call.arguments["label"] == "7")
        #expect(call.argumentsError == nil)
        #expect(call.id.hasPrefix("call_1_"))
        #expect(message.stopReason == .toolUse)
        #expect(message.usage.output == 5)
        guard case .start = events.first, case let .done(reason, _) = events.last else {
            Issue.record("start and done expected around the events")
            return
        }
        #expect(reason == .toolUse)
        // No tag text leaks into the text deltas.
        let deltas = events.compactMap { if case let .textDelta(_, delta, _) = $0 { delta } else { nil } }.joined()
        #expect(deltas == "Sure.")
    }

    @Test func separatesThinkingFromTheAnswer() {
        let (_, message) = run("Let me think.</think>\n\nIt's 4.", thinking: true)
        #expect(message.content.count == 2)
        guard case let .thinking(thinking) = message.content.first else {
            Issue.record("thinking first")
            return
        }
        #expect(thinking.thinking == "Let me think.")
        #expect(message.text == "It's 4.")
        #expect(message.stopReason == .stop)
    }

    /// Seen in the simulator: with thinking off, LFM3 wrote an answer, closed a `</think>` and answered again.
    @Test func treatsTextBeforeAStrayThinkCloseAsThinking() {
        let (events, message) = run("12 multiplied by 7 equals 84.</think>12 times 7 is 84.")
        #expect(message.text == "12 times 7 is 84.")
        guard case let .thinking(thinking) = message.content.first else {
            Issue.record("thinking first")
            return
        }
        #expect(thinking.thinking == "12 multiplied by 7 equals 84.")
        #expect(message.content.count == 2)
        guard case let .done(_, final) = events.last else {
            Issue.record("done last")
            return
        }
        #expect(final.text == "12 times 7 is 84.")
    }

    @Test func dropsTheGapBetweenToolCalls() {
        let call = "<tool_call>\n<function=set_timer>\n<parameter=seconds>\n60\n</parameter>\n</function>\n</tool_call>"
        let (_, message) = run(call + "\n\n" + call)
        #expect(message.toolCalls.count == 2)
        #expect(message.content.count == 2)
        #expect(Set(message.toolCalls.map(\.id)).count == 2)
    }

    @Test func readsACallTheModelDidntClose() {
        let (_, message) = run("<tool_call>\n<function=set_timer>\n<parameter=seconds>\n30\n</parameter>\n</function>", stop: .length)
        #expect(message.toolCalls.first?.arguments["seconds"] == 30)
        #expect(message.stopReason == .toolUse)
    }

    @Test func reportsACallItCantRead() {
        let (_, message) = run("<tool_call>\n{\"name\": \"set_timer\"}\n</tool_call>")
        let call = message.toolCalls.first
        #expect(call?.name == "")
        #expect(call?.argumentsError?.contains("<function=name>") == true)
    }

    @Test func keepsTextThatOnlyLooksLikeATag() {
        let (_, message) = run("a < b and <tool is fine")
        #expect(message.text == "a < b and <tool is fine")
        #expect(message.toolCalls.isEmpty)
    }

    @Test func readsUntypedValuesAsJSON() {
        #expect(LFM3Response.value("[1, 2]", schema: nil) == [1, 2])
        #expect(LFM3Response.value("07:00", schema: nil) == "07:00")
        #expect(LFM3Response.value("null", schema: ["type": ["string", "null"]]) == .null)
        #expect(LFM3Response.value("true", schema: ["type": "boolean"]) == true)
    }
}

@Suite struct OnDeviceRoutingTests {
    @Test func decidesPerConnection() {
        #expect(!OnDeviceModelUse.off.usesOnDevice(isOnline: false, isDownloaded: true))
        #expect(OnDeviceModelUse.whenOffline.usesOnDevice(isOnline: false, isDownloaded: true))
        #expect(!OnDeviceModelUse.whenOffline.usesOnDevice(isOnline: true, isDownloaded: true))
        #expect(!OnDeviceModelUse.whenOffline.usesOnDevice(isOnline: false, isDownloaded: false))
        // Always means always: without the file the request fails rather than going online.
        #expect(OnDeviceModelUse.always.usesOnDevice(isOnline: true, isDownloaded: false))
    }

    @Test func choosingTheModelUsesItWhateverTheSetting() {
        var settings = ModelSettings(account: .chatGPT, modelId: "gpt-6", onDeviceModelUse: .off)
        #expect(!settings.routesToOnDevice(isOnline: false, isDownloaded: true))
        settings.select(modelId: OnDeviceModel.current.modelId)
        #expect(settings.usesOnDeviceModel)
        #expect(settings.routesToOnDevice(isOnline: true, isDownloaded: true))
        // It can send without an account once downloaded, and not before.
        #expect(settings.canSend(hasCredential: false, onDeviceModelDownloaded: true))
        #expect(!settings.canSend(hasCredential: true, onDeviceModelDownloaded: false))
        // The keyboard can't run it, so it falls back to the last online model.
        #expect(settings.resolvedAssistantModelId == "gpt-6")
        #expect(modelDisplayName(OnDeviceModel.current.modelId) == "LFM3 1.7B (On Device)")
        #expect(modelDisplayName("openai/gpt-6") == "gpt-6")
    }

    @Test func routesEachRequest() async {
        let online = Model(id: "remote", provider: "openrouter", baseURL: "https://example.com")
        let seen = Seen()
        let record: (String) -> StreamFunction = { label in
            { model, _, _ in
                await seen.add("\(label):\(model.id)")
                let stream = AssistantMessageEventStream()
                stream.end()
                return stream
            }
        }
        let offline = Flag()
        let route = routing(online: record("online"), onDevice: record("device"), useOnDevice: { await offline.value })
        let context = TranscriptContext(normalizing: Context(messages: [.user(UserMessage(text: "hi"))]))
        _ = await route(online, context, StreamOptions())
        await offline.set(true)
        _ = await route(online, context, StreamOptions())
        #expect(await seen.items == ["online:remote", "device:\(OnDeviceModel.lfm3.id)"])
    }

    actor Seen {
        var items: [String] = []
        func add(_ item: String) { items.append(item) }
    }

    actor Flag {
        var value = false
        func set(_ value: Bool) { self.value = value }
    }
}

@Suite struct PromptPrefixTests {
    actor Captured {
        var context: TranscriptContext?
        func set(_ context: TranscriptContext) { if self.context == nil { self.context = context } }
    }

    /// The system turn prepared while the user speaks must be the one the request sends, token for token.
    @Test func matchesTheRequestsSystemTurn() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Africa/Johannesburg")!
        let now = try #require(LocalTime.parse("2026-12-05T14:00", calendar: calendar)).date
        let captured = Captured()
        let stream: StreamFunction = { model, context, _ in
            await captured.set(context)
            let stream = AssistantMessageEventStream()
            stream.push(.done(reason: .stop, message: AssistantMessage(content: [.text(TextContent(text: "ok"))], api: model.api, provider: model.provider, model: model.id, stopReason: .stop)))
            stream.end()
            return stream
        }
        _ = try await KeyboardAssistant.run(
            request: "set a timer", fieldText: nil, model: OnDeviceModel.lfm3.model, options: StreamOptions(),
            actions: RecordingActions(), surface: .actionButton, now: now, calendar: calendar, streamFunction: stream)
        let sent = try #require(await captured.context)
        let prefix = KeyboardAssistant.promptPrefix(actions: RecordingActions(), surface: .actionButton, now: now, calendar: calendar)
        let prepared = LFM3Prompt.segments(context: TranscriptContext(normalizing: prefix), thinking: false)
        #expect(prepared.first == LFM3Prompt.segments(context: sent, thinking: false).first)
    }
}

@Suite struct UTF8CollectorTests {
    @Test func waitsForTheRestOfACharacter() {
        var collector = UTF8Collector()
        let bytes = Array("é!".utf8)
        #expect(collector.append([bytes[0]]) == "")
        #expect(collector.append([bytes[1], bytes[2]]) == "é!")
        #expect(collector.append([0xF0, 0x9F]) == "")
        #expect(collector.flush() == "\u{FFFD}")
    }
}
