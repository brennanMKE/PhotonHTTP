import Auth
import HTTPCore
import Testing
@testable import OpenIDConnect

/// #0287: sessions in signed cookies.
@Suite struct SessionTests {
    static let keys = CookieKeys([[UInt8](repeating: 1, count: 32)])!
    static let now: Int64 = 1_800_000_000
    static let session = Session(identity: Identity(issuer: "https://id.example", subject: "Zoë.1"), signedInAt: now, expiresAt: now + 100)

    static func value(_ session: Session = session, keys: CookieKeys = keys) throws -> String {
        let cookie = try #require(session.cookie(keys: keys))
        return String(cookie.split(separator: ";")[0].dropFirst(Session.cookieName.count + 1))
    }

    /// The session read from these `Cookie` fields.
    static func read(_ cookies: String..., keys: CookieKeys = keys, now: Int64 = now) -> Session? {
        Session(headers: requestHeaders(cookies.map { ("cookie", $0) }), keys: keys, now: now)
    }

    @Test func sessionSurvivesTheRoundTrip() throws {
        let cookie = try #require(Self.session.cookie(keys: Self.keys))
        #expect(cookie.hasPrefix("__Host-photon-session=") && cookie.hasSuffix("; Path=/; Max-Age=100; Secure; HttpOnly; SameSite=Lax"))
        let value = try Self.value()
        #expect(Self.read("__Host-photon-session=\(value)") == Self.session)
        #expect(Self.read("a=b; __Host-photon-session=\(value); c=d") == Self.session)
        #expect(Self.read("a=b", "__Host-photon-session=\(value)") == Self.session)   // HTTP/2 splits the field
        #expect(Session.randomID() != Session.randomID() && Session.randomID().count == 22)
    }

    @Test func changedOrForeignCookiesAreRefused() throws {
        let value = try Self.value(), name = Session.cookieName
        for index in value.indices {
            let other: Character = value[index] == "A" ? "B" : "A"
            let changed = value.replacingCharacters(at: index, with: other)
            #expect(Self.read("\(name)=\(changed)") == nil)
        }
        #expect(Self.read("\(name)=\(value)", now: Self.now + 100) == nil)                    // expired
        #expect(Self.read("\(name)=\(value); \(name)=\(value)") == nil)                       // twice
        #expect(Self.read("\(name)=\(value)", "\(name)=x") == nil)
        #expect(Self.read("photon-session=\(value)") == nil)                                  // without the prefix
        #expect(Self.read("\(name)=") == nil && Self.read(name) == nil && Self.read("\(name)=.") == nil)
        #expect(Self.read("\(name)=\(value)", keys: CookieKeys([[UInt8](repeating: 2, count: 32)])!) == nil)
        // Signed by us, but for an unfinished sign-in.
        let fields = ["id", "https://id.example", "admin", "\(Self.now)", "\(Self.now + 100)"]
        let foreign = try #require(SignedValue.seal(fields, for: .signIn, keys: Self.keys))
        #expect(Self.read("\(name)=\(foreign)") == nil)
        let short = try #require(SignedValue.seal(Array(fields.dropLast()), for: .session, keys: Self.keys))
        #expect(Self.read("\(name)=\(short)") == nil)
    }

    @Test func keysCanBeReplaced() throws {
        let old = [UInt8](repeating: 1, count: 32), new = [UInt8](repeating: 2, count: 32)
        let both = try #require(CookieKeys([new, old]))
        #expect(Self.read("__Host-photon-session=\(try Self.value())", keys: both) == Self.session)
        // New sessions are signed with the first key.
        let value = try Self.value(keys: both)
        #expect(Self.read("__Host-photon-session=\(value)", keys: CookieKeys([new])!) == Self.session)
        #expect(Self.read("__Host-photon-session=\(value)", keys: CookieKeys([old])!) == nil)
        #expect(CookieKeys([]) == nil && CookieKeys([new, [1, 2, 3]]) == nil)
    }

    @Test func tooLongForACookie() {
        let identity = Identity(issuer: "https://\(String(repeating: "x", count: 4000))", subject: "a")
        #expect(Session(identity: identity, signedInAt: 0, expiresAt: 1).cookie(keys: Self.keys) == nil)
    }
}

extension String {
    func replacingCharacters(at index: Index, with character: Character) -> String {
        String(self[..<index]) + String(character) + String(self[self.index(after: index)...])
    }
}

/// Request headers as a parser would store them.
func requestHeaders(_ fields: [(String, String)]) -> HTTPFieldsView {
    let storage = HTTPRequestStorage()
    appendFields(fields, to: storage)
    return storage.fieldsView
}

func appendFields(_ fields: [(String, String)], to storage: HTTPRequestStorage) {
    func append(_ text: String) -> ByteView {
        let start = storage.buffer.writerIndex
        storage.buffer.append(contentsOf: Array(text.utf8))
        return ByteView(offset: start, length: text.utf8.count)
    }
    for (name, value) in fields {
        let nameView = append(name), valueView = append(value)
        storage.appendField(nameView: nameView, hash: nameView.fnv1aLowercased(in: storage.buffer), valueView: valueView)
    }
}
