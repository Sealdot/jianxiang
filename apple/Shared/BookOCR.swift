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

    struct Unavailable: LocalizedError {
        var errorDescription: String? {
            "Text recognition is temporarily unavailable. Check free storage and retry. Your original is safe."
        }
    }

    static func read(_ url: URL) -> Recognition {
        (try? readSource(url)) ?? .failed
    }

    static func readSource(_ url: URL) throws -> Recognition {
        guard let image = thumbnail(url, maxPixels: 2600) else { return .failed }
        return try readImage(image)
    }

    // Vision may fail to load a compute operation for the default revision,
    // even after another page worked. Retry once on device. Empty results
    // are valid and must not trigger retries or external requests.
    static func readImage(_ image: CGImage, perform: (VNRecognizeTextRequest, CGImage) throws -> Void = {
        try VNImageRequestHandler(cgImage: $1).perform([$0])
    }) throws -> Recognition {
        let primary = VNRecognizeTextRequest()
        let request: VNRecognizeTextRequest
        do {
            configure(primary)
            try perform(primary, image)
            request = primary
        } catch {
            try Task.checkCancellation()
            let fallback = VNRecognizeTextRequestRevision2
            guard primary.revision != fallback, VNRecognizeTextRequest.supportedRevisions.contains(fallback) else {
                throw Unavailable()
            }
            let alternate = VNRecognizeTextRequest()
            alternate.revision = fallback
            configure(alternate)
            do { try perform(alternate, image) }
            catch { throw Unavailable() }
            request = alternate
        }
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
        }?.0.trimmingCharacters(in: CharacterSet(charactersIn: "《》〈〉"))
        return Recognition(status: "done", text: lines.map { $0.0 }.joined(separator: "\n"), candidate: candidate)
    }

    private static func configure(_ request: VNRecognizeTextRequest) {
        request.recognitionLevel = .accurate
        // Keep the multilingual recognizer used for existing book scans.
        // This is independent of the app's English interface.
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
    }
}
