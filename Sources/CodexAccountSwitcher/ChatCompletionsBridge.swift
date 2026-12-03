import CryptoKit
import Foundation

struct ChatBridgeError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Converts protocol structure only; unsupported built-in tools and opaque input
/// items fail explicitly so the router never silently loses conversation content.
enum ChatCompletionsBridge {
    struct ToolIdentity {
        let name: String
        let namespace: String?
        let custom: Bool
    }

    static func alias(name: String, namespace: String?) -> String {
        if namespace == nil, name.utf8.count <= 64,
            name.utf8.allSatisfy({
                (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
            })
        {
            return name
        }
        let namespace = namespace ?? ""
        let qualified = namespace.isEmpty ? name : namespace + "__" + name
        let prefix = String(
            qualified.map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") ? $0 : "_" }.prefix(40))
        let hash = SHA256.hash(data: Data((namespace + "\0" + name).utf8)).prefix(6).map { String(format: "%02x", $0) }
            .joined()
        return "ns_" + prefix + "_" + hash
    }

    static func flattenedTools(_ source: [String: Any]) throws -> [(String, ToolIdentity, [String: Any])] {
        var result: [(String, ToolIdentity, [String: Any])] = []
        for tool in source["tools"] as? [[String: Any]] ?? [] {
            if tool["type"] as? String == "namespace" {
                guard let namespace = tool["name"] as? String, let children = tool["tools"] as? [[String: Any]] else {
                    throw unsupported()
                }
                for child in children {
                    guard let name = child["name"] as? String, !name.isEmpty else { throw unsupported() }
                    result.append(
                        (
                            alias(name: name, namespace: namespace),
                            ToolIdentity(
                                name: name, namespace: namespace, custom: child["type"] as? String == "custom"), child
                        ))
                }
            } else {
                guard let name = tool["name"] as? String, !name.isEmpty else { throw unsupported() }
                result.append(
                    (
                        alias(name: name, namespace: nil),
                        ToolIdentity(name: name, namespace: nil, custom: tool["type"] as? String == "custom"), tool
                    ))
            }
        }
        guard Set(result.map { $0.0 }).count == result.count else { throw unsupported() }
        return result
    }

    static func toolIdentities(_ source: [String: Any]) throws -> [String: ToolIdentity] {
        Dictionary(uniqueKeysWithValues: try flattenedTools(source).map { ($0.0, $0.1) })
    }

    static func request(_ source: [String: Any], model: String, previousMessages: [[String: Any]] = []) throws
        -> [String: Any]
    {
        var messages = previousMessages
        if let instructions = source["instructions"] as? String, !instructions.isEmpty {
            messages.removeAll { $0["role"] as? String == "system" }
            messages.insert(["role": "system", "content": instructions], at: 0)
        }
        if let input = source["input"] as? String {
            messages.append(["role": "user", "content": input])
        } else if let items = source["input"] as? [[String: Any]] {
            var reasoning = ""
            for item in items {
                let type = item["type"] as? String ?? "message"
                switch type {
                case "message":
                    guard let role = item["role"] as? String else { throw unsupported() }
                    var message: [String: Any] = [
                        "role": role == "developer" ? "system" : role,
                        "content": try content(item["content"]),
                    ]
                    if role == "assistant", !reasoning.isEmpty {
                        message["reasoning_content"] = reasoning
                        reasoning = ""
                    }
                    messages.append(message)
                case "function_call", "custom_tool_call":
                    guard let name = item["name"] as? String, let id = item["call_id"] as? String else {
                        throw unsupported()
                    }
                    let args: String
                    if type == "custom_tool_call" {
                        args = String(
                            decoding: try JSONSerialization.data(withJSONObject: [
                                "input": item["input"] as? String ?? ""
                            ]), as: UTF8.self)
                    } else {
                        args = item["arguments"] as? String ?? "{}"
                    }
                    let call: [String: Any] = [
                        "id": id, "type": "function",
                        "function": [
                            "name": alias(name: name, namespace: item["namespace"] as? String), "arguments": args,
                        ],
                    ]
                    if messages.last?["role"] as? String == "assistant" {
                        var last = messages.removeLast()
                        last["tool_calls"] = (last["tool_calls"] as? [[String: Any]] ?? []) + [call]
                        if !reasoning.isEmpty {
                            last["reasoning_content"] = reasoning
                            reasoning = ""
                        }
                        messages.append(last)
                    } else {
                        var message: [String: Any] = ["role": "assistant", "tool_calls": [call], "content": NSNull()]
                        if !reasoning.isEmpty {
                            message["reasoning_content"] = reasoning
                            reasoning = ""
                        }
                        messages.append(message)
                    }
                case "function_call_output", "custom_tool_call_output":
                    guard let id = item["call_id"] as? String else { throw unsupported() }
                    messages.append(["role": "tool", "tool_call_id": id, "content": try content(item["output"])])
                case "reasoning":
                    let summary = item["summary"] as? [[String: Any]] ?? []
                    let text = summary.compactMap { $0["text"] as? String }.joined(separator: "\n")
                    if text.isEmpty, item["encrypted_content"] != nil { throw unsupported() }
                    reasoning += text
                default: throw unsupported()
                }
            }
        } else {
            throw unsupported()
        }
        var result: [String: Any] = [
            "model": model, "messages": messages, "stream": source["stream"] as? Bool ?? false,
        ]
        for key in ["temperature", "top_p", "parallel_tool_calls", "user"] { result[key] = source[key] }
        result["max_tokens"] = source["max_output_tokens"]
        if let effort = (source["reasoning"] as? [String: Any])?["effort"] { result["reasoning_effort"] = effort }
        if source["stream"] as? Bool == true { result["stream_options"] = ["include_usage": true] }
        if source["tools"] != nil {
            result["tools"] = try flattenedTools(source).map { alias, _, tool -> [String: Any] in
                switch tool["type"] as? String {
                case "function":
                    if let callers = tool["allowed_callers"] as? [String], !callers.contains("direct") {
                        throw unsupported()
                    }
                    var function: [String: Any] = ["name": alias]
                    for key in ["description", "parameters", "strict"] { function[key] = tool[key] }
                    return ["type": "function", "function": function]
                case "custom":
                    return [
                        "type": "function",
                        "function": [
                            "name": alias, "description": tool["description"] as? String ?? "",
                            "parameters": [
                                "type": "object", "properties": ["input": ["type": "string"]], "required": ["input"],
                                "additionalProperties": false,
                            ],
                        ],
                    ]
                default: throw unsupported()
                }
            }
        }
        if let choice = source["tool_choice"] as? String {
            result["tool_choice"] = choice
        } else if let choice = source["tool_choice"] as? [String: Any], let name = choice["name"] as? String {
            result["tool_choice"] = [
                "type": "function", "function": ["name": alias(name: name, namespace: choice["namespace"] as? String)],
            ]
        }
        if let format = (source["text"] as? [String: Any])?["format"] as? [String: Any] {
            if format["type"] as? String == "json_schema" {
                var schema = format
                schema.removeValue(forKey: "type")
                result["response_format"] = ["type": "json_schema", "json_schema": schema]
            } else if format["type"] as? String == "json_object" {
                result["response_format"] = ["type": "json_object"]
            }
        }
        return result
    }

    private static func content(_ value: Any?) throws -> Any {
        if let text = value as? String { return text }
        guard let parts = value as? [[String: Any]] else { throw unsupported() }
        return try parts.map { part -> [String: Any] in
            switch part["type"] as? String {
            case "input_text", "output_text", "text": return ["type": "text", "text": part["text"] as? String ?? ""]
            case "input_image":
                guard let url = part["image_url"] as? String else { throw unsupported() }
                var image: [String: Any] = ["url": url]
                image["detail"] = part["detail"]
                return ["type": "image_url", "image_url": image]
            case "refusal": return ["type": "text", "text": part["refusal"] as? String ?? ""]
            default: throw unsupported()
            }
        }
    }

    static func unsupported() -> ChatBridgeError {
        ChatBridgeError(
            message:
                "This Chat Completions route cannot represent this Responses input or built-in tool. Use a Responses upstream, disable built-in web search, or resend full text/image/function-tool history."
        )
    }
}

/// Incremental SSE decoder and Responses event encoder. Bounded partial frames and
/// total output prevent an untrusted upstream from growing memory without limit.
final class ChatResponseConverter {
    let responseID = "resp_switcher_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
    private let model: String
    private let customTools: Set<String>
    private let toolIdentities: [String: ChatCompletionsBridge.ToolIdentity]
    private var buffer = Data()
    private var eventData = Data()
    private var sequence = 0
    private var started = false
    private(set) var completed = false
    private var finishReason: String?
    private var usage: [String: Any] = [:]
    private var items: [[String: Any]] = []
    private var textIndex: Int?
    private var reasoningIndex: Int?
    private var text = ""
    private var reasoning = ""
    private var tools: [Int: Tool] = [:]
    private var outputBytes = 0
    private struct Tool {
        var index: Int
        var name: String
        var callID: String
        var arguments: String
        var custom: Bool
    }

    init(
        model: String = "switcher-routed-model", customTools: Set<String> = [],
        toolIdentities: [String: ChatCompletionsBridge.ToolIdentity] = [:]
    ) {
        self.model = model
        self.customTools = customTools
        self.toolIdentities = toolIdentities
    }

    var assistantMessage: [String: Any] {
        var message: [String: Any] = ["role": "assistant", "content": text.isEmpty ? NSNull() : text]
        if !reasoning.isEmpty { message["reasoning_content"] = reasoning }
        if !tools.isEmpty {
            message["tool_calls"] = tools.sorted { $0.key < $1.key }.map { _, tool in
                ["id": tool.callID, "type": "function", "function": ["name": tool.name, "arguments": tool.arguments]]
                    as [String: Any]
            }
        }
        return message
    }

    func consume(_ data: Data) throws -> Data {
        guard !completed else { return Data() }
        buffer.append(data)
        guard buffer.count + eventData.count <= 1_048_576 else {
            throw ChatBridgeError(message: "Upstream stream frame is too large.")
        }
        var output = Data()
        while let newline = buffer.firstIndex(of: 10) {
            var line = Data(buffer[..<newline])
            buffer.removeSubrange(...newline)
            if line.last == 13 { line.removeLast() }
            if line.isEmpty {
                if !eventData.isEmpty {
                    output += try consumeEvent(eventData)
                    eventData = Data()
                }
            } else if line.starts(with: Data("data:".utf8)) {
                var payload = Data(line.dropFirst(5))
                if payload.first == 32 { payload.removeFirst() }
                if !eventData.isEmpty { eventData.append(10) }
                eventData += payload
            }
        }
        return output
    }

    func finish() throws -> Data {
        if completed { return Data() }
        var output = try consume(Data("\n\n".utf8))
        if !completed {
            guard finishReason != nil else {
                throw ChatBridgeError(message: "The upstream stream ended before completing a response.")
            }
            output += try complete()
        }
        return output
    }

    func convertJSONEvents(_ data: Data) throws -> Data {
        guard let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let choice = (payload["choices"] as? [[String: Any]])?.first,
            let message = choice["message"] as? [String: Any]
        else { throw ChatCompletionsBridge.unsupported() }
        var output = try apply(delta: message)
        finishReason = choice["finish_reason"] as? String ?? "stop"
        usage = payload["usage"] as? [String: Any] ?? [:]
        output += try complete()
        return output
    }

    func finalJSON() throws -> Data {
        guard completed else { throw ChatCompletionsBridge.unsupported() }
        return try JSONSerialization.data(withJSONObject: response(status: status))
    }

    private var status: String {
        ["length", "content_filter"].contains(finishReason ?? "") ? "incomplete" : "completed"
    }

    private func consumeEvent(_ data: Data) throws -> Data {
        if data == Data("[DONE]".utf8) {
            guard finishReason != nil else {
                throw ChatBridgeError(message: "The upstream stream ended before completing a response.")
            }
            return try complete()
        }
        guard let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any], payload["error"] == nil
        else {
            throw ChatBridgeError(message: "The upstream returned an invalid Chat Completions stream.")
        }
        var output = try start()
        if let usage = payload["usage"] as? [String: Any] { self.usage = usage }
        for choice in payload["choices"] as? [[String: Any]] ?? [] {
            guard (choice["index"] as? Int ?? 0) == 0 else { continue }
            if let delta = choice["delta"] as? [String: Any] { output += try apply(delta: delta) }
            if let reason = choice["finish_reason"] as? String { finishReason = reason }
        }
        return output
    }

    private func start() throws -> Data {
        guard !started else { return Data() }
        started = true
        return try event("response.created", ["response": response(status: "in_progress")])
            + event("response.in_progress", ["response": response(status: "in_progress")])
    }

    private func apply(delta: [String: Any]) throws -> Data {
        var output = try start()
        for (key, isReasoning) in [("reasoning_content", true), ("content", false), ("refusal", false)] {
            guard let value = delta[key] as? String, !value.isEmpty else { continue }
            outputBytes += value.utf8.count
            guard outputBytes <= 16 * 1_048_576 else { throw ChatCompletionsBridge.unsupported() }
            var index = isReasoning ? reasoningIndex : textIndex
            if index == nil {
                index = items.count
                let item: [String: Any] =
                    isReasoning
                    ? ["id": "rs_\(UUID())", "type": "reasoning", "summary": []]
                    : [
                        "id": "msg_\(UUID())", "type": "message", "role": "assistant", "status": "in_progress",
                        "content": [],
                    ]
                items.append(item)
                output += try event("response.output_item.added", ["output_index": index!, "item": item])
                let part: [String: Any] =
                    isReasoning
                    ? ["type": "summary_text", "text": ""] : ["type": "output_text", "text": "", "annotations": []]
                output += try event(
                    isReasoning ? "response.reasoning_summary_part.added" : "response.content_part.added",
                    [
                        "item_id": item["id"]!, "output_index": index!,
                        isReasoning ? "summary_index" : "content_index": 0, "part": part,
                    ])
                if isReasoning { reasoningIndex = index } else { textIndex = index }
            }
            if isReasoning { reasoning += value } else { text += value }
            output += try event(
                isReasoning ? "response.reasoning_summary_text.delta" : "response.output_text.delta",
                [
                    "item_id": items[index!]["id"]!, "output_index": index!,
                    isReasoning ? "summary_index" : "content_index": 0, "delta": value,
                ])
        }
        for call in delta["tool_calls"] as? [[String: Any]] ?? [] {
            let key = call["index"] as? Int ?? tools.count
            let function = call["function"] as? [String: Any] ?? [:]
            if tools[key] == nil {
                guard let name = function["name"] as? String, !name.isEmpty else {
                    throw ChatCompletionsBridge.unsupported()
                }
                let id = call["id"] as? String ?? "call_\(UUID())"
                let identity = toolIdentities[name]
                let custom = identity?.custom ?? customTools.contains(name)
                let index = items.count
                var item: [String: Any] = [
                    "id": "fc_\(UUID())", "type": custom ? "custom_tool_call" : "function_call",
                    "status": "in_progress", "call_id": id, "name": identity?.name ?? name,
                    custom ? "input" : "arguments": "",
                ]
                if let namespace = identity?.namespace { item["namespace"] = namespace }
                items.append(item)
                tools[key] = Tool(index: index, name: name, callID: id, arguments: "", custom: custom)
                output += try event("response.output_item.added", ["output_index": index, "item": item])
            }
            if let args = function["arguments"] as? String {
                tools[key]!.arguments += args
                outputBytes += args.utf8.count
                guard outputBytes <= 16 * 1_048_576 else { throw ChatCompletionsBridge.unsupported() }
                let tool = tools[key]!
                if !tool.custom, !args.isEmpty {
                    output += try event(
                        "response.function_call_arguments.delta",
                        ["item_id": items[tool.index]["id"]!, "output_index": tool.index, "delta": args])
                }
            }
        }
        return output
    }

    private func complete() throws -> Data {
        guard !completed else { return Data() }
        var output = try start()
        for (index, value, isReasoning) in [(textIndex, text, false), (reasoningIndex, reasoning, true)] {
            guard let index else { continue }
            let part: [String: Any] =
                isReasoning
                ? ["type": "summary_text", "text": value] : ["type": "output_text", "text": value, "annotations": []]
            let common: [String: Any] = [
                "item_id": items[index]["id"]!, "output_index": index,
                isReasoning ? "summary_index" : "content_index": 0, "text": value,
            ]
            output += try event(
                isReasoning ? "response.reasoning_summary_text.done" : "response.output_text.done", common)
            var partEvent = common
            partEvent.removeValue(forKey: "text")
            partEvent["part"] = part
            output += try event(
                isReasoning ? "response.reasoning_summary_part.done" : "response.content_part.done", partEvent)
            items[index][isReasoning ? "summary" : "content"] = [part]
            if !isReasoning { items[index]["status"] = "completed" }
            output += try event("response.output_item.done", ["output_index": index, "item": items[index]])
        }
        for (_, tool) in tools.sorted(by: { $0.key < $1.key }) {
            var value = tool.arguments
            let key = tool.custom ? "input" : "arguments"
            if tool.custom {
                guard let args = try JSONSerialization.jsonObject(with: Data(tool.arguments.utf8)) as? [String: Any],
                    let input = args["input"] as? String
                else { throw ChatCompletionsBridge.unsupported() }
                value = input
                output += try event(
                    "response.custom_tool_call_input.delta",
                    ["item_id": items[tool.index]["id"]!, "output_index": tool.index, "delta": value])
            }
            items[tool.index][key] = value
            items[tool.index]["status"] = "completed"
            output += try event(
                tool.custom ? "response.custom_tool_call_input.done" : "response.function_call_arguments.done",
                ["item_id": items[tool.index]["id"]!, "output_index": tool.index, key: value])
            output += try event("response.output_item.done", ["output_index": tool.index, "item": items[tool.index]])
        }
        completed = true
        output += try event(
            status == "completed" ? "response.completed" : "response.incomplete", ["response": response(status: status)]
        )
        return output
    }

    private func response(status: String) -> [String: Any] {
        let input = usage["prompt_tokens"] as? Int ?? 0
        let output = usage["completion_tokens"] as? Int ?? 0
        var result: [String: Any] = [
            "id": responseID, "object": "response", "created_at": Int(Date().timeIntervalSince1970),
            "status": status, "model": model, "output": items, "error": NSNull(), "incomplete_details": NSNull(),
            "usage": [
                "input_tokens": input, "output_tokens": output, "total_tokens": input + output,
                "input_tokens_details": [
                    "cached_tokens": (usage["prompt_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int ?? 0
                ],
                "output_tokens_details": [
                    "reasoning_tokens": (usage["completion_tokens_details"] as? [String: Any])?["reasoning_tokens"]
                        as? Int ?? 0
                ],
            ],
        ]
        if status == "incomplete" {
            result["incomplete_details"] = ["reason": finishReason == "length" ? "max_output_tokens" : "content_filter"]
        }
        return result
    }

    private func event(_ type: String, _ fields: [String: Any]) throws -> Data {
        sequence += 1
        var object = fields
        object["type"] = type
        object["sequence_number"] = sequence
        return Data("event: \(type)\ndata: ".utf8) + (try JSONSerialization.data(withJSONObject: object))
            + Data("\n\n".utf8)
    }
}
