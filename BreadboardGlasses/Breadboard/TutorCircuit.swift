//
// TutorCircuit.swift
//
// The demo build the tutor walks through, as data: a KY-032 obstacle sensor and a
// KY-011 red/green LED on an ESP32. Green when the way is clear, red when something
// is close. Change the pins or steps here; the prompts, cards and firmware sketch
// (firmware/obstacle_led/obstacle_led.ino) follow these names.
//

import Foundation

struct TutorStep: Sendable, Equatable {
  /// Card title on the glasses (keep under ~22 characters).
  let title: String
  /// One-line instruction on the glasses (keep under ~28 characters).
  let instruction: String
  /// The full instruction for the phone and for reading aloud.
  let detail: String
  /// What a correct board looks like after this step, for the vision model.
  let expected: String
  /// Mistakes beginners make on this step, so the model knows what to look for.
  let commonMistakes: [String]
}

struct TutorCircuit: Sendable {
  let name: String
  /// The finished circuit, for the vision model's context.
  let summary: String
  let steps: [TutorStep]
  /// Shown once every step is done.
  let finishTitle: String
  let finishInstruction: String

  static let obstacleLED = TutorCircuit(
    name: "Obstacle light",
    summary: """
      An ESP32 dev board on a solderless breadboard. A KY-032 infrared obstacle sensor \
      module (4 pins: GND, +, OUT, EN; two blue trimmer pots, two IR LEDs at the front) \
      and a KY-011 two-colour 5 mm LED module (3 pins: "-" is ground, the middle pin is \
      red, "S" is green). The ESP32 3V3 pin feeds the red + rail, an ESP32 GND pin feeds \
      the blue - rail. KY-032 + and GND go to the rails, KY-032 OUT goes to GPIO 27, EN is \
      left unconnected. KY-011 "-" goes to the - rail; its red pin goes through a 220 ohm \
      resistor to GPIO 25 and its green pin through a 220 ohm resistor to GPIO 26. \
      Firmware: green LED on when the path is clear, red LED on when something is close.
      """,
    steps: [
      TutorStep(
        title: "Seat the ESP32",
        instruction: "ESP32 across center gap",
        detail: "Push the ESP32 board into the breadboard so it straddles the center gap: one row of pins on each side, USB port facing the edge of the breadboard.",
        expected: "The ESP32 sits across the center channel with its two pin rows in opposite halves, fully pressed in.",
        commonMistakes: [
          "both pin rows on the same side of the gap (shorts every pin pair)",
          "board only partly pressed in",
        ]),
      TutorStep(
        title: "Power rails",
        instruction: "3V3 to +, GND to −",
        detail: "Run a red jumper from the ESP32 3V3 pin to the red + rail, and a black jumper from an ESP32 GND pin to the blue − rail.",
        expected: "One wire from the 3V3 pin's column to the + (red) rail and one wire from a GND pin's column to the - (blue) rail.",
        commonMistakes: [
          "wire from VIN or 5V instead of 3V3",
          "3V3 and GND swapped between the rails",
          "wire in the column next to the pin, not the pin's own column",
        ]),
      TutorStep(
        title: "Sensor power",
        instruction: "KY-032 + and GND to rails",
        detail: "Plug in the KY-032 obstacle sensor. Wire its + pin to the + rail and its GND pin to the − rail.",
        expected: "KY-032 is on the board, its + pin is wired to the + rail and its GND pin to the - rail.",
        commonMistakes: [
          "+ and GND swapped",
          "sensor pins share a breadboard row (shorted together)",
          "sensor facing into the wires so it always sees an obstacle",
        ]),
      TutorStep(
        title: "Sensor signal",
        instruction: "OUT to GPIO 27",
        detail: "Wire the sensor's OUT pin to ESP32 GPIO 27. Leave EN unconnected, with its jumper on.",
        expected: "A wire from the KY-032 OUT pin column to the ESP32 GPIO 27 column. EN has no wire.",
        commonMistakes: [
          "OUT wired to the wrong GPIO",
          "EN wired instead of OUT",
        ]),
      TutorStep(
        title: "LED ground",
        instruction: "KY-011 − to − rail",
        detail: "Plug in the KY-011 LED module. Wire its − pin to the − rail, and put a 220 Ω resistor on each of the other two pins.",
        expected: "KY-011 is on the board, its - pin is wired to the - rail, and a resistor continues from the red (middle) pin and from the green (S) pin.",
        commonMistakes: [
          "LED has no ground wire",
          "ground wire on the middle pin instead of -",
          "no resistors, LED pins wired straight to the ESP32",
        ]),
      TutorStep(
        title: "LED signals",
        instruction: "Red→GPIO25 Green→GPIO26",
        detail: "Wire the red pin's resistor to ESP32 GPIO 25 and the green pin's resistor to GPIO 26.",
        expected: "Through its resistor, the KY-011 red (middle) pin reaches GPIO 25 and the green (S) pin reaches GPIO 26.",
        commonMistakes: [
          "red and green swapped",
          "resistor plugged into the same row on both ends (bypassed)",
        ]),
    ],
    finishTitle: "Circuit complete",
    finishInstruction: "Upload sketch, wave a hand")
}
