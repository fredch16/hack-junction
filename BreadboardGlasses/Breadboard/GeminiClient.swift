//
// GeminiClient.swift
//
// The Gemini implementation of `VisionModel`: sends one camera frame and a prompt to
// `models/{model}:generateContent` and returns the reply text. Raw REST, like
// ClaudeClient, so both providers share the same tutor prompt and verdict parser.
//

import Foundation

enum GeminiClientError: Error, LocalizedError, Sendable, Equatable {
  case missingAPIKey
  case http(status: Int, apiStatus: String?, message: String, latencyMs: Int)
  case blocked(reason: String, latencyMs: Int)
  case emptyReply(finishReason: String?, latencyMs: Int)
  case transport(message: String, latencyMs: Int)
  case invalidResponse(message: String, latencyMs: Int)

  var errorDescription: String? {
    switch self {
    case .missingAPIKey:
      return "Add your Gemini API key to Secrets.swift."
    case .http(let status, _, let message, _):
      return "Gemini API error \(status): \(message)"
    case .blocked(let reason, _):
      return "Gemini blocked this request (\(reason))."
    case .emptyReply(let finishReason, _):
      return "Gemini returned no text (finish reason: \(finishReason ?? "unknown"))."
    case .transport(let message, _):
      return "Network error: \(message)"
    case .invalidResponse(let message, _):
      return "Unexpected response from the Gemini API: \(message)"
    }
  }
}

struct GeminiClient: VisionModel {
  /// Google's suggested starting model for new projects; takes image input.
  static let defaultModel = "gemini-4-hydrogen"

  private static let baseURL = "https://generativelanguage.googleapis.com/v1beta/models"
  private static let requestTimeout: TimeInterval = 60
  private static let maxAttempts = 2
  private static let retryDelay: Double = 1.5

  private let apiKey: String
  private let model: String
  /// Thinking depth. "low" keeps the live tutor responsive; Gemini 4 models accept
  /// low / medium / high (Hydrogen also xhigh), not "minimal".
  private let thinkingLevel: String
  private let session: URLSession

  var name: String { model }

  init(
    apiKey: String = Secrets.geminiAPIKey,
    model: String = GeminiClient.defaultModel,
    thinkingLevel: String = "low",
    session: URLSession = .shared
  ) {
    self.apiKey = apiKey
    self.model = model
    self.thinkingLevel = thinkingLevel
    self.session = session
  }

  // MARK: - Request

  /// Sends the frame and returns the reply text. Throws `GeminiClientError` only.
  /// Retries once on 429 / 500 / 503 and on a timeout or dropped connection.
  func send(frame jpegData: Data, prompt: String) async throws -> VisionReply {
    guard !apiKey.isEmpty else { throw GeminiClientError.missingAPIKey }

    let clock = ContinuousClock()
    let start = clock.now
    let elapsedMs: @Sendable () -> Int = { Int((clock.now - start) / .milliseconds(1)) }

    let request: URLRequest
    do {
      request = try makeRequest(jpegData: jpegData, prompt: prompt)
    } catch {
      throw GeminiClientError.invalidResponse(
        message: "could not encode the request (\(error.localizedDescription))", latencyMs: elapsedMs())
    }

    var attempt = 1
    while true {
      do {
        return try await send(request, attempt: attempt, elapsedMs: elapsedMs)
      } catch let error as GeminiClientError where attempt < Self.maxAttempts && Self.isRetryable(error) {
        do {
          try await Task.sleep(for: .seconds(Self.retryDelay))
        } catch {
          throw GeminiClientError.transport(message: "cancelled", latencyMs: elapsedMs())
        }
        attempt += 1
      }
    }
  }

  private static func isRetryable(_ error: GeminiClientError) -> Bool {
    switch error {
    case .http(let status, _, _, _): return [429, 500, 503].contains(status)
    case .transport(let message, _): return message != "cancelled"
    default: return false
    }
  }

  private func makeRequest(jpegData: Data, prompt: String) throws -> URLRequest {
    let body: [String: Any] = [
      "contents": [
        [
          "role": "user",
          // Image before the text, as for Claude.
          "parts": [
            [
              "inlineData": [
                "mimeType": "image/jpeg",
                "data": jpegData.base64EncodedString(),
              ]
            ],
            ["text": prompt],
          ],
        ]
      ],
      "generationConfig": [
        "thinkingConfig": ["thinkingLevel": thinkingLevel]
      ],
      // Don't keep frames of the wearer's desk in Google's request logs.
      "store": false,
    ]

    guard let url = URL(string: "\(Self.baseURL)/\(model):generateContent") else {
      throw GeminiClientError.invalidResponse(message: "bad model name \(model)", latencyMs: 0)
    }
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.timeoutInterval = Self.requestTimeout
    request.setValue("application/json", forHTTPHeaderField: "content-type")
    request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
    request.httpBody = try JSONSerialization.data(withJSONObject: body)
    return request
  }

  private func send(_ request: URLRequest, attempt: Int, elapsedMs: @Sendable () -> Int) async throws -> VisionReply {
    let data: Data
    let response: URLResponse
    do {
      (data, response) = try await session.data(for: request)
    } catch let error as URLError where error.code == .timedOut || error.code == .networkConnectionLost {
      throw GeminiClientError.transport(message: error.localizedDescription, latencyMs: elapsedMs())
    } catch {
      // Not worth a retry (offline, cancelled): mark it so `isRetryable` skips it.
      throw GeminiClientError.invalidResponse(message: error.localizedDescription, latencyMs: elapsedMs())
    }

    let latencyMs = elapsedMs()
    guard let http = response as? HTTPURLResponse else {
      throw GeminiClientError.invalidResponse(message: "not an HTTP response", latencyMs: latencyMs)
    }
    guard http.statusCode == 200 else {
      let apiError = try? JSONDecoder().decode(ErrorEnvelope.self, from: data).error
      throw GeminiClientError.http(
        status: http.statusCode,
        apiStatus: apiError?.status,
        message: apiError?.message ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode),
        latencyMs: latencyMs)
    }

    let reply: GenerateResponse
    do {
      reply = try JSONDecoder().decode(GenerateResponse.self, from: data)
    } catch {
      throw GeminiClientError.invalidResponse(message: "could not decode the reply body", latencyMs: latencyMs)
    }
    if let reason = reply.promptFeedback?.blockReason {
      throw GeminiClientError.blocked(reason: reason, latencyMs: latencyMs)
    }

    let candidate = reply.candidates?.first
    // Thought summaries (if any) are flagged `thought`; only the answer counts.
    let text = (candidate?.content?.parts ?? [])
      .filter { $0.thought != true }
      .compactMap(\.text)
      .joined()
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else {
      throw GeminiClientError.emptyReply(finishReason: candidate?.finishReason, latencyMs: latencyMs)
    }

    return VisionReply(
      text: text,
      model: reply.modelVersion ?? model,
      latencyMs: latencyMs,
      inputTokens: reply.usageMetadata?.promptTokenCount,
      outputTokens: reply.usageMetadata.map { ($0.candidatesTokenCount ?? 0) + ($0.thoughtsTokenCount ?? 0) },
      requestID: reply.responseId,
      attempts: attempt)
  }

  // MARK: - Response shapes

  private struct GenerateResponse: Decodable {
    struct Candidate: Decodable {
      struct Content: Decodable {
        struct Part: Decodable {
          let text: String?
          let thought: Bool?
        }
        let parts: [Part]?
      }
      let content: Content?
      let finishReason: String?
    }

    struct PromptFeedback: Decodable {
      let blockReason: String?
    }

    struct UsageMetadata: Decodable {
      let promptTokenCount: Int?
      let candidatesTokenCount: Int?
      let thoughtsTokenCount: Int?
    }

    let candidates: [Candidate]?
    let promptFeedback: PromptFeedback?
    let usageMetadata: UsageMetadata?
    let modelVersion: String?
    let responseId: String?
  }

  private struct ErrorEnvelope: Decodable {
    struct APIError: Decodable {
      let message: String?
      let status: String?
    }
    let error: APIError?
  }
}
