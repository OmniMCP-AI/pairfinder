import Foundation
import PaneNavigation
import XCTest

final class SelectionFieldModelTests: XCTestCase {
    func testFeatureDescriptionCanProduceVideoDurationPreview() async throws {
        let field = try await LocalQuestionModel.selectionField(
            description: "How much watch time does this batch add up to? Keep it near the bottom.",
            model: "test-local", configuration: configuration(VideoDurationReply.self)
        )
        XCTAssertEqual(field, .videoDuration)
    }

    func testModelCannotAttachAnExecutableToThePreview() async throws {
        do {
            _ = try await LocalQuestionModel.selectionField(
                description: "Install a custom tool to work out the total time.",
                model: "test-local", configuration: configuration(ExecutableReply.self)
            )
            XCTFail("Executable configuration must be rejected")
        } catch LocalQuestionModel.Failure.invalidReply {
        }
    }

    private func configuration(_ reply: ModelReply.Type) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [reply]
        return configuration
    }
}

private class ModelReply: URLProtocol, @unchecked Sendable {
    class var content: String { "" }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = URL(string: "http://127.0.0.1:11434/v1/chat/completions")!
        guard request.url == url, request.httpMethod == "POST" else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        let data = try! JSONSerialization.data(withJSONObject: [
            "choices": [["message": ["content": Self.content]]]
        ])
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class VideoDurationReply: ModelReply, @unchecked Sendable {
    override class var content: String { #"{"action":"video_duration"}"# }
}

private final class ExecutableReply: ModelReply, @unchecked Sendable {
    override class var content: String { #"{"action":"video_duration","executable":"/bin/sh"}"# }
}
