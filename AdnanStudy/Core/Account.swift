import Foundation
import Observation
import CryptoKit

struct Session: Codable {
    var accessToken: String
    var refreshToken: String
    var expiresAt: Double
    var userId: String
    var email: String?
    var name: String?
}

struct AuthError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Talks to the same Firebase project as the website, over plain HTTPS.
@MainActor
@Observable
final class Account {
    /// Google sends the user back to the app on this scheme (the reversed iOS client ID).
    static let callbackScheme = Remote.googleRedirectScheme

    private(set) var session: Session?
    @ObservationIgnored private var appleNonce: String?
    @ObservationIgnored private var pkceVerifier: String?

    init() {
        if let d = Keychain.load("fb-session"), let s = try? JSONDecoder().decode(Session.self, from: d) {
            session = s
        }
        Keychain.delete("session")
    }

    var displayName: String {
        guard let s = session else { return "" }
        if let e = s.email, !e.isEmpty, !e.hasSuffix("privaterelay.appleid.com") { return e }
        return "Apple ID"
    }

    private func store(_ s: Session?) {
        session = s
        if let s, let d = try? JSONEncoder().encode(s) { Keychain.save(d, for: "fb-session") }
        else { Keychain.delete("fb-session") }
    }

    // MARK: requests

    private func send(_ url: URL, method: String = "GET", json: Any? = nil, form: [String: String]? = nil, bearer: String? = nil) async throws -> (Data, Int) {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 30
        if let bearer { req.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization") }
        if let json {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: json)
        } else if let form {
            req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            var c = URLComponents()
            c.queryItems = form.map { URLQueryItem(name: $0.key, value: $0.value) }
            req.httpBody = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B").data(using: .utf8)
        }
        let (d, r) = try await URLSession.shared.data(for: req)
        return (d, (r as? HTTPURLResponse)?.statusCode ?? 0)
    }

    private func identity(_ method: String) -> URL {
        URL(string: "https://identitytoolkit.googleapis.com/v1/accounts:\(method)?key=\(Remote.firebaseKey)")!
    }

    private static let friendly: [String: String] = [
        "EMAIL_EXISTS": "That email already has an account. Sign in instead.",
        "EMAIL_NOT_FOUND": "Wrong email or password.",
        "INVALID_PASSWORD": "Wrong email or password.",
        "INVALID_LOGIN_CREDENTIALS": "Wrong email or password.",
        "USER_DISABLED": "This account has been turned off.",
        "INVALID_EMAIL": "That email does not look right.",
        "TOO_MANY_ATTEMPTS_TRY_LATER": "Too many tries. Wait a minute and try again.",
        "WEAK_PASSWORD": "Use at least 6 characters.",
        "CREDENTIAL_TOO_OLD_LOGIN_AGAIN": "Sign out, sign back in, then try again.",
    ]

    private func message(from data: Data) -> String {
        if let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let e = o["error"] as? [String: Any], let m = e["message"] as? String {
                let code = m.components(separatedBy: " ").first ?? m
                return Account.friendly[code] ?? "Something went wrong. Try again."
            }
            if let m = o["error_description"] as? String { return m }
        }
        return "Something went wrong. Try again."
    }

    /// Reads a Firebase sign-in response into a session.
    private func sessionFrom(_ data: Data) throws -> Session {
        guard let o = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = o["idToken"] as? String,
              let refresh = o["refreshToken"] as? String,
              let uid = o["localId"] as? String
        else { throw AuthError(message: "Sign in didn't finish. Try again.") }
        let expiresIn = Double(o["expiresIn"] as? String ?? "") ?? 3600
        return Session(accessToken: id, refreshToken: refresh,
                       expiresAt: Date().timeIntervalSince1970 + expiresIn,
                       userId: uid, email: o["email"] as? String,
                       name: (o["displayName"] as? String) ?? (o["fullName"] as? String))
    }

    private func accountsCall(_ method: String, _ body: [String: Any]) async throws -> Session {
        let (d, code) = try await send(identity(method), method: "POST", json: body)
        guard code == 200 else { throw AuthError(message: message(from: d)) }
        return try sessionFrom(d)
    }

    /// Refreshes the ID token a minute before it expires.
    func validToken() async throws -> String? {
        guard var s = session else { return nil }
        if s.expiresAt - 60 > Date().timeIntervalSince1970 { return s.accessToken }
        let url = URL(string: "https://securetoken.googleapis.com/v1/token?key=\(Remote.firebaseKey)")!
        let (d, code) = try await send(url, method: "POST", form: ["grant_type": "refresh_token", "refresh_token": s.refreshToken])
        guard code == 200, let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let id = o["id_token"] as? String else {
            if code == 400 { store(nil) }
            return nil
        }
        s.accessToken = id
        if let r = o["refresh_token"] as? String { s.refreshToken = r }
        s.expiresAt = Date().timeIntervalSince1970 + (Double(o["expires_in"] as? String ?? "") ?? 3600)
        store(s)
        return id
    }

    // MARK: sign in

    func signIn(email: String, password: String) async throws {
        store(try await accountsCall("signInWithPassword", ["email": email, "password": password, "returnSecureToken": true]))
    }

    func signUp(email: String, password: String) async throws {
        store(try await accountsCall("signUp", ["email": email, "password": password, "returnSecureToken": true]))
    }

    private func idp(_ postBody: String) async throws -> Session {
        try await accountsCall("signInWithIdp", [
            "postBody": postBody,
            "requestUri": "http://localhost",
            "returnSecureToken": true,
            "returnIdpCredential": true,
        ])
    }

    private static func randomString(_ n: Int) -> String {
        let chars = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz-._~")
        return String((0..<n).map { _ in chars[Int.random(in: 0..<chars.count)] })
    }

    private static func form(_ p: [String: String]) -> String {
        var c = URLComponents()
        c.queryItems = p.map { URLQueryItem(name: $0.key, value: $0.value) }
        return (c.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B")
    }

    /// Returns the hashed nonce to hand to Apple. The raw one goes to Firebase afterwards.
    func newAppleNonce() -> String {
        let raw = Account.randomString(32)
        appleNonce = raw
        return SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func signInWithApple(idToken: String) async throws {
        var p = ["id_token": idToken, "providerId": "apple.com"]
        if let n = appleNonce { p["nonce"] = n }
        store(try await idp(Account.form(p)))
    }

    /// URL that starts Google sign in in a browser sheet.
    func oauthURL(provider: String) -> URL {
        let verifier = Account.randomString(64)
        pkceVerifier = verifier
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        var c = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        c.queryItems = [
            URLQueryItem(name: "client_id", value: Remote.googleClientID),
            URLQueryItem(name: "redirect_uri", value: Remote.googleRedirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: "openid email profile"),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "prompt", value: "select_account"),
        ]
        return c.url!
    }

    /// Swaps the code Google returns for an ID token, then signs in to Firebase with it.
    func finishOAuth(callback: URL) async throws {
        let q = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        if let err = q.first(where: { $0.name == "error" })?.value {
            throw AuthError(message: err == "access_denied" ? "Sign in was cancelled." : "Sign in didn't finish. Try again.")
        }
        guard let code = q.first(where: { $0.name == "code" })?.value, let verifier = pkceVerifier else {
            throw AuthError(message: "Sign in didn't finish. Try again.")
        }
        let (d, status) = try await send(URL(string: "https://oauth2.googleapis.com/token")!, method: "POST", form: [
            "code": code,
            "client_id": Remote.googleClientID,
            "redirect_uri": Remote.googleRedirectURI,
            "grant_type": "authorization_code",
            "code_verifier": verifier,
        ])
        guard status == 200, let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let idToken = o["id_token"] as? String else {
            throw AuthError(message: "Sign in didn't finish. Try again.")
        }
        pkceVerifier = nil
        store(try await idp(Account.form(["id_token": idToken, "providerId": "google.com"])))
    }

    func signOut() async {
        store(nil)
    }

    /// Deletes the saved study data, then the account itself.
    func deleteAccount() async throws {
        guard let s = session, let token = try await validToken() else {
            throw AuthError(message: "Sign in again, then try deleting.")
        }
        _ = try? await send(docURL(s.userId), method: "DELETE", bearer: token)
        let (d, code) = try await send(identity("delete"), method: "POST", json: ["idToken": token])
        guard code == 200 else { throw AuthError(message: message(from: d)) }
        store(nil)
    }

    // MARK: study data (Firestore document users/{uid})

    private func docURL(_ uid: String, mask: [String] = []) -> URL {
        var c = URLComponents(string: "https://firestore.googleapis.com/v1/projects/\(Remote.firebaseProject)/databases/(default)/documents/users/\(uid)")!
        if !mask.isEmpty { c.queryItems = mask.map { URLQueryItem(name: "updateMask.fieldPaths", value: $0) } }
        return c.url!
    }

    @ObservationIgnored private var docExists = false

    func fetchUserData() async -> UserData? {
        guard let s = session, let token = try? await validToken() else { return nil }
        guard let res = try? await send(docURL(s.userId), bearer: token) else { return nil }
        let (d, code) = res
        if code == 404 { docExists = false; return UserData() }
        guard code == 200,
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let fields = o["fields"] as? [String: Any] else { return nil }
        docExists = true
        guard let dv = fields["data"] as? [String: Any],
              let obj = Firestore.decode(dv),
              let raw = try? JSONSerialization.data(withJSONObject: obj) else { return UserData() }
        return (try? JSONDecoder().decode(UserData.self, from: raw)) ?? UserData()
    }

    func saveUserData(_ u: UserData) async {
        guard let s = session, let token = try? await validToken(),
              let enc = try? JSONEncoder().encode(u),
              let obj = try? JSONSerialization.jsonObject(with: enc) else { return }
        let now = ISO8601DateFormatter().string(from: Date())
        var fields: [String: Any] = [
            "data": Firestore.encode(obj),
            "updated_at": ["timestampValue": now],
            "email": s.email.map { ["stringValue": $0] } ?? ["nullValue": NSNull()],
        ]
        var mask = ["data", "updated_at", "email"]
        if let n = s.name { fields["name"] = ["stringValue": n]; mask.append("name") }
        if !docExists { fields["created_at"] = ["timestampValue": now]; mask.append("created_at") }
        if let res = try? await send(docURL(s.userId, mask: mask), method: "PATCH", json: ["fields": fields], bearer: token),
           res.1 == 200 { docExists = true }
    }
}

/// Converts plain JSON to Firestore's typed values and back.
enum Firestore {
    static func encode(_ v: Any) -> [String: Any] {
        switch v {
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return ["booleanValue": n.boolValue] }
            return number(n)
        case let s as String: return ["stringValue": s]
        case let a as [Any]: return ["arrayValue": ["values": a.map(encode)]]
        case let m as [String: Any]: return ["mapValue": ["fields": m.mapValues(encode)]]
        default: return ["nullValue": NSNull()]
        }
    }

    private static func number(_ n: NSNumber) -> [String: Any] {
        let d = n.doubleValue
        if d == d.rounded(), abs(d) < 9e15 { return ["integerValue": String(Int64(d))] }
        return ["doubleValue": d]
    }

    static func decode(_ v: [String: Any]) -> Any? {
        if let s = v["stringValue"] as? String { return s }
        if let s = v["integerValue"] as? String { return Int64(s) ?? 0 }
        if let n = v["integerValue"] as? NSNumber { return n }
        if let d = v["doubleValue"] as? Double { return d }
        if let b = v["booleanValue"] as? Bool { return b }
        if let t = v["timestampValue"] as? String { return t }
        if v["nullValue"] != nil { return NSNull() }
        if let a = v["arrayValue"] as? [String: Any] {
            return ((a["values"] as? [[String: Any]]) ?? []).compactMap(decode)
        }
        if let m = v["mapValue"] as? [String: Any] {
            var o: [String: Any] = [:]
            for (k, x) in (m["fields"] as? [String: [String: Any]]) ?? [:] { o[k] = decode(x) ?? NSNull() }
            return o
        }
        return nil
    }
}
