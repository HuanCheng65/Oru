// Replaces an installed app with a new copy in one step (FileManager.replaceItemAt),
// via a hidden copy beside it. Usage: ./replace <installed .app> <new .app>
import Foundation
let dst = URL(fileURLWithPath: CommandLine.arguments[1])
let new = URL(fileURLWithPath: CommandLine.arguments[2])
let tmp = dst.deletingLastPathComponent().appendingPathComponent(".Oru.app.installing")
try FileManager.default.copyItem(at: new, to: tmp)
let r = try FileManager.default.replaceItemAt(dst, withItemAt: tmp, backupItemName: nil, options: [])
print("replaced:", r?.path ?? "nil")
