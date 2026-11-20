import Foundation

// usage: Harness <mf|inhouse> <file>   (one case per process so a crash is attributable)
let args = CommandLine.arguments
guard args.count == 3 else { FileHandle.standardError.write(Data("usage: Harness <mf|inhouse> <file>\n".utf8)); exit(2) }
let url = URL(fileURLWithPath: args[2])
var bytes = [UInt8](try Data(contentsOf: url))
if url.pathExtension == "emlx" { bytes = unwrapEmlx(bytes) }
switch args[1] {
case "mf": runMimeFoundation(bytes)
case "inhouse": runInHouse(bytes)
default: exit(2)
}
