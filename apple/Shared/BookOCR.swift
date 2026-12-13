import Foundation
import ImageIO
import Vision
import CoreML

enum BookOCR {
    static func thumbnail(_ url: URL, maxPixels: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                         kCGImageSourceCreateThumbnailWithTransform: true,
                                         kCGImageSourceThumbnailMaxPixelSize: maxPixels]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    static func read(_ url: URL) -> Recognition {
        guard let image = thumbnail(url, maxPixels: 2600) else { return .failed }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
        request.usesLanguageCorrection = true
        request.preferBackgroundProcessing = true
        #if os(macOS) || targetEnvironment(simulator)
        // Prefer the CPU for background desktop and simulator work when Vision offers it.
        if #available(macOS 14, iOS 17, *), let devices = try? request.supportedComputeStageDevices {
            for (stage, choices) in devices {
                if let cpu = choices.first(where: { if case .cpu = $0 { return true }; return false }) {
                    request.setComputeDevice(cpu, for: stage)
                }
            }
        }
        #endif
        do {
            try VNImageRequestHandler(cgImage: image).perform([request])
            let lines = (request.results ?? []).compactMap { observation -> (String, CGRect)? in
                guard let text = observation.topCandidates(1).first?.string else { return nil }
                return (text, observation.boundingBox)
            }
            guard !lines.isEmpty else { return .failed }
            let eligible = lines.prefix(30).filter { text, _ in
                (2...80).contains(text.count) && text.rangeOfCharacter(from: .letters) != nil
                    && !text.contains("://") && !["\u{76EE}\u{9304}", "\u{76EE}\u{5F55}", "\u{5C0F}\u{5F15}", "\u{8FD4}\u{56DE}"].contains(text)
            }
            let candidate = eligible.max { lhs, rhs in
                func score(_ line: (String, CGRect)) -> CGFloat {
                    line.1.height * (0.8 + 0.2 * line.1.midY)
                        * (line.0.count <= 25 ? 1 : 0.55)
                }
                return score(lhs) < score(rhs)
            }?.0.trimmingCharacters(in: CharacterSet(charactersIn: "\u{300A}\u{300B}\u{3008}\u{3009}"))
            return Recognition(status: "done", text: lines.map { $0.0 }.joined(separator: "\n"), candidate: candidate)
        } catch { return .failed }
    }
}
