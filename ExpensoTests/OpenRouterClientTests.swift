import Foundation
import Testing
@testable import Expenso

@Suite("OpenRouter — isolated mocked transport and privacy contract")
struct OpenRouterClientTests {
    private func completion(_ message: OpenRouterMessage, finish: String = "stop") throws -> Data {
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(message))
        return try JSONSerialization.data(withJSONObject: ["choices": [["message": encoded, "finish_reason": finish]]])
    }

    @Test("GPT-5 requests retain medium reasoning while other models receive no reasoning override",
          arguments: ["openai/gpt-5", "openai/gpt-5-mini", "openai/gpt-4.1-mini", "google/gemini-2.5-flash-lite"])
    func reasoningEffortPayload(_ model: String) async throws {
        let expected = OpenRouterMessage(role: "assistant", content: "Hello")
        let fixture = RouterFixture(reply: .http(200, try completion(expected)))
        defer { fixture.dispose() }
        let response = try await fixture.client.complete(apiKey: "fixture", model: model,
            messages: [.init(role: "user", content: "Hello")], requireTools: false, allowTools: true)
        #expect(response == expected && fixture.requests.count == 1)
        let request = try #require(fixture.requests.first)
        let payload = try fixture.body(request)
        #expect(payload["model"] as? String == model && payload["tool_choice"] as? String == "auto")
        if model.hasPrefix("openai/gpt-5") {
            let reasoning = try #require(payload["reasoning"] as? [String: String])
            #expect(reasoning == ["effort": "medium"])
        } else { #expect(payload["reasoning"] == nil) }
    }

    @Test("Planning requests require only the two read-only tools and deny provider data collection")
    func planningRequest() async throws {
        let call = OpenRouterToolCall(id: "call-1", function: .init(name: "query_spending", arguments: "{}"))
        let expected = OpenRouterMessage(role: "assistant", tool_calls: [call])
        let fixture = RouterFixture(reply: .http(200, try completion(expected, finish: "tool_calls")))
        defer { fixture.dispose() }
        let response = try await fixture.client.complete(apiKey: "fixture-key", model: OpenRouterClient.defaultModelID,
            messages: [.init(role: "user", content: "What did I spend this month?")], requireTools: true)
        #expect(response == expected)
        let request = try #require(fixture.requests.first)
        #expect(fixture.requests.count == 1)
        #expect(request.url?.absoluteString == "https://openrouter.ai/api/v1/chat/completions")
        #expect(request.httpMethod == "POST")
        let authenticated = request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-key"
        #expect(authenticated) // Never render the header/key in assertion diagnostics.
        let payload = try fixture.body(request)
        #expect(payload["tool_choice"] as? String == "required")
        #expect(payload["max_tokens"] as? Int == 800)
        let provider = try #require(payload["provider"] as? [String: Any])
        #expect(provider["data_collection"] as? String == "deny")
        #expect(provider["require_parameters"] as? Bool == true)
        #expect(provider["allow_fallbacks"] == nil)
        let tools = try #require(payload["tools"] as? [[String: Any]])
        let functions = tools.compactMap { $0["function"] as? [String: Any] }
        #expect(functions.compactMap { $0["name"] as? String } == ["query_spending", "clarify_spending_question"])
        let parameters = try #require(functions.first?["parameters"] as? [String: Any])
        #expect(parameters["additionalProperties"] as? Bool == false)
        #expect(parameters["required"] as? [String] == ["period", "startDate", "endDate", "kind", "category", "search"])
        let properties = try #require(parameters["properties"] as? [String: [String: Any]])
        #expect(properties["period"]?["enum"] as? [String] == ["thisMonth", "lastMonth", "thisWeek", "last7Days", "last30Days", "yearToDate", "allTime", "custom"])
        #expect(properties["kind"]?["enum"] as? [String] == ["expense", "income", "all"])
    }

    @Test("Automatic chat allows a direct answer or read-only exploration tools", arguments: [
        "answer", "query_spending", "clarify_spending_question", "list_spending_transactions",
        "query_selected_transactions", "get_spending_catalogue"
    ])
    func automaticChat(_ action: String) async throws {
        let expected: OpenRouterMessage
        if action == "answer" { expected = .init(role: "assistant", content: "Which period should I inspect?") }
        else { expected = .init(role: "assistant", tool_calls: [.init(id: "inspect-1",
            function: .init(name: action, arguments: "{}"))]) }
        let fixture = RouterFixture(reply: .http(200, try completion(expected,
            finish: action == "answer" ? "stop" : "tool_calls")))
        defer { fixture.dispose() }
        let answer = try await fixture.client.complete(apiKey: "fixture", model: "example/model",
            messages: [.init(role: "user", content: "Help me understand my spending")],
            requireTools: false, allowTools: true)
        #expect(answer == expected)
        let payload = try fixture.body(#require(fixture.requests.first))
        #expect(payload["tool_choice"] as? String == "auto")
        let tools = try #require(payload["tools"] as? [[String: Any]])
        let functions = tools.compactMap { $0["function"] as? [String: Any] }
        #expect(functions.compactMap { $0["name"] as? String } == ["query_spending", "clarify_spending_question",
            "list_spending_transactions", "query_selected_transactions", "get_spending_catalogue"])
        let list = try #require(functions.first(where: { $0["name"] as? String == "list_spending_transactions" })?["parameters"] as? [String: Any])
        let listProperties = try #require(list["properties"] as? [String: [String: Any]])
        #expect(listProperties["limit"]?["maximum"] as? Int == SpendingInvestigationLimits.pageSize)
        #expect(listProperties["limit"]?["minimum"] as? Int == 1)
        #expect(listProperties["offset"]?["minimum"] as? Int == 0)
        #expect(listProperties["spendingType"] == nil)
        #expect(listProperties["category"] == nil)
        #expect(listProperties["search"] == nil)
        let aggregate = try #require(functions.first(where: { $0["name"] as? String == "query_spending" })?["parameters"] as? [String: Any])
        #expect(aggregate["required"] as? [String] == ["period", "startDate", "endDate", "kind"])
        let aggregateProperties = try #require(aggregate["properties"] as? [String: Any])
        #expect(aggregateProperties["category"] == nil && aggregateProperties["spendingType"] == nil)
        let selected = try #require(functions.first(where: { $0["name"] as? String == "query_selected_transactions" })?["parameters"] as? [String: Any])
        let selectedProperties = try #require(selected["properties"] as? [String: [String: Any]])
        #expect(selectedProperties["ids"]?["maxItems"] as? Int == SpendingInvestigationLimits.selectedTransactions)
        #expect(selectedProperties["ids"]?["uniqueItems"] as? Bool == true)
        let catalogue = try #require(functions.first(where: { $0["name"] as? String == "get_spending_catalogue" })?["parameters"] as? [String: Any])
        #expect((catalogue["properties"] as? [String: Any])?.isEmpty == true)
        #expect((catalogue["required"] as? [String])?.isEmpty == true)
        #expect((payload["provider"] as? [String: Any])?["data_collection"] as? String == "deny")
    }

    @Test("Conversational chat accepts a year's worth of quarterly tool calls in a single reply")
    func quarterlyToolCalls() async throws {
        let calls = (1...4).map { quarter in
            OpenRouterToolCall(id: "quarter-\(quarter)", function: .init(name: "list_spending_transactions", arguments: "{}"))
        }
        let expected = OpenRouterMessage(role: "assistant", tool_calls: calls)
        let fixture = RouterFixture(reply: .http(200, try completion(expected, finish: "tool_calls")))
        defer { fixture.dispose() }
        let response = try await fixture.client.complete(apiKey: "fixture", model: OpenRouterClient.defaultModelID,
            messages: [.init(role: "user", content: "How much did I spend on air tickets in 2026?")],
            requireTools: false, allowTools: true)
        #expect(response == expected)
    }

    @Test("Assistant tool continuations replay the provider's reasoning blocks with the tool results")
    func reasoningToolContinuation() async throws {
        let details: [[String: Any]] = [
            ["type": "reasoning.summary", "id": NSNull(), "summary": "Inspect the ledger.", "index": 0],
            ["type": "reasoning.encrypted", "data": "opaque-fixture", "format": "openai-responses-v1", "index": 1]
        ]
        let wireMessage: [String: Any] = ["role": "assistant", "content": NSNull(), "reasoning_details": details,
            "tool_calls": [["id": "quarter", "type": "function",
                            "function": ["name": "list_spending_transactions", "arguments": "{}"]]]]
        let data = try JSONSerialization.data(withJSONObject: ["choices": [["finish_reason": "tool_calls", "message": wireMessage]]])
        let fixture = RouterFixture(reply: .http(200, data))
        defer { fixture.dispose() }
        let question = OpenRouterMessage(role: "user", content: "Air tickets in 2026?")
        let reply = try await fixture.client.complete(apiKey: "fixture", model: OpenRouterClient.defaultModelID,
            messages: [question], requireTools: false, allowTools: true)
        _ = try await fixture.client.complete(apiKey: "fixture", model: OpenRouterClient.defaultModelID,
            messages: [question, reply, .init(role: "tool", content: "{}", tool_call_id: "quarter")],
            requireTools: false, allowTools: true)
        let payload = try fixture.body(#require(fixture.requests.last))
        let messages = try #require(payload["messages"] as? [[String: Any]])
        #expect(messages[1]["reasoning_details"] as? NSArray == details as NSArray)
        #expect(messages[0]["reasoning_details"] == nil && messages[2]["reasoning_details"] == nil)
    }

    @Test("Provider errors delivered in HTTP 200 take precedence over partial completions", arguments: [false, true])
    func embeddedProviderError(_ atChoice: Bool) async throws {
        let error: [String: Any] = ["code": 429, "message": "private provider detail"]
        let payload: [String: Any] = atChoice
            ? ["choices": [["finish_reason": "stop", "message": ["role": "assistant", "content": "Partial"], "error": error]]]
            : ["error": error]
        let fixture = RouterFixture(reply: .http(200, try JSONSerialization.data(withJSONObject: payload)))
        defer { fixture.dispose() }
        await #expect(throws: OpenRouterError.rateLimited) {
            try await fixture.client.complete(apiKey: "fixture", model: OpenRouterClient.defaultModelID,
                messages: [.init(role: "user", content: "Question")], requireTools: false, allowTools: true)
        }
    }

    @Test("Errors and length limits take precedence over malformed assistant messages", arguments: [
        (#"{"error":{"code":429},"choices":[{"error":{"code":402},"finish_reason":"stop","message":{}}]}"#, OpenRouterError.rateLimited),
        (#"{"choices":[{"error":{"code":429,"message":{}},"finish_reason":"length","message":{}}]}"#, .rateLimited),
        (#"{"choices":[{"finish_reason":"length","message":{"role":"assistant","tool_calls":[{"id":"a","type":"function","function":{"name":"get_spending_catalogue"}}]}}]}"#, .outputLimit),
        (#"{"choices":[{"finish_reason":"tool_calls","message":{"role":"assistant","tool_calls":[{"id":"a","type":"function","function":{"name":"get_spending_catalogue"}}]}}]}"#, .malformed),
        (#"{"choices":[{"finish_reason":"stop","message":{}}]}"#, .malformed),
        (#"{"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"First"}},{"finish_reason":"stop","message":{"role":"assistant","content":"Second"}}]}"#, .malformed)
    ])
    func partialCompletionEnvelope(_ json: String, expected: OpenRouterError) async {
        let fixture = RouterFixture(reply: .http(200, Data(json.utf8)))
        defer { fixture.dispose() }
        await #expect(throws: expected) {
            try await fixture.client.complete(apiKey: "fixture", model: "example/model",
                messages: [.init(role: "user", content: "Question")], requireTools: false, allowTools: true)
        }
    }

    private func spendingStageFunctions(_ stage: OpenRouterSpendingStage, name: String, arguments: String) async throws -> [String: [String: Any]] {
        let call = OpenRouterToolCall(id: "decision", function: .init(name: name, arguments: arguments))
        let expected = OpenRouterMessage(role: "assistant", tool_calls: [call])
        let fixture = RouterFixture(reply: .http(200, try completion(expected, finish: "tool_calls")))
        defer { fixture.dispose() }
        let response = try await fixture.client.complete(apiKey: "fixture", model: "example/model",
            messages: [.init(role: "user", content: String(repeating: "x", count: 200_000))],
            requireTools: false, outputTokenLimit: SpendingInvestigationLimits.responseTokens, spendingStage: stage)
        #expect(response == expected)
        let payload = try fixture.body(#require(fixture.requests.first))
        #expect(payload["max_tokens"] as? Int == SpendingInvestigationLimits.responseTokens)
        #expect(payload["tool_choice"] as? String == "required")
        #expect(payload["parallel_tool_calls"] == nil && payload["response_format"] == nil)
        let provider = try #require(payload["provider"] as? [String: Any])
        #expect(provider["require_parameters"] as? Bool == true && provider["data_collection"] as? String == "deny")
        let tools = try #require(payload["tools"] as? [[String: Any]])
        var functions: [String: [String: Any]] = [:]
        for tool in tools {
            #expect(tool["type"] as? String == "function")
            let function = try #require(tool["function"] as? [String: Any])
            let name = try #require(function["name"] as? String)
            functions[name] = function
        }
        #expect(functions.count == tools.count)
        return functions
    }

    private func objectProperties(_ schema: Any?, requiring names: [String]) throws -> [String: [String: Any]] {
        let schema = try #require(schema as? [String: Any])
        #expect(schema["type"] as? String == "object" && schema["additionalProperties"] as? Bool == false)
        let required = try #require(schema["required"] as? [String])
        #expect(required.sorted() == names.sorted())
        let properties = try #require(schema["properties"] as? [String: [String: Any]])
        #expect(Set(properties.keys) == Set(names))
        return properties
    }

    @Test("Routing advertises four functions and one to twelve spending scopes")
    func spendingRouteSchema() async throws {
        let arguments = #"{"queries":[{"period":"custom","startDate":"2026-01-01","endDate":"2026-12-31","kind":"expense","purpose":"air tickets"}]}"#
        let functions = try await spendingStageFunctions(.route, name: "calculate_spending", arguments: arguments)
        #expect(Set(functions.keys) == ["reply_to_general_message", "explore_spending", "clarify_spending_question", "calculate_spending"])
        let reply = try objectProperties(functions["reply_to_general_message"]?["parameters"], requiring: ["text"])
        #expect(reply["text"]?["type"] as? String == "string")
        _ = try objectProperties(functions["explore_spending"]?["parameters"], requiring: [])
        let clarify = try objectProperties(functions["clarify_spending_question"]?["parameters"], requiring: ["question"])
        #expect(clarify["question"]?["type"] as? String == "string")
        let calculation = try objectProperties(functions["calculate_spending"]?["parameters"], requiring: ["queries"])
        let queries = try #require(calculation["queries"])
        #expect(queries["type"] as? String == "array")
        #expect(queries["minItems"] as? Int == 1 && queries["maxItems"] as? Int == 12)
        let scope = try objectProperties(queries["items"], requiring: ["period", "startDate", "endDate", "kind", "purpose"])
        #expect(scope.values.allSatisfy { $0["type"] as? String == "string" })
        #expect(scope["period"]?["enum"] as? [String] == ["thisMonth", "lastMonth", "thisWeek", "last7Days", "last30Days", "yearToDate", "allTime", "custom"])
        #expect(scope["kind"]?["enum"] as? [String] == ["expense", "income", "all"])
        let period = try #require(scope["period"]?["description"] as? String)
        #expect(period.contains("yyyy-01-01") && period.contains("yyyy-12-31"))
    }

    @Test("Page selection advertises matching IDs and an explicit continuation decision")
    func spendingSelectionSchema() async throws {
        let arguments = #"{"ids":[],"readNextPage":true}"#
        let functions = try await spendingStageFunctions(.selectPage, name: "select_spending_matches", arguments: arguments)
        #expect(Set(functions.keys) == ["select_spending_matches"])
        let function = try #require(functions["select_spending_matches"])
        let properties = try objectProperties(function["parameters"], requiring: ["ids", "readNextPage"])
        let ids = try #require(properties["ids"])
        #expect(ids["type"] as? String == "array" && ids["uniqueItems"] as? Bool == true)
        #expect(ids["minItems"] as? Int == 0 && ids["maxItems"] as? Int == SpendingInvestigationLimits.pageSize)
        let item = try #require(ids["items"] as? [String: Any])
        #expect(item["type"] as? String == "string" && item["minLength"] as? Int == 1 && item["maxLength"] as? Int == 128)
        #expect(properties["readNextPage"]?["type"] as? String == "boolean")
        let description = try #require(function["description"] as? String)
        #expect(description.contains("current page") && description.contains("next page"))
    }

    @Test("Spending stages require one assistant function call from their own allowlist",
          arguments: [OpenRouterSpendingStage.route, .selectPage],
          ["plain-stop", "stop-with-call", "no-calls", "two-calls", "other-stage", "legacy", "empty-id", "wrong-type", "wrong-role"])
    func invalidSpendingStageReply(_ stage: OpenRouterSpendingStage, _ scenario: String) async throws {
        let route = stage == .route
        let explore = OpenRouterFunction(name: "explore_spending", arguments: "{}")
        let select = OpenRouterFunction(name: "select_spending_matches", arguments: #"{"ids":[],"readNextPage":false}"#)
        let function: OpenRouterFunction
        switch scenario {
        case "other-stage": function = route ? select : explore
        case "legacy": function = .init(name: "get_spending_catalogue", arguments: "{}")
        default: function = route ? explore : select
        }
        var calls = [OpenRouterToolCall(id: scenario == "empty-id" ? "" : "a",
            type: scenario == "wrong-type" ? "custom" : "function", function: function)]
        if scenario == "two-calls" { calls.append(.init(id: "b", function: function)) }
        if scenario == "no-calls" || scenario == "plain-stop" { calls = [] }
        let message = OpenRouterMessage(role: scenario == "wrong-role" ? "user" : "assistant", content: "Finished", tool_calls: calls)
        let finish = ["plain-stop", "stop-with-call"].contains(scenario) ? "stop" : "tool_calls"
        let fixture = RouterFixture(reply: .http(200, try completion(message, finish: finish)))
        defer { fixture.dispose() }
        await #expect(throws: OpenRouterError.malformed) {
            try await fixture.client.complete(apiKey: "fixture", model: "example/model",
                messages: [.init(role: "user", content: "Question")], requireTools: false, allowTools: true, spendingStage: stage)
        }
        #expect(fixture.requests.count == 1)
    }

    @Test("Spending stages reject incompatible modes and enforce exploratory bounds before transport",
          arguments: [OpenRouterSpendingStage.route, .selectPage])
    func spendingStageBounds(_ stage: OpenRouterSpendingStage) async {
        let fixture = RouterFixture(reply: .http(200, Data()))
        defer { fixture.dispose() }
        let messages = [OpenRouterMessage(role: "system", content: "Plan"), .init(role: "user", content: "Question")]
        let conflicts: [(required: Bool, json: Bool, image: Data?)] = [
            (true, false, nil), (false, true, nil), (false, true, Data([0xff, 0xd8, 0xff, 0xd9]))
        ]
        for mode in conflicts {
            await #expect(throws: OpenRouterError.malformed) {
                try await fixture.client.complete(apiKey: "fixture", model: "example/model", messages: messages,
                    requireTools: mode.required, jsonOnly: mode.json, imageData: mode.image, spendingStage: stage)
            }
        }
        for limit in [0, SpendingInvestigationLimits.responseTokens + 1] {
            await #expect(throws: OpenRouterError.malformed) {
                try await fixture.client.complete(apiKey: "fixture", model: "example/model", messages: messages,
                    requireTools: false, outputTokenLimit: limit, spendingStage: stage)
            }
        }
        await #expect(throws: OpenRouterError.investigationTooLarge) {
            try await fixture.client.complete(apiKey: "fixture", model: "example/model",
                messages: [.init(role: "user", content: String(repeating: "x", count: SpendingInvestigationLimits.requestBytes))],
                requireTools: false, spendingStage: stage)
        }
        #expect(fixture.requests.isEmpty)
    }

    @Test("Automatic chat rejects unsupported tool batches and inconsistent finish reasons", arguments: [
        "unknown", "duplicate", "too-many", "empty-tools", "stop-with-tools", "empty-answer"
    ])
    func invalidAutomaticChat(_ scenario: String) async throws {
        let call = OpenRouterToolCall(id: "inspect-1", function: .init(name: "get_spending_catalogue", arguments: "{}"))
        let calls: [OpenRouterToolCall]
        switch scenario {
        case "unknown": calls = [.init(id: "inspect-1", function: .init(name: "delete_transaction", arguments: "{}"))]
        case "duplicate": calls = [call, call]
        case "too-many": calls = (0...SpendingInvestigationLimits.queryReads).map { .init(id: "inspect-\($0)", function: call.function) }
        case "empty-tools", "empty-answer": calls = []
        default: calls = [call]
        }
        let message = OpenRouterMessage(role: "assistant", content: " ", tool_calls: calls)
        let finish = ["stop-with-tools", "empty-answer"].contains(scenario) ? "stop" : "tool_calls"
        let fixture = RouterFixture(reply: .http(200, try completion(message, finish: finish)))
        defer { fixture.dispose() }
        await #expect(throws: OpenRouterError.malformed) {
            try await fixture.client.complete(apiKey: "fixture", model: "example/model",
                messages: [.init(role: "user", content: "Question")], requireTools: false, allowTools: true)
        }
        #expect(fixture.requests.count == 1)
    }

    @Test("Automatic chat preserves safe unfinished errors", arguments: ["length", "error", "private-provider-detail"])
    func automaticChatUnfinished(_ finish: String) async throws {
        let fixture = RouterFixture(reply: .http(200, try completion(.init(role: "assistant", content: "Partial"), finish: finish)))
        defer { fixture.dispose() }
        do {
            _ = try await fixture.client.complete(apiKey: "fixture", model: "example/model",
                messages: [.init(role: "user", content: "Question")], requireTools: false, allowTools: true)
            Issue.record("Expected unfinished response rejection")
        } catch {
            let expected: OpenRouterError = finish == "length" ? .outputLimit : .unfinished(finish == "error" ? "error" : "unknown")
            #expect(error as? OpenRouterError == expected)
            #expect(!error.localizedDescription.contains("private-provider-detail"))
        }
    }

    @Test("Automatic tools cannot mix with classification JSON or image extraction")
    func automaticChatJSONConflict() async {
        let fixture = RouterFixture(reply: .http(200, Data()))
        defer { fixture.dispose() }
        await #expect(throws: OpenRouterError.malformed) {
            try await fixture.client.complete(apiKey: "fixture", model: "example/model",
                messages: [.init(role: "user", content: "Question")], requireTools: false, allowTools: true, jsonOnly: true)
        }
        #expect(fixture.requests.isEmpty)
    }

    @Test("Legacy required planning does not accept exploration tools")
    func legacyPlanningToolsUnchanged() async throws {
        let call = OpenRouterToolCall(id: "catalogue", function: .init(name: "get_spending_catalogue", arguments: "{}"))
        let fixture = RouterFixture(reply: .http(200, try completion(.init(role: "assistant", tool_calls: [call]), finish: "tool_calls")))
        defer { fixture.dispose() }
        await #expect(throws: OpenRouterError.malformed) {
            try await fixture.client.complete(apiKey: "fixture", model: "example/model",
                messages: [.init(role: "user", content: "Question")], requireTools: true)
        }
    }

    @Test("Image requests use bounded data URLs and keep privacy routing without tools")
    func imageRequest() async throws {
        let fixture = RouterFixture(reply: .http(200, try completion(.init(role: "assistant", content: "{\"transactions\":[]}"))))
        defer { fixture.dispose() }
        let bytes = Data([0xff, 0xd8, 0xff, 0xd9])
        _ = try await fixture.client.complete(apiKey: "fixture-key", model: "google/gemini-2.5-flash",
            messages: [.init(role: "system", content: "Extract"), .init(role: "user", content: "This image")],
            requireTools: false, jsonOnly: true, outputTokenLimit: 4_000, imageData: bytes)
        let payload = try fixture.body(#require(fixture.requests.first))
        let messages = try #require(payload["messages"] as? [[String: Any]])
        let parts = try #require(messages[1]["content"] as? [[String: Any]])
        #expect((parts[1]["image_url"] as? [String: String])?["url"] == "data:image/jpeg;base64," + bytes.base64EncodedString())
        #expect(payload["max_tokens"] as? Int == 4_000 && payload["tools"] == nil)
        #expect((payload["provider"] as? [String: Any])?["data_collection"] as? String == "deny")
    }

    @Test("Invalid or oversized images never reach transport")
    func imageBounds() async throws {
        let fixture = RouterFixture(reply: .http(200, try completion(.init(role: "assistant", content: "{}"))))
        defer { fixture.dispose() }
        for bytes in [Data([1, 2, 3]), Data([0xff, 0xd8, 0xff]) + Data(repeating: 0, count: 3 * 1_024 * 1_024)] {
            do {
                _ = try await fixture.client.complete(apiKey: "fixture", model: "example/model",
                    messages: [.init(role: "system", content: "Extract"), .init(role: "user", content: "Image")],
                    requireTools: false, jsonOnly: true, imageData: bytes)
                Issue.record("Expected bounded rejection")
            } catch { #expect(error as? OpenRouterError == .malformed) }
        }
        #expect(fixture.requests.isEmpty)
    }

    @Test("Classification requests enforce JSON and privacy routing without chat tools")
    func classificationRequest() async throws {
        let fixture = RouterFixture(reply: .http(200, try completion(.init(role: "assistant", content: "{\"items\":[]}"))))
        defer { fixture.dispose() }
        _ = try await fixture.client.complete(apiKey: "fixture-key", model: "example/model",
            messages: [.init(role: "user", content: "[]")], requireTools: false, jsonOnly: true, outputTokenLimit: 2_000)
        let payload = try fixture.body(#require(fixture.requests.first))
        #expect(payload["max_tokens"] as? Int == 2_000)
        #expect((payload["response_format"] as? [String: String])?["type"] == "json_object")
        #expect(payload["tools"] == nil && payload["tool_choice"] == nil)
        #expect((payload["provider"] as? [String: Any])?["data_collection"] as? String == "deny")
    }

    @Test("Final requests carry tool evidence but expose no tools to the model")
    func finalRequest() async throws {
        let fixture = RouterFixture(reply: .http(200, try completion(.init(role: "assistant", content: "Total: 100 RUB."))))
        defer { fixture.dispose() }
        let call = OpenRouterToolCall(id: "query-1", function: .init(name: "query_spending", arguments: "{}"))
        let messages: [OpenRouterMessage] = [.init(role: "assistant", tool_calls: [call]),
            .init(role: "tool", content: "{\"totalExpense\":\"100\"}", tool_call_id: "query-1")]
        let response = try await fixture.client.complete(apiKey: "fixture-key", model: "example/model", messages: messages, requireTools: false)
        #expect(response.content == "Total: 100 RUB.")
        let payload = try fixture.body(#require(fixture.requests.first))
        #expect(payload["tools"] == nil && payload["tool_choice"] == nil)
        let encodedMessages = try JSONSerialization.data(withJSONObject: #require(payload["messages"]))
        #expect(try JSONDecoder().decode([OpenRouterMessage].self, from: encodedMessages) == messages)
    }

    @Test("HTTP errors are fixed safe messages, without retries or raw API details", arguments: [
        (401, OpenRouterError.authentication), (403, .authentication), (402, .credits),
        (429, .rateLimited), (503, .unavailable)
    ])
    func safeErrors(_ status: Int, expected: OpenRouterError) async {
        let fixture = RouterFixture(reply: .http(status, Data("private provider diagnostic".utf8)))
        defer { fixture.dispose() }
        do {
            _ = try await fixture.client.complete(apiKey: "fixture-key", model: "example/model",
                messages: [.init(role: "user", content: "Question")], requireTools: false)
            Issue.record("Expected a sanitized transport error")
        } catch {
            #expect(error as? OpenRouterError == expected)
            #expect(!error.localizedDescription.contains("private provider diagnostic"))
        }
        #expect(fixture.requests.count == 1)
    }

    @Test("Network errors are sanitized and URLSession cancellation propagates", arguments: [
        URLError.Code.notConnectedToInternet, .cancelled
    ])
    func transportErrors(_ code: URLError.Code) async {
        let fixture = RouterFixture(reply: .failure(code))
        defer { fixture.dispose() }
        do {
            _ = try await fixture.client.complete(apiKey: "fixture-key", model: "example/model",
                messages: [.init(role: "user", content: "Question")], requireTools: false)
            Issue.record("Expected transport failure")
        } catch {
            if code == .cancelled { #expect(error is CancellationError) }
            else { #expect(error as? OpenRouterError == .network) }
        }
    }

    @Test("Malformed, oversized and unfinished final responses are rejected", arguments: [
        "malformed", "oversized", "length", "content_filter", "tool_calls", "empty"
    ])
    func rejectedFinal(_ scenario: String) async throws {
        let data: Data
        if scenario == "malformed" { data = Data("not-json".utf8) }
        else if scenario == "oversized" { data = Data(repeating: 0x20, count: 1_048_577) }
        else { data = try completion(.init(role: "assistant", content: scenario == "empty" ? " " : "Partial"),
            finish: scenario == "empty" ? "stop" : scenario) }
        let fixture = RouterFixture(reply: .http(200, data))
        defer { fixture.dispose() }
        await #expect(throws: OpenRouterError.self) {
            try await fixture.client.complete(apiKey: "fixture-key", model: "example/model",
                messages: [.init(role: "user", content: "Question")], requireTools: false)
        }
    }

    @Test("Only length-limited responses are eligible for bounded classification recovery", arguments: ["length", "content_filter", "error", "private-provider-message", "missing"])
    func finishReasonPreserved(_ finish: String) async throws {
        var data = try completion(.init(role: "assistant", content: "Partial"), finish: finish)
        if finish == "missing" {
            var payload = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            var choices = try #require(payload["choices"] as? [[String: Any]])
            choices[0].removeValue(forKey: "finish_reason")
            payload["choices"] = choices
            data = try JSONSerialization.data(withJSONObject: payload)
        }
        let fixture = RouterFixture(reply: .http(200, data))
        defer { fixture.dispose() }
        do {
            _ = try await fixture.client.complete(apiKey: "fixture", model: "example/model",
                messages: [.init(role: "user", content: "[]")], requireTools: false, jsonOnly: true)
            Issue.record("Unfinished output must be rejected")
        } catch {
            let reason = finish == "private-provider-message" ? "unknown" : finish
            #expect(error as? OpenRouterError == (finish == "length" ? .outputLimit : .unfinished(reason)))
            #expect(!error.localizedDescription.contains("private-provider-message"))
        }
        #expect(fixture.requests.count == 1)
    }

    @Test("Unknown tool names and missing mandatory tool calls are rejected", arguments: [false, true])
    func invalidTools(_ missingCalls: Bool) async throws {
        let call = OpenRouterToolCall(id: "call-1", function: .init(name: "delete_everything", arguments: "{}"))
        let fixture = RouterFixture(reply: .http(200, try completion(.init(role: "assistant", tool_calls: missingCalls ? [] : [call]), finish: "tool_calls")))
        defer { fixture.dispose() }
        await #expect(throws: OpenRouterError.self) {
            try await fixture.client.complete(apiKey: "fixture-key", model: "example/model",
                messages: [.init(role: "user", content: "Question")], requireTools: true)
        }
    }

    @Test("Model listing is unauthenticated and requires both tool parameters")
    func modelCatalog() async throws {
        let payload = Data(#"{"data":[{"id":"plain","name":"Plain","pricing":{"prompt":"0","completion":"0"},"supported_parameters":["tools"]},{"id":"good","name":"Good","pricing":{"prompt":"0.0000001","completion":"0.0000004"},"supported_parameters":["tools","tool_choice"]},{"id":"none","name":"None","pricing":{"prompt":"0","completion":"0"}}]}"#.utf8)
        let fixture = RouterFixture(reply: .http(200, payload))
        defer { fixture.dispose() }
        let models = try await fixture.client.models()
        #expect(models.map(\.id) == ["good"])
        #expect(models.first?.priceLabel == "Input $0.1 · Output $0.4 / 1M tokens (USD)")
        let request = try #require(fixture.requests.first)
        #expect(request.url?.path == "/api/v1/models" && request.httpMethod == "GET")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.httpBody == nil)
    }

    @Test("Model catalog filters vision models by image input, text output, and response_format in one request")
    func imageModelCatalog() async throws {
        let payload = Data(#"""
        {"data":[
            {"id":"chat-only","name":"Chat Only","pricing":{"prompt":"0","completion":"0"},"supported_parameters":["tools","tool_choice","response_format"],"architecture":{"input_modalities":["text"],"output_modalities":["text"],"modality":"text->text"}},
            {"id":"vision-no-json","name":"Vision No JSON","pricing":{"prompt":"0","completion":"0"},"supported_parameters":["tools","tool_choice"],"architecture":{"input_modalities":["text","image"],"output_modalities":["text"],"modality":"text+image->text"}},
            {"id":"image-gen","name":"Image Generator","pricing":{"prompt":"0","completion":"0"},"supported_parameters":["response_format"],"architecture":{"input_modalities":["text","image"],"output_modalities":["image"],"modality":"text+image->image"}},
            {"id":"text-to-image","name":"Text To Image","pricing":{"prompt":"0","completion":"0"},"supported_parameters":["response_format"],"architecture":{"modality":"text->image"}},
            {"id":"vision-legacy","name":"Vision Legacy","pricing":{"prompt":"0.0000002","completion":"0.0000008"},"supported_parameters":["response_format"],"architecture":{"modality":"text+image->text"}},
            {"id":"vision-good","name":"Vision Good","pricing":{"prompt":"0.0000001","completion":"0.0000004"},"supported_parameters":["tools","tool_choice","response_format"],"architecture":{"input_modalities":["text","image"],"output_modalities":["text"],"modality":"text+image->text"}}
        ]}
        """#.utf8)
        let fixture = RouterFixture(reply: .http(200, payload))
        defer { fixture.dispose() }
        let catalog = try await fixture.client.modelCatalog()
        #expect(fixture.requests.count == 1)
        #expect(catalog.chatModels.map(\.id) == ["chat-only", "vision-good", "vision-no-json"])
        #expect(catalog.imageModels.map(\.id) == ["vision-good", "vision-legacy"])
    }

    @Test("Invalid authentication and pre-entry cancellation perform no HTTP")
    func beforeTransport() async {
        let fixture = RouterFixture(reply: .http(200, Data()))
        defer { fixture.dispose() }
        await #expect(throws: OpenRouterError.authentication) {
            try await fixture.client.complete(apiKey: " ", model: "example/model",
                messages: [.init(role: "user", content: "Question")], requireTools: false)
        }
        let operation = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await fixture.client.complete(apiKey: "fixture-key", model: "example/model",
                messages: [.init(role: "user", content: "Question")], requireTools: false)
        }
        await #expect(throws: CancellationError.self) { try await operation.value }
        #expect(fixture.requests.isEmpty)
    }

    @Test("Exploration accepts expanded context and still rejects oversized requests")
    func explorationRequestBudget() async throws {
        let expected = OpenRouterMessage(role: "assistant", content: "Finished")
        let fixture = RouterFixture(reply: .http(200, try completion(expected)))
        defer { fixture.dispose() }
        let result = try await fixture.client.complete(apiKey: "fixture-key", model: "example/model",
            messages: [.init(role: "user", content: String(repeating: "x", count: 200_000))],
            requireTools: false, allowTools: true, outputTokenLimit: SpendingInvestigationLimits.responseTokens)
        #expect(result == expected && fixture.requests.count == 1)
        let payload = try fixture.body(#require(fixture.requests.first))
        #expect(payload["max_tokens"] as? Int == SpendingInvestigationLimits.responseTokens)
        await #expect(throws: OpenRouterError.malformed) {
            try await fixture.client.complete(apiKey: "fixture-key", model: "example/model",
                messages: [.init(role: "user", content: "Hello")], requireTools: true,
                outputTokenLimit: SpendingInvestigationLimits.responseTokens)
        }
        do {
            _ = try await fixture.client.complete(apiKey: "fixture-key", model: "example/model",
                messages: [.init(role: "user", content: String(repeating: "x", count: SpendingInvestigationLimits.requestBytes))],
                requireTools: false, allowTools: true)
            Issue.record("Expected an oversized investigation to stop before the network")
        } catch {
            #expect(error.localizedDescription.contains("shorter period"))
        }
        #expect(fixture.requests.count == 1)
    }

    @Test("Mandatory planning keeps its request bound even when allowTools is also set", arguments: [false, true])
    func oversizedRequest(_ allowTools: Bool) async {
        let fixture = RouterFixture(reply: .http(200, Data()))
        defer { fixture.dispose() }
        await #expect(throws: OpenRouterError.malformed) {
            try await fixture.client.complete(apiKey: "fixture-key", model: "example/model",
                messages: [.init(role: "user", content: String(repeating: "x", count: 131_072))], requireTools: true, allowTools: allowTools)
        }
        #expect(fixture.requests.isEmpty)
    }

    @Test("More than three tool calls are refused")
    func toolCallLimit() async throws {
        let calls = (0..<4).map { OpenRouterToolCall(id: "call-\($0)", function: .init(name: "query_spending", arguments: "{}")) }
        let fixture = RouterFixture(reply: .http(200, try completion(.init(role: "assistant", tool_calls: calls), finish: "tool_calls")))
        defer { fixture.dispose() }
        await #expect(throws: OpenRouterError.malformed) {
            try await fixture.client.complete(apiKey: "fixture-key", model: "example/model",
                messages: [.init(role: "user", content: "Question")], requireTools: true)
        }
    }

    @Test("The default redirect policy refuses same-host and external destinations", arguments: [
        "https://openrouter.ai/other", "https://other.example/receive"
    ])
    func redirectPolicy(_ destination: String) async throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let origin = URL(string: "https://openrouter.ai/api/v1/chat/completions")!
        let response = try #require(HTTPURLResponse(url: origin, statusCode: 307, httpVersion: nil, headerFields: nil))
        let task = session.dataTask(with: origin)
        let redirected: URLRequest? = await withCheckedContinuation { continuation in
            OpenRouterRedirectBlocker().urlSession(session, task: task, willPerformHTTPRedirection: response,
                newRequest: URLRequest(url: URL(string: destination)!)) { continuation.resume(returning: $0) }
        }
        #expect(redirected == nil)
    }
}

/// Test-only unchecked Sendable: all registry, response and request state is locked.
private final class RouterFixture: @unchecked Sendable {
    enum Reply { case http(Int, Data), failure(URLError.Code) }
    let id: String
    private let lock = NSLock()
    private let reply: Reply
    private var recorded: [URLRequest] = []
    private var session: URLSession!
    let client: OpenRouterClient
    init(reply: Reply) {
        let id = UUID().uuidString
        self.id = id
        self.reply = reply
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RouterURLProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Expenso-Test-ID": id]
        let session = URLSession(configuration: configuration)
        self.session = session
        client = OpenRouterClient(session: session)
        RouterURLProtocol.registry.insert(self)
    }
    var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return recorded }
    func respond(to request: URLRequest) -> Reply {
        lock.lock(); defer { lock.unlock() }; recorded.append(request); return reply
    }
    func dispose() { session.invalidateAndCancel(); RouterURLProtocol.registry.remove(id) }
    func body(_ request: URLRequest) throws -> [String: Any] {
        let data: Data
        if let body = request.httpBody { data = body }
        else if let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var bytes = [UInt8](repeating: 0, count: 4096)
            var buffer = Data()
            while stream.hasBytesAvailable {
                let count = stream.read(&bytes, maxLength: bytes.count)
                guard count > 0 else { break }
                buffer.append(contentsOf: bytes.prefix(count))
            }
            data = buffer
        } else { throw OpenRouterError.malformed }
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}

private final class RouterRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var fixtures: [String: RouterFixture] = [:]
    func insert(_ fixture: RouterFixture) { lock.lock(); defer { lock.unlock() }; fixtures[fixture.id] = fixture }
    func remove(_ id: String) { lock.lock(); defer { lock.unlock() }; fixtures[id] = nil }
    func get(_ id: String) -> RouterFixture? { lock.lock(); defer { lock.unlock() }; return fixtures[id] }
}

private final class RouterURLProtocol: URLProtocol {
    static let registry = RouterRegistry()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let id = request.value(forHTTPHeaderField: "X-Expenso-Test-ID"), let fixture = Self.registry.get(id) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return
        }
        switch fixture.respond(to: request) {
        case .failure(let code): client?.urlProtocol(self, didFailWithError: URLError(code))
        case .http(let status, let data):
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                headerFields: ["Content-Type": "application/json", "Content-Length": String(data.count)])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}
