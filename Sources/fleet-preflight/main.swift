import Darwin
import FleetCore

let arguments = Array(CommandLine.arguments.dropFirst())
guard arguments.count == 2, arguments[0] == "--expected-shape-count",
      !arguments[1].isEmpty, arguments[1].utf8.allSatisfy({ (48...57).contains($0) }),
      let expected = Int(arguments[1]) else {
    print("Usage: fleet-preflight --expected-shape-count N")
    exit(2)
}
let report = await FleetPreflight.run(expectedShapeCount: expected)
print(report.output)
exit(report.exitCode)
