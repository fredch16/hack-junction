//
// MockDisplayOverlay.swift
//
// Debug-only preview of what the glasses display is showing, for running the app
// against a simulated Meta Ray-Ban Display pair. Mock Device Kit renders the Display
// capability's content into a view; taps on it reach the same handlers a tap on the
// real glasses would.
//

#if DEBUG

import MWDATCore
import MWDATMockDevice
import SwiftUI
import UIKit

/// The simulated 600x600 display, scaled down under the status chips. Renders
/// nothing unless the attached display belongs to a paired mock device.
struct MockDisplayOverlay: View {
  let deviceId: DeviceIdentifier?

  var body: some View {
    if let display = mockDisplay {
      VStack(alignment: .leading, spacing: 4) {
        MockDisplayPreview(display: display)
          .frame(width: 168, height: 168)
          .background(Color.black.opacity(0.55))
          .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
          .accessibilityIdentifier("mock_display_preview")
        Text("Glasses display (mock)")
          .font(.system(size: 11, weight: .medium))
          .monospaced()
          .foregroundStyle(Color.white.opacity(0.7))
      }
      .padding(.top, 6)
      // A new session attaches a new display; the preview view must be recreated.
      .id(deviceId)
    }
  }

  private var mockDisplay: (any MockDisplayKit)? {
    guard let deviceId, MockDeviceKit.shared.isEnabled else { return nil }
    return MockDeviceKit.shared.pairedDevices
      .compactMap { $0 as? any MockGlasses }
      .first { $0.deviceIdentifier == deviceId }?
      .services.display
  }
}

private struct MockDisplayPreview: UIViewRepresentable {
  let display: any MockDisplayKit

  func makeUIView(context: Context) -> UIView {
    display.createPreviewView()
  }

  func updateUIView(_ uiView: UIView, context: Context) {}
}

#endif
