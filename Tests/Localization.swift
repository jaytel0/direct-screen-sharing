import Foundation

func localizationTests() throws {
  func table(_ language: String, _ name: String) throws -> [String: String] {
    let url = URL(fileURLWithPath: "Resources/\(language).lproj/\(name).strings")
    let raw = try Data(contentsOf: url)
    let plist = try PropertyListSerialization.propertyList(from: raw, format: nil)
    guard let strings = plist as? [String: String], !strings.isEmpty else {
      preconditionFailure("Invalid localization table at \(url)")
    }
    return strings
  }

  for name in ["Localizable", "InfoPlist"] {
    let en = try table("en", name)
    let zh = try table("zh-Hans", name)
    precondition(en.keys == zh.keys, "Mismatched keys in \(name)")
    for (key, value) in en {
      if name == "Localizable" { precondition(key == value) }
      let translation = zh[key]!
      precondition(!translation.isEmpty && translation != value)
      // All substitutions are strings. A translation must not add, lose or
      // reinterpret a name or error supplied at runtime.
      let parts = value.components(separatedBy: "%@")
      let localized = translation.components(separatedBy: "%@")
      precondition(parts.count == localized.count && !localized.joined().contains("%"), key)
    }
  }

  // Exercise Foundation's actual interpolation with a name that looks like
  // format syntax. The device name must be inserted verbatim in both languages.
  let mac = "Lab 100% %@ 苹果"
  for (language, expected) in [
    ("en", "Click Pair & Allow on \(mac)."),
    ("zh-Hans", "请在 \(mac) 上点「配对并允许」。"),
  ] {
    let path = URL(fileURLWithPath: "Resources/\(language).lproj").path
    guard let bundle = Bundle(path: path) else { preconditionFailure(path) }
    let message = String(localized: "Click Pair & Allow on \(mac).", bundle: bundle)
    precondition(message == expected, message)
    let label = String(localized: "\(mac). \(mac)", bundle: bundle)
    precondition(label == (language == "en" ? "\(mac). \(mac)" : "\(mac)。\(mac)"))
  }
  print("PASS English and Simplified Chinese messages, permission text and interpolation")
}
