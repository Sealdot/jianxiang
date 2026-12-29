import AppKit
@main enum Suite {
  @MainActor static func main() async throws {
    NSApplication.shared.setActivationPolicy(.prohibited)
    switch ProcessInfo.processInfo.environment["JX_RUN"] {
    case "capture": try CaptureProbe.main()
    case "appearance": try CaptureAppearance.main()
    case "timeline": try TimelineAcceptance.main()
    case "douyin": try DouyinAcceptance.main()
    case "wechat": try WeChatAcceptance.main()
    case "weread": try await TestReading.main()
    default: exit(3)
    }
  }
}
