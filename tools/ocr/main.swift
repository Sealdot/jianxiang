import Foundation
guard CommandLine.arguments.count == 2 else { exit(2) }
let result = BookOCR.read(URL(fileURLWithPath: CommandLine.arguments[1]))
FileHandle.standardOutput.write(try JSONEncoder().encode(result))
