import Cocoa

class About {
  private let forkCredits: NSAttributedString = {
    let string = NSMutableAttributedString(
      string: "déjà-vu is a fork of Maccy by Alexey Rodionov, used under the MIT licence.",
      attributes: [NSAttributedString.Key.foregroundColor: NSColor.secondaryLabelColor]
    )
    return string
  }()

  private var links: NSMutableAttributedString {
    // Ranges are UTF-16 offsets into the literal below; keep them in sync if it changes.
    let string = NSMutableAttributedString(string: "GitHub│Forked from Maccy",
                                           attributes: [NSAttributedString.Key.foregroundColor: NSColor.labelColor])
    string.addAttribute(.link, value: "https://github.com/manorajesh/deja-vu", range: NSRange(location: 0, length: 6))
    string.addAttribute(.link, value: "https://github.com/p0deje/Maccy", range: NSRange(location: 7, length: 17))
    return string
  }

  private var credits: NSMutableAttributedString {
    let credits = NSMutableAttributedString(string: "",
                                            attributes: [NSAttributedString.Key.foregroundColor: NSColor.labelColor])
    credits.append(links)
    credits.append(NSAttributedString(string: "\n\n"))
    credits.append(forkCredits)
    credits.setAlignment(.center, range: NSRange(location: 0, length: credits.length))
    return credits
  }

  @objc
  func openAbout(_ sender: NSMenuItem?) {
    NSApp.activate(ignoringOtherApps: true)
    NSApp.orderFrontStandardAboutPanel(options: [NSApplication.AboutPanelOptionKey.credits: credits])
  }
}
