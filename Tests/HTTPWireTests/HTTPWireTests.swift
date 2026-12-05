import HTTPWire
import Testing

// The types in HTTPWire are covered by HTTPCoreTests, which see them through HTTPCore.
@Suite struct HTTPWireTests {
    @Test func validatesAStatusAndHeadersWithoutAResponse() {
        var headers = HTTPFields()
        headers.append(.contentType, "text/html")
        #expect(HTTPFieldValidation.validationError(status: .ok, headers: headers) == nil)
        #expect(HTTPFieldValidation.validationError(status: HTTPStatus(code: 200, reasonPhrase: "a\r\nb"), headers: headers)
            == .invalidReasonPhrase)
        headers.append(name: "x-bad", value: "a\r\nb")
        #expect(HTTPFieldValidation.validationError(status: .ok, headers: headers) != nil)
    }
}
