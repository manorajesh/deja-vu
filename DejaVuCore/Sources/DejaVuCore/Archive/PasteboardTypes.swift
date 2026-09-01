import Foundation

/// The pasteboard type identifiers the archive knows about, as plain strings.
///
/// DejaVuCore deliberately does not import AppKit: it is the part of the app that must be
/// testable from the command line, without a window server. The app target maps
/// `NSPasteboard.PasteboardType` onto these at the boundary.
public enum PasteboardType {
  public static let string = "public.utf8-plain-text"
  public static let html = "public.html"
  public static let rtf = "public.rtf"
  public static let png = "public.png"
  public static let tiff = "public.tiff"
  public static let jpeg = "public.jpeg"
  public static let heic = "public.heic"
  public static let fileURL = "public.file-url"

  public static let images: Set<String> = [png, tiff, jpeg, heic]
  /// Markup that compresses well and must never reach the search index.
  public static let markup: Set<String> = [html, rtf]
}
