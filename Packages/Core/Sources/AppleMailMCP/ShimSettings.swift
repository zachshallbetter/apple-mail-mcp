import Foundation

/// Where the shim finds the agent and how it checks it: keys the signed app's Info.plist carries (decision 0010,
/// spike S2). Present only when this executable sits in `<App>.app/Contents/Helpers`.
struct ShimSettings: Equatable {
    var machService: String
    var agentRequirement: String

    struct Invalid: Error, CustomStringConvertible {
        let description: String
    }

    /// Nil outside an app bundle (direct mode). A failure when the enclosing app lacks either key, so a broken
    /// bundle stops instead of falling back to direct mode.
    static func fromEnclosingApp(executable: URL?) -> Result<ShimSettings, Invalid>? {
        guard let executable else { return nil }
        let helpers = executable.resolvingSymlinksInPath().deletingLastPathComponent()
        let contents = helpers.deletingLastPathComponent()
        let app = contents.deletingLastPathComponent()
        guard helpers.lastPathComponent == "Helpers", contents.lastPathComponent == "Contents",
            app.pathExtension == "app"
        else { return nil }
        guard let info = NSDictionary(contentsOf: contents.appendingPathComponent("Info.plist")) else {
            return .failure(Invalid(description: "cannot read the app's Info.plist"))
        }
        return from(info: info as? [String: Any] ?? [:])
    }

    static func from(info: [String: Any]) -> Result<ShimSettings, Invalid> {
        guard let machService = info["AMMMachService"] as? String, !machService.isEmpty,
            let requirement = info["AMMAgentRequirement"] as? String, !requirement.isEmpty
        else {
            return .failure(Invalid(description: "the app's Info.plist does not name the agent and its requirement"))
        }
        return .success(ShimSettings(machService: machService, agentRequirement: requirement))
    }
}
