import CoreGraphics
import Foundation
import Vision

/// Estimates the vertical travel between two captured viewports when the
/// structural matcher needs a recovery prior. The implementation follows
/// Snapzy's recovery-only strategy: sample several central bands, reject large
/// horizontal movement, and only return a delta corroborated by at least two
/// bands. Normal stitching still decides whether the frame is safe to append.
enum ScrollCaptureVisionAlignment {
    static func verticalDelta(
        previous: CGImage,
        current: CGImage,
        expected: Int? = nil
    ) -> Int? {
        guard previous.width == current.width,
              previous.height == current.height,
              previous.height >= 96
        else {
            return nil
        }

        let height = previous.height
        let width = previous.width
        let bandHeight = max(96, Int(Double(height) * 0.48))
        let margin = min((height - bandHeight) / 4, Int(Double(height) * 0.04))
        let starts = Set([margin, (height - bandHeight) / 2, height - bandHeight - margin])
        guard starts.count >= 2 else { return nil }
        var estimates: [Int] = []
        for start in starts.sorted() {
            guard let previousBand = previous.cropping(
                to: CGRect(x: 0, y: start, width: width, height: bandHeight)
            ),
            let currentBand = current.cropping(
                to: CGRect(x: 0, y: start, width: width, height: bandHeight)
            ) else {
                continue
            }
            if let estimate = translation(
                previous: previousBand,
                current: currentBand,
                fullHeight: height
            ) {
                estimates.append(estimate)
            }
        }
        guard estimates.count >= 2 else { return nil }

        if let expected {
            let compatible = estimates.filter {
                abs($0 - expected) <= max(20, abs(expected) / 5)
            }
            guard compatible.count >= 2 else { return nil }
            return compatible.sorted()[compatible.count / 2]
        }

        let sorted = estimates.sorted()
        let median = sorted[sorted.count / 2]
        let agreeing = estimates.filter {
            abs($0 - median) <= max(8, Int(Double(abs(median)) * 0.1))
        }
        guard agreeing.count >= 2 else { return nil }
        return agreeing.sorted()[agreeing.count / 2]
    }

    private static func translation(
        previous: CGImage,
        current: CGImage,
        fullHeight: Int
    ) -> Int? {
        let request = VNTranslationalImageRegistrationRequest(
            targetedCGImage: current,
            options: [:],
            completionHandler: nil
        )
        let handler = VNSequenceRequestHandler()
        do {
            try handler.perform([request], on: previous)
        } catch {
            if ProcessInfo.processInfo.environment["ETCH_SCROLL_DEBUG"] == "1" {
                NSLog("Etch Vision alignment failed: %@", error.localizedDescription)
            }
            return nil
        }
        guard let observation = request.results?
            .first as? VNImageTranslationAlignmentObservation
        else {
            if ProcessInfo.processInfo.environment["ETCH_SCROLL_DEBUG"] == "1" {
                NSLog("Etch Vision alignment returned no observation")
            }
            return nil
        }

        let transform = observation.alignmentTransform
        // Vision reports an upward image translation as negative when scrolling down.
        let vertical = -transform.ty
        let horizontal = abs(transform.tx)
        if ProcessInfo.processInfo.environment["ETCH_SCROLL_DEBUG"] == "1" {
            NSLog("Etch Vision translation tx=%f ty=%f", transform.tx, transform.ty)
        }
        guard vertical.isFinite, horizontal.isFinite, abs(vertical) >= 4 else {
            return nil
        }
        guard horizontal <= max(8, CGFloat(previous.width) * 0.025) else {
            return nil
        }
        guard abs(vertical.rounded()) <= CGFloat(fullHeight - 16) else { return nil }
        return Int(vertical.rounded())
    }
}
