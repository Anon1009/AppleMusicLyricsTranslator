// Compile with AppUpdater.swift to exercise production staging without relaunching the app.
import Foundation
import CryptoKit

@main
struct StageMacUpdate {
    static func main() {
        do {
            try stage()
        } catch {
            FileHandle.standardError.write(Data("\(error)\n".utf8))
            exit(1)
        }
    }

    static func stage() throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let current = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        let tmp = URL(fileURLWithPath: CommandLine.arguments[3], isDirectory: true)
        let staged = tmp.appendingPathComponent("AppleMusicLyricsTranslator.app")
        let manifest = try JSONDecoder().decode(UpdateManifest.self,
            from: Data(contentsOf: root.appendingPathComponent("update-manifest.json")))
        func hash(_ path: String) throws -> String {
            let data = try Data(contentsOf: current.appendingPathComponent(path))
            return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        let plist = try PropertyListSerialization.propertyList(
            from: Data(contentsOf: current.appendingPathComponent("Contents/Info.plist")),
            format: nil) as! [String: Any]
        guard let plan = try UpdatePlan.make(
            mac: manifest.macos!, version: manifest.version, tag: manifest.tag,
            localVersion: plist["CFBundleShortVersionString"] as! String,
            binaryHash: hash("Contents/MacOS/AppleMusicLyricsTranslator"),
            iconHash: hash("Contents/Resources/AppIcon.icns")
        ) else {
            print("none")
            return
        }

        if plan.isDelta, (try? AppUpdater.stageDeltaApp(
            currentApp: current, patchURL: root.appendingPathComponent(plan.deltaAsset),
            stagedApp: staged, tmpDir: tmp, plan: plan
        )) == true {
            print("delta")
            return
        }
        try AppUpdater.stageFullApp(zipURL: root.appendingPathComponent(plan.fullAsset),
                                    stagedApp: staged, tmpDir: tmp, plan: plan)
        print("full")
    }
}
