//
// VisionModel.swift
//
// The one seam between the app and whichever vision model reads the camera frames.
// Everything above it (the tutor, the glasses display, the log) only sees
// `send(frame:prompt:) -> VisionReply`, so swapping Claude for another provider is a
// new conforming type and nothing else.
//

import Foundation

/// A model's answer to one frame, plus the request metadata the session log records.
struct VisionReply: Sendable, Equatable {
  /// The reply text, exactly as the model wrote it.
  let text: String
  /// The model that served the request (can differ from the one asked for).
  let model: String
  /// Wall clock from the first send until the reply arrived, retry wait included.
  let latencyMs: Int
  let inputTokens: Int?
  let outputTokens: Int?
  /// Provider request id, for reporting a failure.
  let requestID: String?
  let attempts: Int
}

protocol VisionModel: Sendable {
  /// Short label for the phone UI and the log, e.g. "claude-opus-5-5".
  var name: String { get }
  /// Sends one JPEG frame with the prompt and returns the model's text reply.
  /// Errors carry a user-readable `localizedDescription`.
  func send(frame jpegData: Data, prompt: String) async throws -> VisionReply
}

enum VisionModels {
  /// Gemini when its key is set in Secrets.swift, else Claude. The launch argument
  /// `--model claude` or `--model gemini` overrides.
  static func preferred(arguments: [String] = ProcessInfo.processInfo.arguments) -> VisionModel {
    if let flag = arguments.firstIndex(of: "--model"), flag + 1 < arguments.count {
      switch arguments[flag + 1] {
      case "claude": return ClaudeClient()
      case "gemini": return GeminiClient()
      default: break
      }
    }
    return Secrets.geminiAPIKey.isEmpty ? ClaudeClient() : GeminiClient()
  }
}
