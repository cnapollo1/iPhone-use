import CoreGraphics
import CoreVideo
import Foundation

/// Closed-loop AssistiveTouch pointer positioning ported from MirrorUE's
/// Bluetooth HID backend. iOS 16's relative pointer acceleration cannot be
/// measured reliably by a fixed gain curve; instead we observe the pointer
/// blob in the live USB capture and steer it until it reaches the target.
///
/// All methods run on DeviceInput's serial queue.
final class VisualPointerTracker {
    typealias FrameSnapshot = (buffer: CVPixelBuffer, generation: UInt64)

    private let snapshotProvider: () -> FrameSnapshot?
    private let sendRelative: (_ dx: Int, _ dy: Int) -> Void
    private let verbose: Bool

    private var referenceFrame: VisualPointerFrame?
    private var referenceCorner: CGPoint?
    private var pointerCenter: CGPoint?
    private var pointerCenterFresh = false
    private var pointerNeedsSeed = false
    private var pxPerCount: Double = 2.8
    private var fastPxPerCount: Double = 4.6
    private let maximumMoveCounts = 96
    private var cachedSnapshot: (generation: UInt64, frame: VisualPointerFrame)?
    private var frameWidth: Int = 0
    private var frameHeight: Int = 0

    private let pointerTolerance: CGFloat = 16
    private let referenceInvalidThreshold = 30_000
    private let ghostIgnoreRadius: CGFloat = 170
    private let minimumReferenceDistance: CGFloat = 180

    init(
        snapshotProvider: @escaping () -> FrameSnapshot?,
        sendRelative: @escaping (_ dx: Int, _ dy: Int) -> Void,
        verbose: Bool = ProcessInfo.processInfo.environment["IPHONE_USE_POINTER_TRACE"] == "1"
    ) {
        self.snapshotProvider = snapshotProvider
        self.sendRelative = sendRelative
        self.verbose = verbose
    }

    var hasFrame: Bool { frameWidth > 0 && frameHeight > 0 }

    func reset() {
        referenceFrame = nil
        referenceCorner = nil
        pointerCenter = nil
        pointerCenterFresh = false
        pointerNeedsSeed = false
        cachedSnapshot = nil
    }

    private func snapshot() -> VisualPointerFrame? {
        guard let current = snapshotProvider() else { return nil }
        if let cached = cachedSnapshot, cached.generation == current.generation {
            return cached.frame
        }
        guard let frame = VisualPointerFrame(pixelBuffer: current.buffer) else { return nil }
        cachedSnapshot = (current.generation, frame)
        frameWidth = frame.sourceWidth
        frameHeight = frame.sourceHeight
        return frame
    }

    private func currentGeneration() -> UInt64? {
        snapshotProvider()?.generation
    }

    private func targetPoint(x: Double, y: Double, frame: VisualPointerFrame) -> CGPoint {
        let nx = min(1.0, max(0.0, x))
        let ny = min(1.0, max(0.0, y))
        return CGPoint(x: nx * Double(frame.sourceWidth), y: ny * Double(frame.sourceHeight))
    }

    private func locateAgainstReference(_ frame: VisualPointerFrame, predicted: CGPoint?) -> CGPoint? {
        guard let reference = referenceFrame, let corner = referenceCorner else { return nil }
        guard let diff = frame.diff(against: reference) else { return nil }
        var blobs = diff.blobs
        blobs.removeAll {
            hypot($0.center.x - corner.x, $0.center.y - corner.y) <= ghostIgnoreRadius
        }
        if verbose {
            let summary = blobs.map {
                "(\(Int($0.center.x)),\(Int($0.center.y))) a\($0.area) \($0.width)x\($0.height) f\(String(format: "%.2f", $0.fill))"
            }.joined(separator: " ")
            fputs("VisualPointer trace: blobs=\(blobs.count) changed=\(diff.changedPixels) [\(summary)]\n", stderr)
        }
        if blobs.isEmpty { return nil }
        if let predicted {
            var best: VisualPointerFrame.Blob?
            var bestDistance = CGFloat.greatestFiniteMagnitude
            for blob in blobs {
                let distance = hypot(blob.center.x - predicted.x, blob.center.y - predicted.y)
                if distance < bestDistance {
                    bestDistance = distance
                    best = blob
                }
            }
            return best?.center
        }
        var best: VisualPointerFrame.Blob?
        var bestScore = -Double.greatestFiniteMagnitude
        for blob in blobs {
            let score = Double(blob.area) * blob.fill
            if score > bestScore {
                bestScore = score
                best = blob
            }
        }
        return best?.center
    }

    private func ensureReference(target: CGPoint) -> Bool {
        guard let current = snapshot() else { return false }
        if let reference = referenceFrame, let corner = referenceCorner,
           reference.sourceWidth == current.sourceWidth,
           reference.sourceHeight == current.sourceHeight,
           let diff = current.diff(against: reference),
           diff.changedPixels <= referenceInvalidThreshold,
           hypot(corner.x - target.x, corner.y - target.y) >= minimumReferenceDistance {
            return true
        }
        let reuseDistance = max(minimumReferenceDistance, ghostIgnoreRadius + 50)
        if pointerCenterFresh, let center = pointerCenter,
           hypot(center.x - target.x, center.y - target.y) >= reuseDistance {
            referenceFrame = current
            referenceCorner = center
            pointerNeedsSeed = true
            if verbose {
                fputs(
                    "VisualPointer trace: reused screen frame as reference at pointer "
                        + "(\(Int(center.x)),\(Int(center.y)))\n",
                    stderr
                )
            }
            return true
        }
        let sw = CGFloat(current.sourceWidth)
        let sh = CGFloat(current.sourceHeight)
        let corners = [
            CGPoint(x: 0, y: 0),
            CGPoint(x: sw, y: 0),
            CGPoint(x: 0, y: sh),
            CGPoint(x: sw, y: sh),
        ]
        guard let corner = corners.max(by: {
            hypot($0.x - target.x, $0.y - target.y) < hypot($1.x - target.x, $1.y - target.y)
        }) else { return false }
        let sx: Int = corner.x <= 0 ? -1 : 1
        let sy: Int = corner.y <= 0 ? -1 : 1
        for _ in 0..<10 {
            sendRelative(sx * 127, sy * 127)
            usleep(10_000)
        }
        usleep(140_000)
        guard let fresh = snapshot() else { return false }
        referenceFrame = fresh
        referenceCorner = corner
        pointerCenter = corner
        pointerCenterFresh = true
        pointerNeedsSeed = true
        if verbose {
            fputs("VisualPointer trace: pointer parked at corner (\(Int(corner.x)),\(Int(corner.y)))\n", stderr)
        }
        return true
    }

    private func seedPointer(toward target: CGPoint, fromCorner: Bool) -> (VisualPointerFrame, CGPoint)? {
        let sx: Int
        let sy: Int
        if fromCorner, let corner = referenceCorner {
            let sw = referenceFrame.map { CGFloat($0.sourceWidth) } ?? 0
            let sh = referenceFrame.map { CGFloat($0.sourceHeight) } ?? 0
            sx = corner.x < sw / 2 ? 1 : -1
            sy = corner.y < sh / 2 ? 1 : -1
        } else {
            let base = pointerCenter ?? target
            sx = target.x >= base.x ? 1 : -1
            sy = target.y >= base.y ? 1 : -1
        }
        let seedDistance = ghostIgnoreRadius + 60
        let counts = fromCorner
            ? min(127, max(58, Int((seedDistance / max(pxPerCount, 1.1)).rounded(.up))))
            : 22
        let attempts: [(Int, Int)] = fromCorner
            ? [(sx * counts, sy * counts), (sx * (counts + 25), sy * (counts + 20))]
            : [(sx * 22, sy * 22), (sx * 40, sy * 40), (-sx * 22, -sy * 22), (sx * 22, -sy * 22)]
        for (dx, dy) in attempts {
            guard dx != 0 || dy != 0 else { continue }
            let base = fromCorner ? (referenceCorner ?? target) : (pointerCenter ?? target)
            sendRelative(dx, dy)
            let predicted = CGPoint(
                x: base.x + Double(dx) * fastPxPerCount,
                y: base.y + Double(dy) * fastPxPerCount
            )
            if let moved = pollAgainstReference(predicted: predicted, previous: nil, timeoutSeconds: 0.55) {
                pointerCenter = moved.1
                pointerCenterFresh = true
                if verbose {
                    fputs("VisualPointer trace: seeded pointer at (\(Int(moved.1.x)),\(Int(moved.1.y)))\n", stderr)
                }
                return moved
            }
        }
        return nil
    }

    private func pollAgainstReference(
        predicted: CGPoint?,
        previous: CGPoint?,
        timeoutSeconds: Double = 0.45
    ) -> (VisualPointerFrame, CGPoint)? {
        let deadline = CFAbsoluteTimeGetCurrent() + timeoutSeconds
        var fallback: (VisualPointerFrame, CGPoint)?
        var movedFallback: (VisualPointerFrame, CGPoint)?
        var lastGeneration: UInt64?
        while CFAbsoluteTimeGetCurrent() < deadline {
            let generation = currentGeneration()
            if generation == lastGeneration {
                usleep(3_000)
                continue
            }
            lastGeneration = generation
            guard let frame = snapshot() else { usleep(4_000); continue }
            guard let center = locateAgainstReference(frame, predicted: predicted ?? fallback?.1) else {
                usleep(6_000)
                continue
            }
            if let previous {
                let mx = center.x - previous.x
                let my = center.y - previous.y
                let distance = hypot(mx, my)
                if distance < 1.2 {
                    usleep(6_000)
                    continue
                }
                if let predicted {
                    let wx = predicted.x - previous.x
                    let wy = predicted.y - previous.y
                    let wantLength = hypot(wx, wy)
                    if wantLength > 0.5 {
                        if mx * wx + my * wy < 0 {
                            usleep(6_000)
                            continue
                        }
                        if distance > wantLength * 3.5 + 60 {
                            movedFallback = (frame, center)
                            usleep(6_000)
                            continue
                        }
                    }
                }
                return (frame, center)
            }
            fallback = (frame, center)
            usleep(20_000)
            if let frame2 = snapshot(),
               let center2 = locateAgainstReference(frame2, predicted: center),
               hypot(center2.x - center.x, center2.y - center.y) <= 3 {
                return (frame2, center2)
            }
            return fallback
        }
        return movedFallback ?? fallback
    }

    /// Moves the pointer to normalized screen coordinates using live frame
    /// feedback. Returns false if no frame/pointer is visible.
    func position(x: Double, y: Double, isReady: () -> Bool = { true }) -> Bool {
        guard isReady() else { return false }
        guard let initial = snapshot() else { return false }
        if let reference = referenceFrame,
           (reference.sourceWidth != initial.sourceWidth || reference.sourceHeight != initial.sourceHeight) {
            referenceFrame = nil
            referenceCorner = nil
            pointerCenter = nil
            pointerCenterFresh = false
            pointerNeedsSeed = false
        }
        let requestedX = min(1.0, max(0.0, x))
        let requestedY = min(1.0, max(0.0, y))
        let marginX = min(0.45, 44.0 / Double(max(1, initial.sourceWidth)))
        let marginY = min(0.45, 44.0 / Double(max(1, initial.sourceHeight)))
        let clampedX = min(1.0 - marginX, max(marginX, requestedX))
        let clampedY = min(1.0 - marginY, max(marginY, requestedY))
        let edgeDx = requestedX < marginX ? -60 : (requestedX > 1.0 - marginX ? 60 : 0)
        let edgeDy = requestedY < marginY ? -60 : (requestedY > 1.0 - marginY ? 60 : 0)
        let initialTarget = targetPoint(x: clampedX, y: clampedY, frame: initial)
        guard ensureReference(target: initialTarget) else { return false }
        let frame0 = snapshot() ?? initial
        var frame = frame0
        let target0 = targetPoint(x: clampedX, y: clampedY, frame: frame)
        var center: CGPoint
        if !pointerNeedsSeed, let located = locateAgainstReference(frame, predicted: pointerCenter) {
            center = located
            pointerCenter = located
            pointerCenterFresh = true
        } else {
            guard let seeded = seedPointer(toward: target0, fromCorner: pointerNeedsSeed) else {
                if verbose {
                    fputs("VisualPointer: pointer not visible — enable AssistiveTouch and keep the iPhone unlocked\n", stderr)
                }
                return false
            }
            frame = seeded.0
            center = seeded.1
            pointerNeedsSeed = false
        }

        var iterations = 0
        while iterations < 24 {
            guard isReady() else { return false }
            let target = targetPoint(x: clampedX, y: clampedY, frame: frame)
            let dx = target.x - center.x
            let dy = target.y - center.y
            if hypot(dx, dy) <= pointerTolerance {
                pointerCenter = center
                pointerCenterFresh = true
                if verbose {
                    fputs("VisualPointer: at target in \(iterations) step(s) (\(Int(center.x)),\(Int(center.y)))\n", stderr)
                }
                finishEdgePush(edgeDx, edgeDy, x: requestedX, y: requestedY, frame: frame)
                return true
            }
            let useFast = hypot(dx, dy) / fastPxPerCount >= 24
            let gain = useFast ? fastPxPerCount : pxPerCount
            var cx = Int((dx / gain).rounded())
            var cy = Int((dy / gain).rounded())
            if abs(dx) > 5 && cx == 0 { cx = dx > 0 ? 1 : -1 }
            if abs(dy) > 5 && cy == 0 { cy = dy > 0 ? 1 : -1 }
            cx = max(-maximumMoveCounts, min(maximumMoveCounts, cx))
            cy = max(-maximumMoveCounts, min(maximumMoveCounts, cy))
            if cx == 0 && cy == 0 { break }

            let previous = center
            sendRelative(cx, cy)
            let predicted = CGPoint(
                x: previous.x + Double(cx) * gain,
                y: previous.y + Double(cy) * gain
            )
            guard let moved = pollAgainstReference(predicted: predicted, previous: previous) else {
                let miss = hypot(target.x - predicted.x, target.y - predicted.y)
                if miss <= max(pointerTolerance * 2.0, 30) {
                    pointerCenter = predicted
                    pointerCenterFresh = true
                    finishEdgePush(edgeDx, edgeDy, x: requestedX, y: requestedY, frame: frame)
                    return true
                }
                if verbose {
                    fputs("VisualPointer: pointer lost after move \(cx),\(cy)\n", stderr)
                }
                return false
            }
            let obsDx = moved.1.x - previous.x
            let obsDy = moved.1.y - previous.y
            let denom = Double(cx * cx + cy * cy)
            if denom > 0 {
                let measured = (obsDx * Double(cx) + obsDy * Double(cy)) / denom
                if measured > 0.4 {
                    let clamped = min(12.0, max(1.1, measured))
                    if hypot(Double(cx), Double(cy)) >= 24 {
                        fastPxPerCount = fastPxPerCount * 0.3 + clamped * 0.7
                    } else {
                        pxPerCount = pxPerCount * 0.3 + clamped * 0.7
                    }
                }
            }
            if verbose {
                fputs(
                    "VisualPointer trace: i=\(iterations) c=(\(Int(previous.x)),\(Int(previous.y))) "
                        + "t=(\(Int(target.x)),\(Int(target.y))) d=(\(Int(dx)),\(Int(dy))) "
                        + "cmd=(\(cx),\(cy)) est=\(String(format: "%.2f", gain)) "
                        + "-> (\(Int(moved.1.x)),\(Int(moved.1.y)))\n",
                    stderr
                )
            }
            frame = moved.0
            center = moved.1
            pointerCenter = moved.1
            pointerCenterFresh = true
            iterations += 1
        }
        let finalTarget = targetPoint(x: clampedX, y: clampedY, frame: frame)
        if hypot(finalTarget.x - center.x, finalTarget.y - center.y) <= pointerTolerance * 1.6 {
            pointerCenter = center
            pointerCenterFresh = true
            finishEdgePush(edgeDx, edgeDy, x: requestedX, y: requestedY, frame: frame)
            return true
        }
        if verbose {
            fputs("VisualPointer: did not converge (last \(Int(center.x)),\(Int(center.y)))\n", stderr)
        }
        return false
    }

    /// After positioning near an edge, push the pointer the remaining distance
    /// to the edge. The clipped pointer blob cannot be tracked at the edge, but
    /// edge-start gestures (Home / App Switcher / Control Center) need it there.
    private func finishEdgePush(
        _ edgeDx: Int, _ edgeDy: Int, x: Double, y: Double, frame: VisualPointerFrame
    ) {
        guard edgeDx != 0 || edgeDy != 0 else { return }
        sendRelative(edgeDx, edgeDy)
        usleep(25_000)
        pointerCenter = CGPoint(x: x * Double(frame.sourceWidth), y: y * Double(frame.sourceHeight))
        pointerCenterFresh = false
    }

    /// Open-loop relative drag after the pointer has been positioned and the
    /// mouse button is held. Scrolling changes the screen under the pointer,
    /// so drag steps follow the interpolated target without frame polling.
    @discardableResult
    func dragMove(x: Double, y: Double) -> Bool {
        guard frameWidth > 0, frameHeight > 0 else { return false }
        guard var estimated = pointerCenter else { return false }
        let target = CGPoint(
            x: min(1.0, max(0.0, x)) * Double(frameWidth),
            y: min(1.0, max(0.0, y)) * Double(frameHeight)
        )
        let gain = max(2.2, min(fastPxPerCount, 6.0))
        let initialDistance = hypot(target.x - estimated.x, target.y - estimated.y)
        let maxSteps = initialDistance > 160 ? 4 : 1
        var steps = 0
        while steps < maxSteps {
            let dx = target.x - estimated.x
            let dy = target.y - estimated.y
            if hypot(dx, dy) <= 8 { break }
            var cx = Int((dx / gain).rounded())
            var cy = Int((dy / gain).rounded())
            if abs(dx) > 3 && cx == 0 { cx = dx > 0 ? 1 : -1 }
            if abs(dy) > 3 && cy == 0 { cy = dy > 0 ? 1 : -1 }
            cx = max(-24, min(24, cx))
            cy = max(-24, min(24, cy))
            if cx == 0 && cy == 0 { break }
            sendRelative(cx, cy)
            estimated.x += Double(cx) * gain
            estimated.y += Double(cy) * gain
            steps += 1
            if steps < maxSteps { usleep(6_000) }
        }
        pointerCenter = estimated
        pointerCenterFresh = false
        return true
    }

    func finishDrag() {
        pointerCenterFresh = false
    }

    /// Used by the recalibration button: verify the pointer is visible and can
    /// be positioned without any stored gain curve.
    func verify(isReady: () -> Bool) -> Bool {
        position(x: 0.5, y: 0.5, isReady: isReady)
    }
}
