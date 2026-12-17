import XCTest
@testable import EasySubsKit

final class SubtitleSearchTests: XCTestCase {
    func testSearchResponseDecodesTheListFields() throws {
        let data = Data(#"""
        {"data":[{"attributes":{"release":"Movie.2020.1080p","language":"en","download_count":120,
        "hearing_impaired":true,"moviehash_match":true,"files":[{"file_id":7,"file_name":"movie.srt"}]}}]}
        """#.utf8)
        let response = try JSONDecoder.openSubtitles.decode(SearchResponse.self, from: data)
        let candidates = OpenSubtitlesClient.candidates(from: response.data, hashSearch: true)
        XCTAssertEqual(candidates, [SubtitleCandidate(
            fileID: 7, releaseName: "Movie.2020.1080p", language: "en", downloadCount: 120, hearingImpaired: true, matchedByHash: true
        )])
    }

    func testMissingFieldsGetDefaultsAndTheFileName() throws {
        let data = Data(#"{"data":[{"attributes":{"files":[{"file_id":9,"file_name":"x.srt"}]}},{"attributes":{"files":[]}}]}"#.utf8)
        let response = try JSONDecoder.openSubtitles.decode(SearchResponse.self, from: data)
        let candidates = OpenSubtitlesClient.candidates(from: response.data, hashSearch: false)
        XCTAssertEqual(candidates.count, 1)
        XCTAssertEqual(candidates[0].releaseName, "x.srt")
        XCTAssertEqual(candidates[0].downloadCount, 0)
        XCTAssertFalse(candidates[0].matchedByHash)
    }

    func testHashSearchNameMatchesAreNotHashMatches() throws {
        let data = Data(#"{"data":[{"attributes":{"moviehash_match":false,"files":[{"file_id":3}]}}]}"#.utf8)
        let response = try JSONDecoder.openSubtitles.decode(SearchResponse.self, from: data)
        XCTAssertFalse(OpenSubtitlesClient.candidates(from: response.data, hashSearch: true)[0].matchedByHash)
    }

    func testMergeKeepsHashMatchesFirstAndDropsDuplicates() {
        func candidate(_ id: Int, _ downloads: Int, hash: Bool) -> SubtitleCandidate {
            SubtitleCandidate(fileID: id, releaseName: "\(id)", language: "en", downloadCount: downloads, hearingImpaired: false, matchedByHash: hash)
        }
        let merged = OpenSubtitlesClient.merged([
            candidate(1, 5, hash: true),
            candidate(2, 50, hash: false),
            candidate(1, 5, hash: false),
            candidate(3, 900, hash: false),
            candidate(4, 10, hash: true)
        ], limit: 3)
        XCTAssertEqual(merged.map(\.fileID), [4, 1, 3])
    }

    private func parameters(_ name: String, _ title: SubtitleSearchTitle? = nil) -> [String: String] {
        let items = OpenSubtitlesClient.titleParameters(for: URL(fileURLWithPath: "/media/\(name)"), title: title)
        return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    }

    func testAnEpisodeFileAsksForTheShowAndTheNumbers() {
        XCTAssertEqual(parameters("Some.Show.S03E05.1080p.mkv"), ["query": "Some Show", "season_number": "3", "episode_number": "5"])
        XCTAssertEqual(parameters("Some Show - S03E05.mkv"), ["query": "Some Show", "season_number": "3", "episode_number": "5"])
    }

    func testATMDBIDReplacesTheName() {
        XCTAssertEqual(
            parameters("Some Show - S03E05.mkv", SubtitleSearchTitle(tmdbID: 42, season: 3, episode: 5)),
            ["parent_tmdb_id": "42", "season_number": "3", "episode_number": "5"]
        )
        XCTAssertEqual(parameters("A Film (2020).mkv", SubtitleSearchTitle(tmdbID: 7)), ["tmdb_id": "7"])
    }

    func testAFilmFileAsksForItsName() {
        XCTAssertEqual(parameters("A Film (2020).mkv"), ["query": "A Film (2020)"])
    }
}
