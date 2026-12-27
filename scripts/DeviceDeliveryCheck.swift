// Run from the repository root with Swift. See docs/DEVICE-DELIVERY-CHECK.md.
// This offline tool checks operator observations. It never connects to a phone.
import Foundation

struct DeviceDeliveryCheck {
    struct Scenario {
        let count: Int
        let deadline: Int
        var ordered = false
    }

    static let cases = [
        "direct": Scenario(count: 5, deadline: 30, ordered: true),
        "locked": Scenario(count: 2, deadline: 60),
        "background": Scenario(count: 2, deadline: 60),
        "reconnect": Scenario(count: 2, deadline: 120, ordered: true),
        "twoHop": Scenario(count: 1, deadline: 60),
        "burstToAlpha": Scenario(count: 8, deadline: 120),
        "burstToCharlie": Scenario(count: 8, deadline: 120),
        "relayRecovery": Scenario(count: 8, deadline: 120)
    ]
    static let roles = ["Alpha", "Bravo", "Charlie"]
    static let checks = [
        "noEarlyOfflineReceipts", "noDeliveryDuringRelayOutage", "confirmedTwoHopsBeforeAndAfter",
        "publicMessageOnceOnBoth", "mediaAndTextCompleteWithin120s", "burstPhotoOpenedOnce",
        "noManualResendOrCrash", "noLateDuplicatesOrPrivateRowsOnBravo"
    ]

    struct Observation: Codable {
        var received: [Int] = []
        var receipts: [Int] = []
        var completionSeconds = -1
    }

    struct Phone: Codable {
        var modelAndOS = ""
        var idlePercent: [Int] = []
        var loadPercent: [Int] = []

        // Both trials run for exactly 30 minutes on the same unplugged phone.
        private func hourlyLoss(_ pair: [Int]) -> Int? {
            guard pair.count == 2, (1...100).contains(pair[0]), (1...pair[0]).contains(pair[1]) else { return nil }
            return 2 * (pair[0] - pair[1])
        }

        var batteryReport: String? {
            guard let idle = hourlyLoss(idlePercent), let load = hourlyLoss(loadPercent) else { return nil }
            return "idle \(idle), load \(load), difference \(load - idle) percentage points/hour"
        }
    }

    struct Run: Codable {
        var runID = ""
        var buildAndCommit = ""
        var phones = Dictionary(roles.map { ($0, Phone()) }, uniquingKeysWith: { _, latest in latest })
        var trials = cases.mapValues { _ in Observation() }
        var confirmations = Dictionary(checks.map { ($0, false) }, uniquingKeysWith: { _, latest in latest })
        var notes = ""

        func failures() -> [String] {
            var issues: [String] = []
            if [runID, buildAndCommit].contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                issues.append("Record a run ID and the tested build and commit.")
            }
            for role in roles {
                guard let phone = phones[role], !phone.modelAndOS.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      phone.batteryReport != nil else {
                    issues.append("\(role) needs a model, OS and two valid unplugged battery pairs.")
                    continue
                }
            }
            for name in cases.keys.sorted() {
                guard let scenario = cases[name], let trial = trials[name] else {
                    issues.append("\(name) is missing.")
                    continue
                }
                let expected = Array(1...scenario.count)
                if trial.received.sorted() != expected {
                    issues.append("\(name) has missing, unexpected or duplicate rows.")
                } else if scenario.ordered && trial.received != expected {
                    issues.append("\(name) arrived out of order.")
                }
                if trial.receipts.sorted() != expected {
                    issues.append("\(name) needs one delivered or read status per numbered message.")
                }
                if !(0...scenario.deadline).contains(trial.completionSeconds) {
                    issues.append("\(name) needs a completion time within \(scenario.deadline) seconds.")
                }
            }
            for check in checks where confirmations[check] != true {
                issues.append("Unconfirmed check \(check).")
            }
            return issues
        }
    }

    static func selfTest() throws {
        var sample = Run()
        sample.runID = "synthetic"
        sample.buildAndCommit = "self-test"
        sample.phones = sample.phones.mapValues { _ in
            Phone(modelAndOS: "test", idlePercent: [90, 89], loadPercent: [85, 82])
        }
        sample.confirmations = sample.confirmations.mapValues { _ in true }
        sample.trials = cases.mapValues {
            let ids = Array(1...$0.count)
            return Observation(received: ids, receipts: ids.reversed(), completionSeconds: $0.deadline)
        }
        let decoded = try JSONDecoder().decode(Run.self, from: JSONEncoder().encode(sample))
        precondition(decoded.failures().isEmpty)
        precondition(decoded.phones["Alpha"]?.batteryReport?.contains("difference 4 ") == true)
        let invalid: [(inout Run) -> Void] = [
            { $0.trials["locked"] = nil },
            { $0.trials["direct"]?.received = [2, 1, 3, 4, 5] },
            { $0.trials["burstToAlpha"]?.received.append(1) },
            { $0.trials["relayRecovery"]?.receipts = [1] },
            { $0.trials["background"]?.completionSeconds = 61 },
            { $0.confirmations["noDeliveryDuringRelayOutage"] = false },
            { $0.confirmations["burstPhotoOpenedOnce"] = nil },
            { $0.confirmations["confirmedTwoHopsBeforeAndAfter"] = false },
            { $0.phones["Bravo"]?.loadPercent = [80, 90] },
            { $0.phones["Charlie"] = nil }
        ]
        for change in invalid {
            var run = decoded
            change(&run)
            precondition(!run.failures().isEmpty)
        }
        print("Device worksheet self-test passed with synthetic observations.")
    }
}

do {
    let arguments = CommandLine.arguments.dropFirst()
    guard arguments.count == 1, let argument = arguments.first else {
        print("Usage: swift scripts/DeviceDeliveryCheck.swift --template | --self-test | RUN.json")
        exit(2)
    }
    switch argument {
    case "--template":
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        FileHandle.standardOutput.write(try encoder.encode(DeviceDeliveryCheck.Run()))
        print()
    case "--self-test":
        try DeviceDeliveryCheck.selfTest()
    default:
        let bytes = try Data(contentsOf: URL(fileURLWithPath: argument))
        let run = try JSONDecoder().decode(DeviceDeliveryCheck.Run.self, from: bytes)
        let failures = run.failures()
        for role in DeviceDeliveryCheck.roles {
            if let report = run.phones[role]?.batteryReport { print("\(role) — \(report)") }
        }
        for issue in failures { print(issue) }
        guard failures.isEmpty else { exit(1) }
        print("Delivery checks passed for \(run.runID) on \(run.buildAndCommit). Review battery trends separately.")
    }
} catch {
    print("Cannot process the device worksheet. \(error)")
    exit(2)
}
