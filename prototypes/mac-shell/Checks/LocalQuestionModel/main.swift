import Foundation
import PaneNavigation

private final class ModelFixture: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = URL(string: "http://127.0.0.1:11434/v1/chat/completions")!
        precondition(request.url == url && request.httpMethod == "POST")
        precondition(request.value(forHTTPHeaderField: "Authorization") == nil)
        guard let bytes = requestBody(),
              let body = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any] else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotParseResponse))
            return
        }
        let messages = body["messages"] as! [[String: String]]
        precondition(Set(body.keys) == ["model", "messages", "stream", "temperature", "max_tokens", "response_format"])
        precondition(messages.count == 2 && messages[0]["role"] == "system" && messages[1]["role"] == "user")
        precondition(body["model"] as? String == "fixture-model")
        let format = body["response_format"] as! [String: Any]
        let definition = format["json_schema"] as! [String: Any]
        let schema = definition["schema"] as! [String: Any]
        precondition(format["type"] as? String == "json_schema" && definition["strict"] as? Bool == true)
        let question = messages[1]["content"]
        if definition["name"] as? String == "pairfinder_selection_status_field" {
            let properties = schema["properties"] as! [String: [String: Any]]
            let actions = properties["action"]?["enum"] as? [String]
            guard Set(actions ?? []) == ["video_duration", "file_size", "file_count", "unsupported"],
                  question == "Give me a tally of the regular files in this selection." else {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotParseResponse))
                return
            }
            respond(#"{"action":"file_count"}"#, from: url)
            return
        }
        if definition["name"] as? String == "pairfinder_draft_grouping" {
            let properties = schema["properties"] as! [String: [String: Any]]
            precondition(schema["additionalProperties"] as? Bool == false && schema["required"] as? [String] == ["action"])
            precondition(Set(properties["action"]?["enum"] as! [String]) == ["drafts_with_customers", "drafts_together", "unsupported"])
            precondition(messages[0]["content"]?.contains("drafts_with_customers") == true)
            let reply: String
            switch question {
            case "Give every client their own set of works in progress":
                reply = #"{ "action": "drafts_with_customers" }"#
            case "Make one common place for every rough copy":
                reply = #"{"action":"drafts_together"}"#
            case "Delete the rough copies":
                reply = #"{"action":"unsupported"}"#
            case "Use a custom location":
                reply = #"{"action":"drafts_together","destination":"/tmp"}"#
            case "Return two different answers":
                reply = #"{"action":"unsupported","action":"drafts_together"}"#
            case "Apply a plan":
                reply = #"{"action":"apply"}"#
            case "pause until canceled": return
            default: preconditionFailure("Unapproved refinement text")
            }
            respond(reply, from: url)
            return
        }
        let variants = schema["anyOf"] as! [[String: Any]]
        precondition(variants.count == 2 && variants.allSatisfy { $0["additionalProperties"] as? Bool == false })
        let actions = variants.flatMap { variant in
            let properties = variant["properties"] as! [String: [String: Any]]
            return properties["action"]?["enum"] as! [String]
        }
        precondition(Set(actions) == ["find_filename", "invoices_last_month", "explain_selection", "organize_preview", "unsupported"])
        let reply: String
        if question == "pause until canceled" { return }
        if question == "server unavailable" {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        switch question {
        case "Find the billing statements from the previous month": reply = "{\"action\":\"invoices_last_month\"}"
        case "Pictures from the trip": reply = "{\"action\":\"find_filename\",\"name\":\"trip\"}"
        case "selected file": reply = "{\"action\":\"explain_selection\"}"
        case "organize": reply = "{\"action\":\"organize_preview\"}"
        case "unsupported": reply = "{\"action\":\"unsupported\"}"
        case "unexpected path": reply = "{\"action\":\"find_filename\",\"name\":\"../private\"}"
        default: reply = "{\"action\":\"organize_preview\",\"path\":\"/\"}"
        }
        respond(reply, from: url)
    }

    private func respond(_ reply: String, from url: URL) {
        let result = try! JSONSerialization.data(withJSONObject: ["choices": [["message": ["content": reply]]]])
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: result)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func requestBody() -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var body = Data()
        var buffer = [UInt8](repeating: 0, count: 1_024)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count == 0 { return body }
            if count < 0 || body.count + count > 8_192 { return nil }
            body.append(contentsOf: buffer.prefix(count))
        }
    }

    override func stopLoading() {}
}

@main
struct ModelChecks {
    static func main() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ModelFixture.self]
        let field = try await LocalQuestionModel.selectionField(
            description: "Give me a tally of the regular files in this selection.", model: "fixture-model", configuration: config
        )
        precondition(field == .fileCount)
        func group(_ refinement: String) async throws -> Bool {
            try await LocalQuestionModel.draftsWithCustomers(refinement: refinement, model: "fixture-model", configuration: config)
        }
        let grouped = try await group("Give every client their own set of works in progress")
        precondition(grouped)
        let together = try await group("Make one common place for every rough copy")
        precondition(!together)
        do { _ = try await group("Delete the rough copies"); preconditionFailure("accepted unsupported refinement") }
        catch LocalQuestionModel.Failure.unsupported {}
        for prompt in ["Use a custom location", "Return two different answers", "Apply a plan"] {
            do { _ = try await group(prompt); preconditionFailure("accepted invalid grouping action") }
            catch LocalQuestionModel.Failure.invalidReply {}
        }
        let canceledGrouping = Task { try await group("pause until canceled") }
        try await Task.sleep(nanoseconds: 50_000_000)
        canceledGrouping.cancel()
        do { _ = try await canceledGrouping.value; preconditionFailure("accepted a canceled refinement") }
        catch is CancellationError {}
        func interpret(_ question: String) async throws -> FolderQuestion {
            try await LocalQuestionModel.interpret(question: question, model: "fixture-model", configuration: config)
        }
        let invoices = try await interpret("Find the billing statements from the previous month")
        precondition(invoices == FolderQuestion(text: "Find last month’s invoices"))
        let filenames = try await interpret("Pictures from the trip")
        precondition(filenames == .filenames("trip"))
        let explanation = try await interpret("selected file")
        precondition(explanation == .explainSelection && explanation.arguments(root: Data(), selectedName: nil) == nil)
        let review = try await interpret("organize")
        precondition(review == .organize)
        do { _ = try await interpret("unexpected path"); preconditionFailure("accepted model path") }
        catch LocalQuestionModel.Failure.invalidReply {}
        do { _ = try await interpret("unexpected field"); preconditionFailure("accepted extra field") }
        catch LocalQuestionModel.Failure.invalidReply {}
        do { _ = try await interpret("unsupported"); preconditionFailure("accepted unsupported action") }
        catch LocalQuestionModel.Failure.unsupported {}
        do { _ = try await interpret("server unavailable"); preconditionFailure("reported success while unavailable") }
        catch LocalQuestionModel.Failure.unavailable {}
        let cancelled = Task { try await interpret("pause until canceled") }
        try await Task.sleep(nanoseconds: 50_000_000)
        cancelled.cancel()
        do { _ = try await cancelled.value; preconditionFailure("accepted a canceled request") }
        catch is CancellationError {}
        do {
            _ = try await LocalQuestionModel.interpret(question: "private question", model: "example:cloud", configuration: config)
            preconditionFailure("accepted a cloud model name")
        } catch LocalQuestionModel.Failure.invalidInput {}
        print("Local model disclosure and intent fixtures passed")
    }
}
