public import HTTPWire

extension HTTPFieldValidation {
    /// The first invalid field or reason phrase of `response`, or `nil`.
    @inlinable
    public static func validationError(_ response: HTTPResponse) -> HTTPFieldValidationError? {
        validationError(status: response.status, headers: response.headers)
    }
}
