import Foundation
import Testing

@testable import CodexAccountSwitcher

struct ChatCompletionsBridgeTests {
    @Test func convertsMessagesToolsImagesAndFunctionResults() throws {
        let source: [String: Any] = [
            "instructions": "System", "stream": true,
            "input": [
                ["type": "message", "role": "developer", "content": [["type": "input_text", "text": "Rules"]]],
                [
                    "type": "message", "role": "user",
                    "content": [["type": "input_image", "image_url": "https://example.test/image.png"]],
                ],
                ["type": "function_call", "call_id": "call-1", "name": "shell", "arguments": "{}"],
                ["type": "function_call_output", "call_id": "call-1", "output": "done"],
            ], "tools": [["type": "function", "name": "shell", "parameters": ["type": "object"]]],
        ]
        let result = try ChatCompletionsBridge.request(source, model: "upstream-model")
        #expect(result["model"] as? String == "upstream-model")
        let messages = try #require(result["messages"] as? [[String: Any]])
        #expect(messages.map { $0["role"] as? String } == ["system", "system", "user", "assistant", "tool"])
        #expect(messages.last?["tool_call_id"] as? String == "call-1")
        #expect((result["tools"] as? [[String: Any]])?.first?["type"] as? String == "function")
        #expect(result["stream_options"] != nil)
    }

    @Test func convertsNonStreamingResponseAndTokenUsage() throws {
        let converter = ChatResponseConverter()
        _ = try converter.convertJSONEvents(
            Data(
                #"{"choices":[{"message":{"content":"Hello","tool_calls":[{"id":"call-1","function":{"name":"shell","arguments":"{}"}}]},"finish_reason":"tool_calls"}],"usage":{"prompt_tokens":5,"completion_tokens":7}}"#
                    .utf8))
        let object = try #require(JSONSerialization.jsonObject(with: converter.finalJSON()) as? [String: Any])
        #expect(object["status"] as? String == "completed")
        let output = try #require(object["output"] as? [[String: Any]])
        #expect(output.count == 2)
        #expect(output[1]["call_id"] as? String == "call-1")
        #expect(output[1]["arguments"] as? String == "{}")
        #expect((object["usage"] as? [String: Any])?["total_tokens"] as? Int == 12)
    }

    @Test func fragmentedSSEPreservesUnicodeTextAndToolArguments() throws {
        let converter = ChatResponseConverter()
        let payload = """
            data: {"choices":[{"index":0,"delta":{"reasoning_content":"思考"}}]}

            data: {"choices":[{"index":0,"delta":{"content":"你好"}}]}

            data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call-1","function":{"name":"shell","arguments":"{"}}]}}]}

            data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"}"}}]},"finish_reason":"tool_calls"}]}

            data: [DONE]


            """
        var output = Data()
        // One byte at a time splits both UTF-8 characters and SSE frame boundaries.
        for byte in payload.utf8 { output += try converter.consume(Data([byte])) }
        output += try converter.finish()
        let events = try decodeEvents(output)
        #expect(events.first?["type"] as? String == "response.created")
        #expect(events.last?["type"] as? String == "response.completed")
        #expect(
            events.contains { $0["type"] as? String == "response.output_text.delta" && $0["delta"] as? String == "你好" })
        #expect(
            events.contains {
                $0["type"] as? String == "response.function_call_arguments.done" && $0["arguments"] as? String == "{}"
            })
        #expect(events.compactMap { $0["sequence_number"] as? Int } == Array(1...events.count))
        #expect(converter.completed)
    }

    @Test func preservesCustomToolInputAndSignalsTruncation() throws {
        let converter = ChatResponseConverter(customTools: ["apply_patch"])
        let body = Data(
            #"{"choices":[{"message":{"tool_calls":[{"id":"call-1","function":{"name":"apply_patch","arguments":"{\"input\":\"patch text\"}"}}]},"finish_reason":"length"}]}"#
                .utf8)
        let events = try decodeEvents(converter.convertJSONEvents(body))
        #expect(
            events.contains {
                $0["type"] as? String == "response.custom_tool_call_input.delta"
                    && $0["delta"] as? String == "patch text"
            })
        #expect(events.last?["type"] as? String == "response.incomplete")
    }

    @Test func namespaceToolsRoundTripWithoutNameCollisions() throws {
        let source: [String: Any] = [
            "input": "Hello",
            "tools": [
                [
                    "type": "namespace", "name": "team",
                    "tools": [["type": "function", "name": "run", "parameters": ["type": "object"]]],
                ],
                ["type": "function", "name": "run", "parameters": ["type": "object"]],
            ],
        ]
        let mapped = try ChatCompletionsBridge.request(source, model: "chat-model")
        let tools = try #require(mapped["tools"] as? [[String: Any]])
        let names = tools.compactMap { ($0["function"] as? [String: Any])?["name"] as? String }
        #expect(names.count == 2 && Set(names).count == 2)
        let alias = try #require(names.first)
        let converter = ChatResponseConverter(toolIdentities: try ChatCompletionsBridge.toolIdentities(source))
        let response: [String: Any] = [
            "choices": [
                [
                    "message": ["tool_calls": [["id": "call-1", "function": ["name": alias, "arguments": "{}"]]]],
                    "finish_reason": "tool_calls",
                ]
            ]
        ]
        _ = try converter.convertJSONEvents(JSONSerialization.data(withJSONObject: response))
        let output = try #require(
            (JSONSerialization.jsonObject(with: converter.finalJSON()) as? [String: Any])?["output"] as? [[String: Any]]
        )
        #expect(output.first?["namespace"] as? String == "team")
        #expect(output.first?["name"] as? String == "run")
        let next: [String: Any] = [
            "input": [
                ["type": "function_call", "namespace": "team", "name": "run", "call_id": "call-1", "arguments": "{}"]
            ]
        ]
        let nextMessages = try #require(
            ChatCompletionsBridge.request(next, model: "chat-model")["messages"] as? [[String: Any]])
        let calls = try #require(nextMessages.first?["tool_calls"] as? [[String: Any]])
        #expect((calls.first?["function"] as? [String: Any])?["name"] as? String == alias)
    }

    @Test func longToolNamesUseStableChatAliases() throws {
        let name = "mcp__" + String(repeating: "long_tool_", count: 10)
        let source: [String: Any] = [
            "input": "Hello", "tools": [["type": "function", "name": name, "parameters": ["type": "object"]]],
        ]
        let request = try ChatCompletionsBridge.request(source, model: "model")
        let tool = try #require((request["tools"] as? [[String: Any]])?.first?["function"] as? [String: Any])
        let alias = try #require(tool["name"] as? String)
        #expect(alias.count <= 64 && alias != name)
        #expect(try ChatCompletionsBridge.toolIdentities(source)[alias]?.name == name)
    }

    @Test func rejectsUnsupportedInputAndTruncatedStreams() throws {
        #expect(throws: ChatBridgeError.self) {
            try ChatCompletionsBridge.request(["input": "Hello", "tools": [["type": "web_search"]]], model: "model")
        }
        let converter = ChatResponseConverter()
        _ = try converter.consume(Data("data: {\"choices\":[{\"delta\":{\"content\":\"partial\"}}]}\n\n".utf8))
        #expect(throws: ChatBridgeError.self) { try converter.finish() }
    }
}

private func decodeEvents(_ data: Data) throws -> [[String: Any]] {
    try String(decoding: data, as: UTF8.self).components(separatedBy: "\n").filter { $0.hasPrefix("data: ") }.map {
        try #require(JSONSerialization.jsonObject(with: Data($0.dropFirst(6).utf8)) as? [String: Any])
    }
}
