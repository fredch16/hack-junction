//
// ClaudeClient.swift
//
// Sends one camera frame to the Claude Messages API (vision) and returns the reply split
// into a few short lines for the glasses display plus the full text for the phone.
// Swift has no official Anthropic SDK, so this talks to the REST endpoint directly.
//

import Foundation
import UIKit

/// One completed analysis: the reply, plus the request metadata the session log records.
struct BreadboardAnalysis: Sendable, Equatable {
  /// 1...3 short lines for the 600x600 glasses display.
  let glassesLines: [String]
  /// The full reply, shown on the phone.
  let detail: String
  /// `model` from the response. Differs from the requested model when a fallback served it.
  let model: String
  let stopReason: String?
  /// Wall clock from the first send until the final body arrived, retry wait included.
  let latencyMs: Int
  let inputTokens: Int?
  let outputTokens: Int?
  /// The `request-id` response header; quote it when reporting a failure to Anthropic.
  let requestID: String?
  let httpStatus: Int
  /// Size of the JPEG that was sent.
  let imageBytes: Int
  let attempts: Int
}

enum ClaudeClientError: Error, LocalizedError, Sendable, Equatable {
  case missingAPIKey
  case http(status: Int, type: String?, message: String, requestID: String?, latencyMs: Int)
  case refusal(category: String?, latencyMs: Int)
  case emptyReply(stopReason: String?, latencyMs: Int)
  case transport(message: String, latencyMs: Int)
  case invalidResponse(message: String, latencyMs: Int)

  /// How long the request ran before failing; nil when nothing was sent.
  var latencyMs: Int? {
    switch self {
    case .missingAPIKey:
      return nil
    case .http(_, _, _, _, let latencyMs),
      .refusal(_, let latencyMs),
      .emptyReply(_, let latencyMs),
      .transport(_, let latencyMs),
      .invalidResponse(_, let latencyMs):
      return latencyMs
    }
  }

  var errorDescription: String? {
    switch self {
    case .missingAPIKey:
      return "Add your Anthropic API key to Secrets.swift."
    case .http(let status, _, let message, _, _):
      return "Claude API error \(status): \(message)"
    case .refusal(let category, _):
      if let category {
        return "Claude declined this request (\(category))."
      }
      return "Claude declined this request."
    case .emptyReply(let stopReason, _):
      return "Claude returned no text (stop reason: \(stopReason ?? "unknown"))."
    case .transport(let message, _):
      return "Network error: \(message)"
    case .invalidResponse(let message, _):
      return "Unexpected response from the Claude API: \(message)"
    }
  }
}

struct ClaudeClient: Sendable {
  /// Sent verbatim as the user text block, after the image.
  static let prompt = "Identify the electronic components and describe the breadboard state"
  static let model = "claude-opus-5-5"
  /// Thinking is always on for this model; effort is the only depth control. "low" answers
  /// faster but reads small parts (resistor bands, pin labels) less reliably.
  static let effort = "medium"
  /// Thinking tokens count against this, so it is far above the length of the visible reply.
  static let maxTokens = 16000

  private static let endpoint = URL(string: "https://api.anthropic.com/v1/messages")!
  private static let apiVersion = "2026-10-21"
  // Lets the API re-run a request the safety classifiers decline on Anthropic's recommended
  // fallback model, inside the same call. The header and `fallbacks: "default"` go together.
  private static let fallbackBeta = "server-side-fallback-2026-07-01"
  private static let requestTimeout: TimeInterval = 90
  private static let maxAttempts = 2
  private static let defaultRetryDelay: Double = 1.5
  private static let maxRetryDelay: Double = 5

  // The reply feeds two surfaces, so the format is fixed here and parsed by `parseReply`.
  private static let systemPrompt = """
    You are the vision assistant in a pair of smart glasses, helping someone who is building \
    a circuit on a breadboard. The image is a frame from the glasses' camera.

    Your reply is shown in two places, so write it in two parts:

    First, at most 3 lines of at most 24 characters each: the single most important finding. \
    Plain text only, with no markdown, bullets or numbering. These lines are rendered in \
    large type on the glasses' 600x600 display, where anything longer is cut off, so short \
    words matter more than complete sentences.

    Then a line containing only ---

    Then the full answer for the phone screen: the components you can identify (with values \
    where they are legible, such as resistor colour bands) and the state of the breadboard \
    (what is connected to what, the power rails, anything that looks miswired, loose or \
    missing). When something is too small or blurry to read, say so rather than guessing.
    """

  private let apiKey: String
  private let session: URLSession

  init(apiKey: String = Secrets.anthropicAPIKey, session: URLSession = .shared) {
    self.apiKey = apiKey
    self.session = session
  }

  // MARK: - Request

  /// Sends the frame and returns the parsed reply. Throws `ClaudeClientError` only.
  /// Retries once on 429 / 500 / 529 and on a timeout or dropped connection.
  func analyze(jpegData: Data) async throws -> BreadboardAnalysis {
    guard !apiKey.isEmpty else { throw ClaudeClientError.missingAPIKey }

    let clock = ContinuousClock()
    let start = clock.now
    let elapsedMs: @Sendable () -> Int = { Self.milliseconds(clock.now - start) }

    let request: URLRequest
    do {
      request = try makeRequest(jpegData: jpegData)
    } catch {
      throw ClaudeClientError.invalidResponse(
        message: "could not encode the request (\(error.localizedDescription))",
        latencyMs: elapsedMs())
    }

    var attempt = 1
    while true {
      switch await send(request, attempt: attempt, imageBytes: jpegData.count, elapsedMs: elapsedMs) {
      case .success(let analysis):
        return analysis
      case .failure(let error, let retryDelay):
        guard let retryDelay, attempt < Self.maxAttempts else { throw error }
        do {
          try await Task.sleep(for: .seconds(retryDelay))
        } catch {
          // Cancelled while waiting: report it rather than leaking a CancellationError.
          throw ClaudeClientError.transport(message: "cancelled", latencyMs: elapsedMs())
        }
        attempt += 1
      }
    }
  }

  private enum Outcome {
    case success(BreadboardAnalysis)
    /// `retryDelay` is nil when the failure is not worth retrying.
    case failure(ClaudeClientError, retryDelay: Double?)
  }

  private func makeRequest(jpegData: Data) throws -> URLRequest {
    let body: [String: Any] = [
      "model": Self.model,
      "max_tokens": Self.maxTokens,
      "output_config": ["effort": Self.effort],
      "fallbacks": "default",
      "system": Self.systemPrompt,
      "messages": [
        [
          "role": "user",
          // Image before the text, as the vision docs recommend.
          "content": [
            [
              "type": "image",
              "source": [
                "type": "base64",
                "media_type": "image/jpeg",
                "data": jpegData.base64EncodedString(),
              ],
            ],
            ["type": "text", "text": Self.prompt],
          ],
        ]
      ],
    ]

    var request = URLRequest(url: Self.endpoint)
    request.httpMethod = "POST"
    request.timeoutInterval = Self.requestTimeout
    request.setValue("application/json", forHTTPHeaderField: "content-type")
    request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
    request.setValue(Self.apiVersion, forHTTPHeaderField: "anthropic-version")
    request.setValue(Self.fallbackBeta, forHTTPHeaderField: "anthropic-beta")
    request.httpBody = try JSONSerialization.data(withJSONObject: body)
    return request
  }

  private func send(
    _ request: URLRequest,
    attempt: Int,
    imageBytes: Int,
    elapsedMs: @Sendable () -> Int
  ) async -> Outcome {
    let data: Data
    let response: URLResponse
    do {
      (data, response) = try await session.data(for: request)
    } catch let error as URLError {
      let retryable = error.code == .timedOut || error.code == .networkConnectionLost
      return .failure(
        .transport(message: error.localizedDescription, latencyMs: elapsedMs()),
        retryDelay: retryable ? Self.defaultRetryDelay : nil)
    } catch {
      return .failure(
        .transport(message: error.localizedDescription, latencyMs: elapsedMs()), retryDelay: nil)
    }

    let latencyMs = elapsedMs()
    guard let http = response as? HTTPURLResponse else {
      return .failure(
        .invalidResponse(message: "not an HTTP response", latencyMs: latencyMs), retryDelay: nil)
    }
    let requestID = http.value(forHTTPHeaderField: "request-id")

    guard http.statusCode == 200 else {
      let apiError = try? JSONDecoder().decode(APIErrorEnvelope.self, from: data).error
      let error = ClaudeClientError.http(
        status: http.statusCode,
        type: apiError?.type,
        message: apiError?.message ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode),
        requestID: requestID,
        latencyMs: latencyMs)
      let retryable = [429, 500, 529].contains(http.statusCode)
      return .failure(error, retryDelay: retryable ? Self.retryDelay(from: http) : nil)
    }

    let message: MessageResponse
    do {
      message = try JSONDecoder().decode(MessageResponse.self, from: data)
    } catch {
      return .failure(
        .invalidResponse(message: "could not decode the reply body", latencyMs: latencyMs),
        retryDelay: nil)
    }

    // A refusal is an HTTP 200 whose content may be empty: check it before reading content.
    if message.stopReason == "refusal" {
      return .failure(
        .refusal(category: message.stopDetails?.category, latencyMs: latencyMs), retryDelay: nil)
    }

    // Thinking and fallback blocks carry no reply text; only `text` blocks do.
    let text = (message.content ?? [])
      .filter { $0.type == "text" }
      .compactMap(\.text)
      .joined()
    let parsed = Self.parseReply(text)
    guard !parsed.glassesLines.isEmpty else {
      return .failure(
        .emptyReply(stopReason: message.stopReason, latencyMs: latencyMs), retryDelay: nil)
    }

    return .success(
      BreadboardAnalysis(
        glassesLines: parsed.glassesLines,
        detail: parsed.detail,
        model: message.model ?? Self.model,
        stopReason: message.stopReason,
        latencyMs: latencyMs,
        inputTokens: message.usage?.inputTokens,
        outputTokens: message.usage?.outputTokens,
        requestID: requestID,
        httpStatus: http.statusCode,
        imageBytes: imageBytes,
        attempts: attempt))
  }

  /// The server's `retry-after` (seconds), capped so a glasses tap never waits long.
  private static func retryDelay(from response: HTTPURLResponse) -> Double {
    guard let header = response.value(forHTTPHeaderField: "retry-after"),
      let seconds = Double(header.trimmingCharacters(in: .whitespaces)),
      seconds >= 0
    else {
      return defaultRetryDelay
    }
    return min(seconds, maxRetryDelay)
  }

  private static func milliseconds(_ duration: Duration) -> Int {
    let components = duration.components
    return Int(components.seconds) * 1000 + Int(components.attoseconds / 1_000_000_000_000_000)
  }

  // MARK: - Response shapes

  private struct MessageResponse: Decodable {
    struct Block: Decodable {
      let type: String
      let text: String?
    }

    struct Usage: Decodable {
      let inputTokens: Int?
      let outputTokens: Int?

      enum CodingKeys: String, CodingKey {
        case inputTokens = "input_tokens"
        case outputTokens = "output_tokens"
      }
    }

    struct StopDetails: Decodable {
      let category: String?
    }

    let content: [Block]?
    let stopReason: String?
    let stopDetails: StopDetails?
    let model: String?
    let usage: Usage?

    enum CodingKeys: String, CodingKey {
      case content
      case stopReason = "stop_reason"
      case stopDetails = "stop_details"
      case model
      case usage
    }
  }

  private struct APIErrorEnvelope: Decodable {
    struct APIError: Decodable {
      let type: String?
      let message: String?
    }

    let error: APIError?
  }

  // MARK: - Reply parsing

  /// The glasses lines are capped here as well as in the prompt: the display truncates
  /// silently, so an over-long line is better cut on our terms.
  private static let maxGlassesLines = 3
  private static let maxGlassesLineLength = 28

  /// Splits a reply at the first `---` line into the short glasses lines (before it) and the
  /// full answer (after it). Without a separator the first lines double as the glasses text
  /// and the whole reply is the detail. Returns no lines only for an empty reply.
  static func parseReply(_ text: String) -> (glassesLines: [String], detail: String) {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return ([], "") }

    let lines = trimmed
      .replacingOccurrences(of: "\r\n", with: "\n")
      .split(separator: "\n", omittingEmptySubsequences: false)
      .map(String.init)

    let head: [String]
    var detail: String
    if let separator = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) {
      head = Array(lines[..<separator])
      detail = lines[(separator + 1)...]
        .joined(separator: "\n")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    } else {
      head = lines
      detail = trimmed
    }

    var glassesLines = shortLines(from: head)
    if glassesLines.isEmpty {
      // The reply opened with the separator: summarize from the answer itself.
      glassesLines = shortLines(from: detail.components(separatedBy: "\n"))
    }
    if glassesLines.isEmpty {
      glassesLines = [capped(trimmed)]
    }
    if detail.isEmpty {
      // Nothing after the separator: the phone still needs something to show.
      detail = head.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
    if detail.isEmpty {
      detail = trimmed
    }
    return (glassesLines, detail)
  }

  private static func shortLines(from lines: [String]) -> [String] {
    Array(
      lines
        .map(cleanedGlassesLine)
        .filter { !$0.isEmpty }
        .prefix(maxGlassesLines))
  }

  /// Drops markdown the model was asked not to use (it would render literally on the
  /// glasses) and caps the length.
  private static func cleanedGlassesLine(_ line: String) -> String {
    var cleaned = line.trimmingCharacters(in: .whitespaces)
    while let first = cleaned.first {
      if first == "#" {
        cleaned = String(cleaned.dropFirst())
      } else if "-*•–>".contains(first), cleaned.dropFirst().first?.isWhitespace == true {
        // Only a marker followed by a space is a bullet; "-5V rail" keeps its sign.
        cleaned = String(cleaned.dropFirst())
      } else {
        break
      }
      cleaned = cleaned.trimmingCharacters(in: .whitespaces)
    }
    cleaned = cleaned
      .replacingOccurrences(of: "**", with: "")
      .replacingOccurrences(of: "`", with: "")
      .trimmingCharacters(in: .whitespaces)
    return cleaned.isEmpty ? "" : capped(cleaned)
  }

  private static func capped(_ line: String) -> String {
    guard line.count > maxGlassesLineLength else { return line }
    let kept = line.prefix(maxGlassesLineLength - 1).trimmingCharacters(in: .whitespaces)
    return kept + "…"
  }

  // MARK: - Image encoding

  /// JPEG-encodes a frame for upload, downscaling so the long edge is at most `maxLongEdge`
  /// pixels (the model gains nothing beyond ~2576 px and smaller uploads return sooner).
  /// Never upscales. Safe to call off the main actor.
  static func jpegData(for image: UIImage, maxLongEdge: CGFloat = 2000, quality: CGFloat = 0.8) -> Data? {
    // `size` is in points; the pixel dimensions are what the limit applies to.
    let pixelSize = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
    let longEdge = max(pixelSize.width, pixelSize.height)
    guard longEdge > 0 else { return nil }
    guard longEdge > maxLongEdge else {
      return image.jpegData(compressionQuality: quality)
    }

    let ratio = maxLongEdge / longEdge
    let targetSize = CGSize(
      width: (pixelSize.width * ratio).rounded(),
      height: (pixelSize.height * ratio).rounded())
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.opaque = true
    let resized = UIGraphicsImageRenderer(size: targetSize, format: format).image { _ in
      image.draw(in: CGRect(origin: .zero, size: targetSize))
    }
    return resized.jpegData(compressionQuality: quality)
  }
}
