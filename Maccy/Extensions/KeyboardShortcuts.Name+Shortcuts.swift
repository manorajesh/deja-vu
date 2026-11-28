import KeyboardShortcuts

extension KeyboardShortcuts.Name {
  // Not upstream's ⇧⌘C: déjà-vu is meant to run alongside Maccy, and two apps registering
  // the same global hotkey means only one of them ever opens. ⌃⌘V — V for déjà-vu.
  static let popup = Self("popup", default: Shortcut(.v, modifiers: [.command, .control]))
  static let pin = Self("pin", default: Shortcut(.p, modifiers: [.option]))
  static let delete = Self("delete", default: Shortcut(.delete, modifiers: [.option]))
  static let togglePreview = Self("togglePreview", default: Shortcut(.space, modifiers: [.control]))
}
