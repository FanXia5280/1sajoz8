import Foundation
import CryptoKit
@main
struct UpdateLiveReadback {
    static func awaitValue<T>(_ operation: (@escaping (Result<T, UpdateFailure>) -> Void) -> Void) throws -> T {
        var value: Result<T, UpdateFailure>?
        operation { value = $0 }
        let deadline = Date().addingTimeInterval(180)
        while value == nil && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
        guard let value else { throw UpdateFailure.transport }
        return try value.get()
    }
    static func main() {
        do {
            let env = ProcessInfo.processInfo.environment
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ScarLive-\(UUID().uuidString)")
            let client = UpdateClient(directory: directory)
            let info: UpdateInfo = try awaitValue { client.check(completion: $0) }
            guard info.version == env["EXPECTED_VERSION"], info.size == Int64(env["EXPECTED_SIZE"] ?? "") else { throw UpdateFailure.invalidManifest }
            let result: URL = try awaitValue { client.download(info, completion: $0) }
            let data = try Data(contentsOf: result)
            let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard hash == env["EXPECTED_SHA256"] else { throw UpdateFailure.md5Mismatch }
            let record: [String: Any] = ["status": "passed", "version": info.version, "bytes": data.count,
                "sha256": hash, "md5": info.md5 ?? "", "productionUpdateClient": true,
                "installerInvoked": false, "deviceTested": false, "workerHost": UpdateEndpoint.host]
            let json = try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])
            try json.write(to: URL(fileURLWithPath: "ios-live-verified.json"))
            print("PASS iOS production updater live manifest and complete IPA download")
            print(String(decoding: json, as: UTF8.self))
            try? FileManager.default.removeItem(at: directory)
        } catch {
            print("FAIL iOS production updater live verification: \(error.localizedDescription)")
            exit(1)
        }
    }
}
