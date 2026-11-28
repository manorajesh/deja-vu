#if DEBUG
import AppKit
import DejaVuCore
import Foundation

/// A realistic, entirely synthetic history for exercising the app by hand.
///
/// Debug builds only, and only into the throwaway archive a testing launch uses
/// (`enable-testing -DejaVuSeedDemo YES`). It never touches a real archive.
///
/// The content is shaped like a real clipboard rather than like test data: several months
/// of work sessions, each a burst of related copies from one or two apps — a debugging
/// session's errors and commands, a trip's bookings, an evening's recipes — with the
/// structured tokens (UUIDs, hashes, tracking numbers) a real history is full of scattered
/// through them, and a few screenshots and photos.
enum DemoArchive {
  static var isRequested: Bool {
    AppDelegate.isTesting && UserDefaults.standard.bool(forKey: "DejaVuSeedDemo")
  }

  private struct Theme {
    let apps: [String]
    let clips: [String]
  }

  private static let themes: [Theme] = [
    Theme(apps: ["com.apple.dt.Xcode", "com.mitchellh.ghostty"], clips: [
      "Fatal error: Unexpectedly found nil while implicitly unwrapping an Optional value",
      "Thread 1: EXC_BAD_ACCESS (code=1, address=0x0)",
      "xcodebuild -scheme DejaVu -configuration Debug build",
      "Cannot convert value of type 'String?' to expected argument type 'String'",
      "func application(_ application: NSApplication, open urls: [URL])",
      "@MainActor final class SettingsModel: ObservableObject {",
      "swift test --filter ArchiveStoreTests",
      "error: no such module 'DejaVuCore'",
      "let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase",
      "git rebase -i HEAD~4",
      "git log --oneline --graph --decorate -20",
      "Task { @MainActor in await model.reload() }",
      "warning: capture of 'self' with non-sendable type in a @Sendable closure"
    ]),
    Theme(apps: ["com.google.Chrome", "com.microsoft.VSCode"], clips: [
      "TypeError: Cannot read properties of undefined (reading 'map')",
      "Uncaught TypeError: x is not a function at main.js:12:5",
      "npm install --save-dev typescript @types/node",
      "const [state, setState] = useState(null);",
      "useEffect(() => { fetchData(); }, []);",
      "https://developer.mozilla.org/en-US/docs/Web/JavaScript/Reference/Global_Objects/Array/map",
      "ERR_CONNECTION_REFUSED at localhost:3000",
      "export default function Page({ params }: { params: { slug: string } }) {",
      "Access to fetch at 'https://api.example.com' has been blocked by CORS policy",
      "npx prettier --write \"src/**/*.{ts,tsx}\""
    ]),
    Theme(apps: ["com.mitchellh.ghostty", "com.apple.Safari"], clips: [
      "kubectl get pods -n production",
      "kubectl describe pod web-7d9f8b6c5-x2kqp",
      "kubectl logs -f deploy/web --since=10m",
      "CrashLoopBackOff: back-off 5m0s restarting failed container",
      "certificate verify failed: unable to get local issuer certificate",
      "SSL: CERTIFICATE_VERIFY_FAILED",
      "openssl s_client -connect api.example.com:443 -servername api.example.com",
      "docker compose up -d --build",
      "terraform plan -out=tfplan",
      "ssh -i ~/.ssh/deploy ubuntu@10.0.4.17"
    ]),
    Theme(apps: ["com.tinyspeck.slackmacgap", "com.apple.mail"], clips: [
      "Hi Sarah, thanks for the quick turnaround on this — really appreciate it.",
      "Could we push our sync to Thursday at 3pm? Something came up.",
      "Sounds good, I'll send over the revised deck tonight.",
      "Following up on my last email about the contract renewal.",
      "Happy to jump on a call whenever works for you this week.",
      "Thanks everyone for a great offsite! Notes are in the shared drive.",
      "Meeting moved to 3pm tomorrow, same room.",
      "Let me know if you have any questions before the review on Monday."
    ]),
    Theme(apps: ["com.apple.Safari", "com.apple.Notes"], clips: [
      "Pancakes: 2 eggs, 1 cup flour, 1 cup milk, 2 tbsp melted butter, pinch of salt",
      "Preheat the oven to 220°C and roast the vegetables for 35 minutes",
      "Shopping list: oat milk, coffee beans, sourdough, lemons, parmesan",
      "Simmer the tomato sauce with garlic and basil for twenty minutes",
      "Banana bread: 3 ripe bananas, 1/3 cup melted butter, 3/4 cup sugar",
      "Marinate the chicken in yogurt, lemon and cumin overnight",
      "buy milk and eggs on the way home"
    ]),
    Theme(apps: ["com.apple.mail", "com.apple.Safari"], clips: [
      "Flight UA 857 SFO → NRT, departs 11:25, seat 34K, confirmation K7QZ9P",
      "Hotel check-in from 3pm, Shinjuku Granbell, booking 4418-2209",
      "Narita Express to Shinjuku, about 80 minutes, ¥3,250",
      "Passport must be valid for six months beyond the date of travel",
      "Return flight NH 8 NRT → SFO, departs 17:05",
      "Ryokan in Hakone, two nights, kaiseki dinner included",
      "JR Pass exchange office at Narita Terminal 1, open 8:15–19:00"
    ]),
    Theme(apps: ["com.figma.Desktop", "com.apple.Safari"], clips: [
      "Primary: #6A35C2, accent: #C25ED3, background: #120A45",
      "Use 8pt spacing grid, 12pt corner radius on cards",
      "Liquid Glass materials adapt to the content beneath them",
      "SF Pro Display Semibold 28 / SF Pro Text Regular 13",
      "The popup should feel instant: under 50ms from hotkey to first frame",
      "https://developer.apple.com/design/human-interface-guidelines/materials"
    ]),
    Theme(apps: ["com.apple.Notes", "md.obsidian"], clips: [
      "Quarterly revenue grew by 12 percent, driven by enterprise renewals",
      "Q3 OKR: reduce p95 latency of search below 120ms",
      "Hiring plan: two iOS engineers and one designer by end of Q1",
      "Board deck: lead with retention, then expansion revenue",
      "Churn dropped to 2.1% after the onboarding redesign"
    ])
  ]

  private static let structured: [String] = [
    "3f2a9c1e-8b7d-4e6f-9a0b-1c2d3e4f5a6b", "a1b2c3d4e5f60718293a4b5c6d7e8f9012345678",
    "9e107d9d372bb6826bd81d3542a419d6", "1Z999AA10123456784", "+1 (415) 555-0132",
    "4532 0151 1283 0366", "~/Library/Containers/com.mano.dejavu/Data",
    "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9", "192.168.1.104", "0x7ffee4b2a8c0", "8f14e45f",
    "550e8400-e29b-41d4-a716-446655440000", "ghp_16C7e42F292c6912E7710c838347Ae178B4a"
  ]

  /// Templated variety, so a theme yields many distinct clips rather than repeats — a real
  /// archive merges identical copies into one clip, so repeats would be unrealistic.
  private static func variant(of theme: Int, using generator: inout SystemRandomNumberGenerator) -> String {
    let words = ["search", "graph", "archive", "settings", "popup", "onboarding", "billing", "auth", "export", "sync"]
    let names = ["Sarah", "Kenji", "Priya", "Marco", "Ana", "Tom", "Leila", "Ben"]
    // SystemRandomNumberGenerator has no state worth threading through a closure.
    func pick(_ list: [String]) -> String { list.randomElement()! }
    let number = Int.random(in: 2...980, using: &generator)
    switch theme {
    case 0: return [
      "git checkout -b feature/\(pick(words))-\(pick(words))",
      "\(pick(words).capitalized)View.swift:\(number): error: value of optional type must be unwrapped",
      "func load\(pick(words).capitalized)() async throws -> [\(pick(words).capitalized)Item]",
      "https://github.com/manorajesh/deja-vu/pull/\(number)"
    ].randomElement(using: &generator)!
    case 1: return [
      "TypeError: Cannot read properties of undefined (reading '\(pick(words))')",
      "GET /api/\(pick(words))?page=\(number) 500 Internal Server Error",
      "import { \(pick(words)) } from './lib/\(pick(words))';"
    ].randomElement(using: &generator)!
    case 2: return [
      "kubectl logs \(pick(words))-\(number)-x\(number % 7)k --tail=200",
      "kubectl rollout restart deploy/\(pick(words))",
      "OOMKilled: container \(pick(words)) exceeded memory limit 512Mi"
    ].randomElement(using: &generator)!
    case 3: return [
      "Hi \(pick(names)), thanks for sending this over — I'll take a look today.",
      "\(pick(names)), are you free for a quick call about the \(pick(words)) launch?",
      "Great work on the \(pick(words)) demo yesterday, \(pick(names))!"
    ].randomElement(using: &generator)!
    case 4: return [
      "Roast \(["carrots", "squash", "potatoes", "broccoli"].randomElement(using: &generator)!) at 200°C for \(20 + number % 25) minutes",
      "Add \(["oat milk", "eggs", "spinach", "rice", "tofu", "basil"].randomElement(using: &generator)!) to the shopping list"
    ].randomElement(using: &generator)!
    case 5: return [
      "Train from \(["Kyoto", "Osaka", "Nara", "Hakone"].randomElement(using: &generator)!) departs platform \(number % 12 + 1) at \(number % 12 + 8):\(number % 6)0",
      "Booking reference \(String(number, radix: 36).uppercased())Q\(number % 9)Z for \(number % 4 + 1) nights"
    ].randomElement(using: &generator)!
    case 6: return [
      "Card padding \(number % 24 + 8)pt, corner radius \(number % 16 + 6)pt",
      "Try a softer shadow on the \(pick(words)) panel: y \(number % 8), blur \(number % 30)"
    ].randomElement(using: &generator)!
    default: return [
      "\(pick(words).capitalized) adoption up \(number % 40)% week over week",
      "Action item: \(pick(names)) to follow up on \(pick(words)) metrics"
    ].randomElement(using: &generator)!
    }
  }

  /// Seeds the archive if it is empty. Returns the number of clips written.
  @discardableResult
  static func seedIfEmpty(_ store: ArchiveStore) -> Int {
    guard (try? store.clipCount()) == 0 else { return 0 }
    var generator = SystemRandomNumberGenerator()
    var seeded = 0
    let now = Date()

    // Sessions walk backwards from now over roughly nine months.
    var cursor = now.addingTimeInterval(-60 * 20)
    var sessionIndex = 0
    var used = Set<String>()
    let target = max(UserDefaults.standard.integer(forKey: "DejaVuSeedCount"), 420)
    while cursor > now.addingTimeInterval(-60 * 60 * 24 * 270 * Double(max(target / 420, 1))) && seeded < target {
      let theme = themes[(sessionIndex * 5 + Int.random(in: 0..<3, using: &generator)) % themes.count]
      let count = Int.random(in: 2...7, using: &generator)
      var time = cursor
      for _ in 0..<count {
        let useStructured = Int.random(in: 0..<9, using: &generator) == 0
        let themeIndex = themes.firstIndex { $0.apps == theme.apps && $0.clips == theme.clips } ?? 0
        var body = useStructured ? structured.randomElement(using: &generator)! : theme.clips.randomElement(using: &generator)!
        if used.contains(body) { body = variant(of: themeIndex, using: &generator) }
        // Past the hand-written variety, allow repeats with a distinguishing suffix so a
        // large performance seed still has distinct clips.
        if !used.insert(body).inserted {
          body += " #\(seeded)"
          used.insert(body)
        }
        let app = theme.apps.randomElement(using: &generator)
        insert(store, text: body, app: app, at: time)
        seeded += 1
        time = time.addingTimeInterval(-Double.random(in: 20...150, using: &generator))
      }
      if sessionIndex % 9 == 4 {
        insertScreenshot(store, text: theme.clips.randomElement(using: &generator)!, app: theme.apps.first, at: time)
        seeded += 1
      }
      if sessionIndex % 13 == 7 {
        insertPhoto(store, hue: Double.random(in: 0...1, using: &generator), at: time.addingTimeInterval(-30))
        seeded += 1
      }
      sessionIndex += 1
      // Gaps between sessions: mostly hours, sometimes days.
      let gap = Int.random(in: 0..<5, using: &generator) == 0
        ? Double.random(in: 86_400...4 * 86_400, using: &generator)
        : Double.random(in: 3_600...20_000, using: &generator)
      cursor = time.addingTimeInterval(-gap)
    }

    // The newest handful stay in the popup; everything else is history.
    _ = try? store.demoteToArchive(keepingHot: 40)
    return seeded
  }

  private static func insert(_ store: ArchiveStore, text: String, app: String?, at date: Date) {
    _ = try? store.insert(NewClip(
      contents: [ClipContent(pasteboardType: PasteboardType.string, value: Data(text.utf8))],
      sourceAppBundleID: app,
      title: text,
      firstCopiedAt: date,
      lastCopiedAt: date
    ))
  }

  private static func insertScreenshot(_ store: ArchiveStore, text: String, app: String?, at date: Date) {
    let size = NSSize(width: 820, height: 260)
    let image = NSImage(size: size, flipped: false) { rect in
      NSColor(calibratedWhite: 0.11, alpha: 1).setFill()
      rect.fill()
      (text as NSString).draw(
        in: rect.insetBy(dx: 28, dy: 28),
        withAttributes: [
          .font: NSFont.monospacedSystemFont(ofSize: 22, weight: .regular),
          .foregroundColor: NSColor(calibratedRed: 1, green: 0.55, blue: 0.5, alpha: 1)
        ]
      )
      return true
    }
    guard let png = pngData(image) else { return }
    _ = try? store.insert(NewClip(
      contents: [ClipContent(pasteboardType: PasteboardType.png, value: png)],
      sourceAppBundleID: app,
      title: text,
      firstCopiedAt: date,
      lastCopiedAt: date,
      ocrText: text
    ))
  }

  private static func insertPhoto(_ store: ArchiveStore, hue: Double, at date: Date) {
    let size = NSSize(width: 640, height: 420)
    let image = NSImage(size: size, flipped: false) { rect in
      NSGradient(
        starting: NSColor(hue: hue, saturation: 0.7, brightness: 0.35, alpha: 1),
        ending: NSColor(hue: (hue + 0.08).truncatingRemainder(dividingBy: 1), saturation: 0.45, brightness: 0.95, alpha: 1)
      )?.draw(in: rect, angle: 90)
      NSColor(white: 1, alpha: 0.85).setFill()
      NSBezierPath(ovalIn: NSRect(x: rect.midX - 50, y: rect.height * 0.62, width: 100, height: 100)).fill()
      return true
    }
    guard let png = pngData(image) else { return }
    _ = try? store.insert(NewClip(
      contents: [ClipContent(pasteboardType: PasteboardType.png, value: png)],
      sourceAppBundleID: "com.apple.Photos",
      title: "",
      firstCopiedAt: date,
      lastCopiedAt: date
    ))
  }

  private static func pngData(_ image: NSImage) -> Data? {
    guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return nil }
    return rep.representation(using: .png, properties: [:])
  }
}
#endif
