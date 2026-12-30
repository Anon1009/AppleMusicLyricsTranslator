import XCTest
@testable import AppleMusicLyricsTranslator

private final class ModelStub: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(contentsOf: buffer.prefix(count))
            }
        }
        let body = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(body.contains("existing-original"))
        let reply: String
        if url.host == "empty.invalid" {
            reply = "[]"
        } else if body.contains("first-original") {
            reply = #"[{"i":1,"zh":"一"},{"i":1,"zh":"一"},{"i":0,"zh":"unexpected"}]"#
        } else {
            XCTAssertTrue(body.contains("second-original"))
            reply = #"[{"i":2,"zh":"二"}]"#
        }
        let payload = try! JSONSerialization.data(withJSONObject: ["choices": [["delta": ["content": reply]]]])
        let event = "data: " + String(decoding: payload, as: UTF8.self) + "\n\ndata: [DONE]\n\n"
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(event.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class TranslationTests: XCTestCase {
    private func runModel(_ address: String) async throws -> [LyricLine] {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ModelStub.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let input = [LyricLine(id: 0, time: 0, original: "existing-original", translation: "保留"),
                     LyricLine(id: 1, time: 1, original: "first-original"),
                     LyricLine(id: 2, time: 2, original: "second-original")]
        return try await LyricsTranslator.$session.withValue(session) {
            try await LyricsTranslator.translateLines(input, trackTitle: "Test", artist: "Artist", language: .english,
                preserveExisting: true, config: .init(preset: .openai, baseURL: address, model: "stub", apiKey: "dummy"),
                onProgress: { _ in }, onPartialUpdate: { _ in })
        }
    }

    func testRetryOnlyMissingIDs() async throws {
        let result = try await runModel("https://partial.invalid")
        XCTAssertEqual(result.map(\.translation), ["保留", "一", "二"])
    }

    func testEmptyResultCannotSucceed() async throws {
        do {
            _ = try await runModel("https://empty.invalid")
            XCTFail("Expected incomplete translation")
        } catch TranslationError.incomplete(let missing) {
            XCTAssertEqual(missing, 2)
        }
    }
}
