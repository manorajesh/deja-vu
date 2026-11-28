// Sends a command to a testing instance of déjà-vu (see Maccy/Maintenance/DebugAutomation.swift).
//   swift scripts/dv-debug.swift openGraph
import Foundation
let command = CommandLine.arguments.dropFirst().joined(separator: " ")
DistributedNotificationCenter.default().postNotificationName(
  Notification.Name("com.mano.dejavu.debug"), object: command, userInfo: nil, deliverImmediately: true)
RunLoop.current.run(until: Date().addingTimeInterval(0.2))
