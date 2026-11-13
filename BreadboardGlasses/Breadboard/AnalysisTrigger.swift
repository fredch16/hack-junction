//
// AnalysisTrigger.swift
//
// What asked for a breadboard analysis. Carried from the trigger source (phone UI,
// glasses Inputs capability, glasses Display tap) to the view model, which debounces
// and logs it. The raw value is what ends up in the session log.
//

enum AnalysisTrigger: String, Sendable {
  /// The Analyze button on the phone.
  case phoneButton
  /// Double tap on the temple touchpad. A single tap never reaches the app: the
  /// glasses reserve it to pause/resume the device session.
  case touchpadSelect
  /// Meta Neural Band tap (pinch).
  case neuralBandSelect
  /// Short press of the physical capture button.
  case captureButton
  /// Press of the physical action button.
  case actionButton
  /// Tap on the card shown on the glasses display.
  case displayTap
  /// A select from a surface this SDK version does not name.
  case otherInput
}
