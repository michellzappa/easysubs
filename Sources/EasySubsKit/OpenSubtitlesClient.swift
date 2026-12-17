import Foundation

public enum OpenSubtitlesError: LocalizedError, Sendable {
    case invalidResponse
    case decoding(stage: String, detail: String)
    case api(status: Int, message: String)
    case noMatch
    case invalidDownload

    public var errorDescription: String? {
        switch self {
        case .invalidResponse:
            "OpenSubtitles returned an unreadable response."
        case let .decoding(stage, detail):
            "OpenSubtitles returned an unreadable \(stage) response (\(detail))."
        case let .api(status, message):
            status == 401 ? "OpenSubtitles rejected the username or password." : message
        case .noMatch:
            "No subtitle was found in the selected language."
        case .invalidDownload:
            "OpenSubtitles did not provide a valid download."
        }
    }
}

public actor OpenSubtitlesClient {
    public init(userAgent: String = "EasySubs v1.0") {
        self.userAgent = userAgent
    }

    private let defaultBaseURL = URL(string: "https://api.opensubtitles.com/api/v1")!
    private let userAgent: String
    private var sessionToken: String?
    private var sessionBaseURL: URL?
    private var authenticatedCredentials: OpenSubtitlesCredentials?

    public func findBestSubtitle(
        for videoURL: URL,
        language: String,
        credentials: OpenSubtitlesCredentials,
        title: SubtitleSearchTitle? = nil,
        onHashComplete: @Sendable () async -> Void
    ) async throws -> SubtitleMatch {
        let auth = try await authenticate(credentials)

        if let hash = try? OpenSubtitlesHash.calculate(for: videoURL) {
            await onHashComplete()
            let hashResults = try await search(
                parameters: [
                    URLQueryItem(name: "languages", value: language),
                    URLQueryItem(name: "moviehash", value: hash.hash),
                    URLQueryItem(name: "moviebytesize", value: String(hash.byteSize)),
                    URLQueryItem(name: "order_by", value: "download_count"),
                    URLQueryItem(name: "order_direction", value: "desc")
                ],
                auth: auth,
                apiKey: credentials.apiKey
            )
            if let result = bestMatch(in: hashResults, matchedByHash: true) { return result }
        } else {
            await onHashComplete()
        }

        let nameResults = try await nameSearch(for: videoURL, language: language, title: title, auth: auth, apiKey: credentials.apiKey)
        guard let result = bestMatch(in: nameResults, matchedByHash: false) else {
            throw OpenSubtitlesError.noMatch
        }
        return result
    }

    /// Every subtitle in `language` for a video, to choose from: hash matches
    /// first, then name matches, each by download count. One entry per file ID,
    /// at most `limit`. An empty list means no result.
    public func searchSubtitles(
        for videoURL: URL,
        language: String,
        credentials: OpenSubtitlesCredentials,
        title: SubtitleSearchTitle? = nil,
        limit: Int = 30
    ) async throws -> [SubtitleCandidate] {
        let auth = try await authenticate(credentials)
        var candidates: [SubtitleCandidate] = []
        if let hash = try? OpenSubtitlesHash.calculate(for: videoURL) {
            let hashResults = try await search(
                parameters: [
                    URLQueryItem(name: "languages", value: language),
                    URLQueryItem(name: "moviehash", value: hash.hash),
                    URLQueryItem(name: "moviebytesize", value: String(hash.byteSize)),
                    URLQueryItem(name: "order_by", value: "download_count"),
                    URLQueryItem(name: "order_direction", value: "desc")
                ],
                auth: auth,
                apiKey: credentials.apiKey
            )
            candidates += Self.candidates(from: hashResults, hashSearch: true)
        }
        let nameResults = try await nameSearch(for: videoURL, language: language, title: title, auth: auth, apiKey: credentials.apiKey)
        candidates += Self.candidates(from: nameResults, hashSearch: false)
        return Self.merged(candidates, limit: limit)
    }

    /// The search without the file hash. A title the database does not know by ID falls back to the file name.
    private func nameSearch(
        for videoURL: URL, language: String, title: SubtitleSearchTitle?, auth: Authentication, apiKey: String
    ) async throws -> [SubtitleResult] {
        func run(_ title: SubtitleSearchTitle?) async throws -> [SubtitleResult] {
            try await search(
                parameters: [URLQueryItem(name: "languages", value: language)]
                    + Self.titleParameters(for: videoURL, title: title)
                    + [
                        URLQueryItem(name: "order_by", value: "download_count"),
                        URLQueryItem(name: "order_direction", value: "desc")
                    ],
                auth: auth,
                apiKey: apiKey
            )
        }
        let results = try await run(title)
        guard results.isEmpty, title?.tmdbID != nil else { return results }
        return try await run(SubtitleSearchTitle(season: title?.season, episode: title?.episode))
    }

    /// Which title and episode to ask for. The results come back by popularity, so a query that
    /// does not fix the title gives the popular subtitles of other shows with the same numbers.
    /// A TMDB ID fixes it. Without one, the show name and the numbers come from the file name.
    static func titleParameters(for videoURL: URL, title: SubtitleSearchTitle?) -> [URLQueryItem] {
        let filename = videoURL.deletingPathExtension().lastPathComponent
        var season = title?.season
        var episode = title?.episode
        var show = filename
        if let match = filename.wholeMatch(of: /(?i)(.*?)(?:[ ._\-]+|^)s(\d{1,2})[ ._]?e(\d{1,3}).*/) {
            show = String(match.1)
                .replacingOccurrences(of: ".", with: " ")
                .replacingOccurrences(of: "_", with: " ")
                .trimmingCharacters(in: CharacterSet(charactersIn: " -"))
            season = season ?? Int(match.2)
            episode = episode ?? Int(match.3)
        }
        var numbers: [URLQueryItem] = []
        if let season, let episode {
            numbers = [
                URLQueryItem(name: "season_number", value: String(season)),
                URLQueryItem(name: "episode_number", value: String(episode))
            ]
        }
        if let tmdbID = title?.tmdbID {
            let key = numbers.isEmpty ? "tmdb_id" : "parent_tmdb_id"
            return [URLQueryItem(name: key, value: String(tmdbID))] + numbers
        }
        if show.isEmpty { show = filename }
        return [URLQueryItem(name: "query", value: show)] + numbers
    }

    /// Hash matches before name matches, then by download count. The first
    /// entry of a file ID wins.
    static func merged(_ candidates: [SubtitleCandidate], limit: Int) -> [SubtitleCandidate] {
        var seen = Set<Int>()
        let unique = candidates.filter { seen.insert($0.fileID).inserted }
        let ordered = unique.enumerated().sorted { lhs, rhs in
            if lhs.element.matchedByHash != rhs.element.matchedByHash { return lhs.element.matchedByHash }
            if lhs.element.downloadCount != rhs.element.downloadCount { return lhs.element.downloadCount > rhs.element.downloadCount }
            return lhs.offset < rhs.offset
        }.map(\.element)
        return Array(ordered.prefix(max(0, limit)))
    }

    static func candidates(from results: [SubtitleResult], hashSearch: Bool) -> [SubtitleCandidate] {
        results.compactMap { result in
            let attributes = result.attributes
            guard let file = attributes.files.first else { return nil }
            let name = [attributes.release, file.fileName]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty } ?? "Subtitle \(file.fileID)"
            return SubtitleCandidate(
                fileID: file.fileID,
                releaseName: name,
                language: attributes.language ?? "",
                downloadCount: attributes.downloadCount ?? 0,
                hearingImpaired: attributes.hearingImpaired ?? false,
                // A hash search can return name matches too. The API flags the real ones.
                matchedByHash: hashSearch && (attributes.moviehashMatch ?? true)
            )
        }
    }

    public func download(
        match: SubtitleMatch,
        credentials: OpenSubtitlesCredentials
    ) async throws -> Data {
        try await download(fileID: match.fileID, credentials: credentials)
    }

    /// Downloads one subtitle file as SRT. `fileID` comes from a search result.
    public func download(
        fileID: Int,
        credentials: OpenSubtitlesCredentials
    ) async throws -> Data {
        let auth = try await authenticate(credentials)
        let endpoint = auth.baseURL.appending(path: "download")
        var linkRequest = request(url: endpoint, apiKey: credentials.apiKey, token: auth.token)
        linkRequest.httpMethod = "POST"
        linkRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        linkRequest.httpBody = try JSONEncoder().encode(DownloadRequest(fileID: fileID, subFormat: "srt"))

        let (responseData, response) = try await URLSession.shared.data(for: linkRequest)
        try validate(response, data: responseData)
        let result = try decode(DownloadResponse.self, from: responseData, stage: "download")
        guard let url = URL(string: result.link) else { throw OpenSubtitlesError.invalidDownload }

        // The temporary URL can use a different OpenSubtitles host. Do not send
        // the account bearer token across hosts; the API key and user agent are enough.
        var downloadRequest = request(url: url, apiKey: credentials.apiKey)
        downloadRequest.setValue("text/plain, application/octet-stream", forHTTPHeaderField: "Accept")
        let (subtitleData, downloadResponse) = try await URLSession.shared.data(for: downloadRequest)
        try validate(downloadResponse, data: subtitleData)
        guard !subtitleData.isEmpty else { throw OpenSubtitlesError.invalidDownload }
        return subtitleData
    }

    /// One login with the credentials. It throws what a search would throw at its first step, so a
    /// settings page can test the API key, the username and the password without a search.
    public func verify(_ credentials: OpenSubtitlesCredentials) async throws {
        _ = try await authenticate(credentials)
    }

    private func authenticate(_ credentials: OpenSubtitlesCredentials) async throws -> Authentication {
        if authenticatedCredentials == credentials,
           let sessionToken,
           let sessionBaseURL {
            return Authentication(token: sessionToken, baseURL: sessionBaseURL)
        }

        var request = request(url: defaultBaseURL.appending(path: "login"), apiKey: credentials.apiKey)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(LoginRequest(username: credentials.username, password: credentials.password))
        let (data, response) = try await URLSession.shared.data(for: request)
        try validate(response, data: data)
        let login = try decode(LoginResponse.self, from: data, stage: "login")

        let baseURL = normalizedBaseURL(login.baseURL)
        sessionToken = login.token
        sessionBaseURL = baseURL
        authenticatedCredentials = credentials
        return Authentication(token: login.token, baseURL: baseURL)
    }

    private func search(parameters: [URLQueryItem], auth: Authentication, apiKey: String) async throws -> [SubtitleResult] {
        var components = URLComponents(url: auth.baseURL.appending(path: "subtitles"), resolvingAgainstBaseURL: false)!
        components.queryItems = parameters
        guard let url = components.url else { throw OpenSubtitlesError.invalidResponse }
        let (data, response) = try await URLSession.shared.data(for: request(url: url, apiKey: apiKey, token: auth.token))
        try validate(response, data: data)
        return try decode(SearchResponse.self, from: data, stage: "search").data
    }

    private func bestMatch(in results: [SubtitleResult], matchedByHash: Bool) -> SubtitleMatch? {
        for result in results {
            guard let file = result.attributes.files.first else { continue }
            return SubtitleMatch(
                fileID: file.fileID,
                releaseName: result.attributes.release ?? file.fileName,
                matchedByHash: matchedByHash
            )
        }
        return nil
    }

    private func request(url: URL, apiKey: String, token: String? = nil) -> URLRequest {
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.setValue(apiKey, forHTTPHeaderField: "Api-Key")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        return request
    }

    private func validate(_ response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else { throw OpenSubtitlesError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            let decoded = try? JSONDecoder.openSubtitles.decode(APIErrorResponse.self, from: data)
            let fallback = HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
            throw OpenSubtitlesError.api(status: http.statusCode, message: decoded?.message ?? fallback)
        }
    }

    private func decode<Value: Decodable>(
        _ type: Value.Type,
        from data: Data,
        stage: String
    ) throws -> Value {
        do {
            return try JSONDecoder.openSubtitles.decode(type, from: data)
        } catch let error as DecodingError {
            throw OpenSubtitlesError.decoding(stage: stage, detail: Self.describe(error))
        }
    }

    private static func describe(_ error: DecodingError) -> String {
        switch error {
        case let .keyNotFound(key, _):
            "missing ‘\(key.stringValue)’"
        case let .valueNotFound(_, context),
             let .typeMismatch(_, context),
             let .dataCorrupted(context):
            context.debugDescription
        @unknown default:
            "unexpected JSON format"
        }
    }

    private func normalizedBaseURL(_ value: String) -> URL {
        var text = value
        if !text.contains("://") { text = "https://" + text }
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !text.hasSuffix("/api/v1") { text += "/api/v1" }
        return URL(string: text) ?? defaultBaseURL
    }
}

private struct Authentication {
    let token: String
    let baseURL: URL
}

private struct LoginRequest: Encodable {
    let username: String
    let password: String
}

struct LoginResponse: Decodable {
    let token: String
    let baseURL: String

    enum CodingKeys: String, CodingKey {
        case token
        case baseURL = "base_url"
    }
}

struct SearchResponse: Decodable {
    let data: [SubtitleResult]
}

struct SubtitleResult: Decodable {
    let attributes: SubtitleAttributes
}

struct SubtitleAttributes: Decodable {
    let release: String?
    let language: String?
    let downloadCount: Int?
    let hearingImpaired: Bool?
    let moviehashMatch: Bool?
    let files: [SubtitleFile]

    enum CodingKeys: String, CodingKey {
        case release, language, files
        case downloadCount = "download_count"
        case hearingImpaired = "hearing_impaired"
        case moviehashMatch = "moviehash_match"
    }
}

struct SubtitleFile: Decodable {
    let fileID: Int
    let fileName: String?

    enum CodingKeys: String, CodingKey {
        case fileID = "file_id"
        case fileName = "file_name"
    }
}

struct DownloadRequest: Encodable {
    let fileID: Int
    let subFormat: String

    enum CodingKeys: String, CodingKey {
        case fileID = "file_id"
        case subFormat = "sub_format"
    }
}

private struct DownloadResponse: Decodable {
    let link: String
}

private struct APIErrorResponse: Decodable {
    let message: String
}

extension JSONDecoder {
    static var openSubtitles: JSONDecoder {
        // Fields that need snake-case conversion use explicit CodingKeys above.
        // Combining those keys with .convertFromSnakeCase transforms `base_url`
        // and `file_id` before matching and makes valid API responses fail to decode.
        JSONDecoder()
    }
}
