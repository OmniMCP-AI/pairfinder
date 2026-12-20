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
        let variants = schema["anyOf"] as! [[String: Any]]
        precondition(format["type"] as? String == "json_schema" && definition["strict"] as? Bool == true)
        precondition(variants.count == 2 && variants.allSatisfy { $0["additionalProperties"] as? Bool == false })
        let actions = variants.flatMap { variant in
            let properties = variant["properties"] as! [String: [String: Any]]
            return properties["action"]?["enum"] as! [String]
        }
        precondition(Set(actions) == ["find_filename", "invoices_last_month", "explain_selection", "organize_preview", "unsupported"])
        let reply: String
        let question = messages[1]["content"]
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
