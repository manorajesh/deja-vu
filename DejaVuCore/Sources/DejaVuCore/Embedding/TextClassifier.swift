import Foundation

/// What a clip's text actually is.
///
/// This distinction is the single highest-leverage decision in the embedding pipeline.
/// A clipboard history is full of UUIDs, commit hashes, API keys, base64 and bare paths.
/// Embedding those does not just waste compute: every such vector lands in the same tight
/// region of the space — they are all "meaningless string of hex" to a sentence model — and
/// that dense blob crowds out the real structure the graph exists to show. Structured
/// tokens are stored and searchable, but they get their graph edges from time and source
/// app instead.
///
/// Raw values are persisted in `clips.text_class`; never rename them.
public enum TextClass: String, Sendable, CaseIterable {
  case prose
  case code
  case url
  case filePath = "file_path"
  case uuid
  case hash          // git SHAs and other long hex digests
  case base64
  case number
  case shortToken = "short_token"
  case empty

  /// Whether a class carries enough meaning to be worth putting in the vector space.
  public var isEmbeddable: Bool {
    switch self {
    case .prose, .code, .url, .filePath: return true
    case .uuid, .hash, .base64, .number, .shortToken, .empty: return false
    }
  }
}

/// A classification, plus the text that should actually be embedded.
///
/// The two differ on purpose: for a URL the embeddable text is its readable path words,
/// not the query string; for code it is the identifiers and comments, not the punctuation.
public struct TextClassification: Sendable, Equatable {
  public let textClass: TextClass
  /// `nil` when nothing about this clip should reach the embedder.
  public let embeddableText: String?

  public var isEmbeddable: Bool { embeddableText != nil }
}

public enum TextClassifier {
  private static let uuidPattern = try! NSRegularExpression(
    pattern: "^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"
  )
  private static let hexPattern = try! NSRegularExpression(pattern: "^(0x)?[0-9a-fA-F]{7,}$")
  private static let numberPattern = try! NSRegularExpression(
    pattern: "^[+-]?[0-9][0-9_,]*(\\.[0-9]+)?([eE][+-]?[0-9]+)?%?$"
  )
  private static let base64Pattern = try! NSRegularExpression(pattern: "^[A-Za-z0-9+/=_-]{24,}$")

  /// Tokens that make a blob of text overwhelmingly likely to be source code.
  private static let codeMarkers: Set<String> = [
    "func", "function", "const", "let", "var", "class", "struct", "enum", "def", "return",
    "import", "package", "public", "private", "static", "void", "int", "string", "if",
    "else", "for", "while", "switch", "case", "async", "await", "throw", "catch", "impl",
    "fn", "pub", "use", "namespace", "template", "interface", "extends", "implements"
  ]

  public static func classify(_ raw: String) -> TextClassification {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      return TextClassification(textClass: .empty, embeddableText: nil)
    }

    let isSingleToken = !trimmed.contains(where: { $0 == " " || $0 == "\n" || $0 == "\t" })

    if isSingleToken {
      if matches(uuidPattern, trimmed) {
        return TextClassification(textClass: .uuid, embeddableText: nil)
      }
      if matches(numberPattern, trimmed) {
        return TextClassification(textClass: .number, embeddableText: nil)
      }
      if matches(hexPattern, trimmed) {
        return TextClassification(textClass: .hash, embeddableText: nil)
      }
      if let url = URL(string: trimmed), let scheme = url.scheme,
         ["http", "https", "ftp", "ssh", "git"].contains(scheme.lowercased()) {
        return classifyURL(url, original: trimmed)
      }
      if looksLikeFilePath(trimmed) {
        return classifyFilePath(trimmed)
      }
      // Checked after the structured forms so that a UUID or a hash is not mistaken for
      // an opaque token that happens to be long.
      if matches(base64Pattern, trimmed) {
        return TextClassification(textClass: .base64, embeddableText: nil)
      }
      if trimmed.count < 4 {
        return TextClassification(textClass: .shortToken, embeddableText: nil)
      }
    }

    if looksLikeCode(trimmed) {
      let extracted = codeText(from: trimmed)
      return TextClassification(
        textClass: .code,
        embeddableText: extracted.isEmpty ? nil : extracted
      )
    }

    let words = trimmed.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
    let wordlike = words.filter { $0.count >= 2 && $0.contains(where: \.isLetter) }
    guard wordlike.count >= 2 else {
      return TextClassification(textClass: .shortToken, embeddableText: nil)
    }
    return TextClassification(textClass: .prose, embeddableText: trimmed)
  }

  private static func classifyURL(_ url: URL, original: String) -> TextClassification {
    // Only the readable parts. Query strings are mostly opaque identifiers, and embedding
    // them puts every link from one site on top of every other.
    var pieces: [String] = []
    if let host = url.host {
      pieces += host.split(whereSeparator: { $0 == "." || $0 == "-" }).map(String.init)
    }
    pieces += url.path
      .split(whereSeparator: { $0 == "/" || $0 == "-" || $0 == "_" || $0 == "." })
      .map(String.init)

    let wordlike = pieces.filter { piece in
      piece.count >= 3 && piece.contains(where: \.isLetter) && !matches(hexPattern, piece)
    }
    // "www com 3f2a91" is not worth a vector.
    guard wordlike.count >= 2 else {
      return TextClassification(textClass: .url, embeddableText: nil)
    }
    return TextClassification(textClass: .url, embeddableText: wordlike.joined(separator: " "))
  }

  private static func classifyFilePath(_ path: String) -> TextClassification {
    let components = path
      .split(whereSeparator: { $0 == "/" || $0 == "\\" })
      .flatMap { $0.split(whereSeparator: { $0 == "-" || $0 == "_" || $0 == "." }) }
      .map(String.init)
      .filter { $0.count >= 3 && $0.contains(where: \.isLetter) }
    guard components.count >= 2 else {
      return TextClassification(textClass: .filePath, embeddableText: nil)
    }
    return TextClassification(textClass: .filePath, embeddableText: components.joined(separator: " "))
  }

  private static func looksLikeFilePath(_ text: String) -> Bool {
    guard text.contains("/") || text.contains("\\") else { return false }
    if text.hasPrefix("/") || text.hasPrefix("~/") || text.hasPrefix("./") || text.hasPrefix("../") {
      return true
    }
    return text.contains("/") && !text.contains(" ") && text.split(separator: "/").count >= 2
  }

  private static func looksLikeCode(_ text: String) -> Bool {
    let lowered = text.lowercased()
    let tokens = Set(lowered.split(whereSeparator: { !$0.isLetter }).map(String.init))
    let markerHits = tokens.intersection(codeMarkers).count
    guard markerHits > 0 else { return false }

    // Punctuation density separates code from prose that merely mentions "return" or "if".
    let punctuation = text.filter { "{}()[];=<>|&".contains($0) }.count
    let density = Double(punctuation) / Double(max(text.count, 1))
    return markerHits >= 2 || density > 0.03
  }

  /// Identifiers and comment words — the parts of code that carry meaning. Punctuation and
  /// keywords are dropped: every file has `func` and `return`, so they say nothing about
  /// what this particular snippet is.
  private static func codeText(from text: String) -> String {
    let identifiers = text
      .split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "_" })
      .map(String.init)
      .filter { $0.count >= 3 && $0.contains(where: \.isLetter) }
      .filter { !codeMarkers.contains($0.lowercased()) }
      .flatMap(splitIdentifier)
    return identifiers.joined(separator: " ")
  }

  /// `parseHTTPResponse` and `parse_http_response` should reach the embedder as the same
  /// words, since they mean the same thing.
  static func splitIdentifier(_ identifier: String) -> [String] {
    var words: [String] = []
    var current = ""
    let characters = Array(identifier)
    for (index, character) in characters.enumerated() {
      if character == "_" || character == "-" {
        if !current.isEmpty { words.append(current); current = "" }
        continue
      }
      let previous = index > 0 ? characters[index - 1] : nil
      let next = index + 1 < characters.count ? characters[index + 1] : nil

      // lower→UPPER: the ordinary camelCase boundary ("clipID" → "clip", "ID").
      let startsNewWord = character.isUppercase && (previous?.isLowercase == true || previous?.isNumber == true)
      // UPPER→UPPERlower: the end of an acronym ("HTTPResponse" → "HTTP", "Response").
      // Without this the acronym swallows the following word.
      let endsAcronym = character.isUppercase && previous?.isUppercase == true && next?.isLowercase == true

      if startsNewWord || endsAcronym, !current.isEmpty {
        words.append(current)
        current = ""
      }
      current.append(character)
    }
    if !current.isEmpty { words.append(current) }
    return words.map { $0.lowercased() }.filter { $0.count >= 2 }
  }

  private static func matches(_ regex: NSRegularExpression, _ text: String) -> Bool {
    let range = NSRange(text.startIndex..., in: text)
    return regex.firstMatch(in: text, options: [], range: range) != nil
  }
}
