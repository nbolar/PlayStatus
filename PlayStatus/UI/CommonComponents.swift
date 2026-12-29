import SwiftUI
import AppKit
import AVFoundation

// MARK: - Artwork

private struct ArtworkMotionModifier: ViewModifier {
    let isEnabled: Bool
    let seed: String
    let style: ArtworkMotionStyle
    let isPlaying: Bool
    let hasAnimatedStream: Bool
    let tint: Color
    let artworkImage: NSImage?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var hovering = false
    @State private var pointerLocation: CGPoint = .zero
    @State private var viewSize: CGSize = .zero
    /// Ramps 0→1 shortly after mount and scales every pointer-driven transform, so a
    /// freshly mounted artwork never snaps straight into a full parallax pose.
    @State private var motionEngagement: Double = 0
    /// Where the pointer was first seen while not hovering. Parallax engages only once
    /// the pointer moves meaningfully away from this point — presence alone is not
    /// intent, and the artwork often arrives under a cursor that never moved.
    @State private var hoverEntryAnchor: CGPoint?
    @State private var filmDriftPhase = false
    /// Full turns of the disc, animated by CoreAnimation rather than recomputed per
    /// frame. A `TimelineView` here used to redraw the overlay 60×/s, and each of those
    /// redraws landed outside whatever animation transaction was in flight — so during
    /// a settings pane transition the disc painted at the pane's *target* position and
    /// opacity while everything around it interpolated, and it appeared to teleport in
    /// fully opaque. One animated value keeps the overlay an ordinary participant in
    /// ancestor transitions (and stops three settings tiles re-rendering continuously).
    @State private var vinylTurns: Double = 0
    /// Where `vinylTurns` stood when the current spin animation was started, and when
    /// it started. The spin is linear, so these two reproduce the exact presentation
    /// angle at any moment — which is what lets the disc stop where it visually is.
    @State private var vinylSpinAnchorTurns: Double = 0
    @State private var vinylSpinStartDate: Date? = nil
    @State private var wasVinylSpinning = false

    private let vinylRotationDuration: Double = 12.0
    private let filmDriftDuration: Double = 7.6

    private var parallaxEnabled: Bool {
        isEnabled && style == .parallaxByPointer && !reduceMotion
    }

    private var shouldSpinVinyl: Bool {
        isEnabled &&
            style == .vinylSpin &&
            isPlaying &&
            !hasAnimatedStream &&
            !reduceMotion
    }

    private var shouldAnimateFilmDrift: Bool {
        isEnabled &&
            style == .filmGrainDrift &&
            isPlaying &&
            !reduceMotion
    }

    private var filmGrainOpacity: Double {
        let base: Double
        if reduceMotion {
            base = 0.08
        } else if isPlaying {
            base = 0.17
        } else {
            base = 0.11
        }
        return hasAnimatedStream ? (base * 0.58) : base
    }

    private var filmDriftOffsetPrimary: CGSize {
        guard shouldAnimateFilmDrift else { return .zero }
        let amplitude: CGFloat = hasAnimatedStream ? 6 : 12
        let x = filmDriftPhase ? amplitude : -amplitude
        let y = filmDriftPhase ? (-amplitude * 0.72) : (amplitude * 0.72)
        return CGSize(width: x, height: y)
    }

    private var filmDriftOffsetSecondary: CGSize {
        let primary = filmDriftOffsetPrimary
        return CGSize(width: -primary.width * 0.62, height: primary.height * 0.48)
    }

    private var centeredPointerX: CGFloat {
        guard viewSize.width > 0 else { return 0 }
        return (pointerLocation.x / viewSize.width) - 0.5
    }

    private var centeredPointerY: CGFloat {
        guard viewSize.height > 0 else { return 0 }
        return (pointerLocation.y / viewSize.height) - 0.5
    }

    private var parallaxScale: CGFloat {
        guard parallaxEnabled, hovering else { return 1.0 }
        return 1.0 + (0.018 * motionEngagement)
    }

    private var parallaxOffset: CGSize {
        guard parallaxEnabled else { return .zero }
        let x = centeredPointerX * 14 * motionEngagement
        let y = centeredPointerY * 12 * motionEngagement
        return CGSize(width: x, height: y)
    }

    private var parallaxTiltX: Double {
        guard parallaxEnabled else { return 0 }
        return Double(-centeredPointerY * 9) * motionEngagement
    }

    private var parallaxTiltY: Double {
        guard parallaxEnabled else { return 0 }
        return Double(centeredPointerX * 11) * motionEngagement
    }

    private var filmDriftScale: CGFloat {
        guard shouldAnimateFilmDrift else { return 1.0 }
        return filmDriftPhase ? 1.06 : 1.0
    }

    private var filmDriftAnimation: Animation {
        .linear(duration: filmDriftDuration).repeatForever(autoreverses: true)
    }

    /// Deliberately free of any dependency on the measured `viewSize`. The disc used to
    /// wait on that state, which is written from a background `GeometryReader` during
    /// `onAppear` and therefore only lands on a *later* render pass — so on a fresh
    /// mount the overlay did not exist for the frames a containing transition was
    /// sliding through, and could only appear afterwards, already at rest. The disc now
    /// takes its size from layout instead, and is present from the very first frame.
    private var shouldShowVinylOverlay: Bool {
        style == .vinylSpin && isEnabled && !hasAnimatedStream
    }

    private var shouldShowFilmOverlay: Bool {
        style == .filmGrainDrift && isEnabled
    }

    func body(content: Content) -> some View {
        interactiveMotionContent(content)
            .onContinuousHover { phase in
                switch phase {
                case .active(let location):
                    if hovering {
                        pointerLocation = location
                    } else if let anchor = hoverEntryAnchor {
                        // Engage only on deliberate movement. The artwork frequently
                        // arrives *under* a stationary cursor — the popover opening, or
                        // a mode morph landing the hero beneath the pointer — and
                        // engaging parallax on mere presence made it lurch toward the
                        // cursor the moment it settled.
                        if hypot(location.x - anchor.x, location.y - anchor.y) > 5 {
                            hovering = true
                            pointerLocation = location
                        }
                    } else {
                        hoverEntryAnchor = location
                    }
                case .ended:
                    hovering = false
                    hoverEntryAnchor = nil
                    pointerLocation = CGPoint(x: viewSize.width / 2, y: viewSize.height / 2)
                }
            }
            .onAppear {
                if pointerLocation == .zero {
                    pointerLocation = CGPoint(x: viewSize.width / 2, y: viewSize.height / 2)
                }
                synchronizeAnimationState(allowVinylSettle: false)
                withAnimation(.easeOut(duration: 0.5).delay(0.15)) {
                    motionEngagement = 1
                }
            }
            .onDisappear {
                stopVinylMotion(allowSettle: false)
            }
            .onChange(of: style) { _, _ in
                if style == .vinylSpin, vinylSpinStartDate == nil {
                    vinylSpinStartDate = Date()
                    wasVinylSpinning = true
                }
                synchronizeAnimationState(allowVinylSettle: false)
            }
            .onChange(of: isEnabled) { _, enabled in
                if !enabled {
                    hovering = false
                }
                synchronizeAnimationState(allowVinylSettle: false)
            }
            .onChange(of: isPlaying) { _, _ in
                synchronizeAnimationState(allowVinylSettle: true)
            }
            .onChange(of: hasAnimatedStream) { _, _ in
                synchronizeAnimationState(allowVinylSettle: true)
            }
            .onChange(of: reduceMotion) { _, _ in
                synchronizeAnimationState(allowVinylSettle: false)
            }
            .onChange(of: shouldSpinVinyl) { _, shouldSpin in
                if shouldSpin {
                    if vinylSpinStartDate == nil {
                        vinylSpinStartDate = Date()
                    }
                    wasVinylSpinning = true
                } else {
                    stopVinylMotion(allowSettle: true)
                }
            }
    }

    private func interactiveMotionContent(_ content: Content) -> some View {
        content
            // The record replaces the cover rather than sitting on it. Hiding it here takes
            // the cover's square hairline, bloom and shadow with it.
            .opacity(shouldShowVinylOverlay ? 0 : 1)
            .background(ArtworkSizeReader(size: $viewSize))
            .scaleEffect(parallaxScale)
            .offset(x: parallaxOffset.width, y: parallaxOffset.height)
            .rotation3DEffect(.degrees(parallaxTiltX), axis: (x: 1, y: 0, z: 0))
            .rotation3DEffect(.degrees(parallaxTiltY), axis: (x: 0, y: 1, z: 0))
            .overlay { vinylOverlay }
            .overlay { filmOverlay }
            // The overlays are gated on a measured size, so on a fresh mount they
            // arrive a frame or more after the view itself — too late to ride any
            // transition the surrounding container is running. They carry their own
            // fade so they never snap in at full strength.
            .animation(.easeOut(duration: 0.28), value: shouldShowVinylOverlay)
            .animation(.easeOut(duration: 0.28), value: shouldShowFilmOverlay)
            .animation(
                .interactiveSpring(response: 0.28, dampingFraction: 0.84, blendDuration: 0.1),
                value: pointerLocation
            )
            .animation(
                .spring(response: 0.26, dampingFraction: 0.80, blendDuration: 0.1),
                value: hovering
            )
            .animation(filmDriftAnimation, value: filmDriftPhase)
    }

    @ViewBuilder
    private var vinylOverlay: some View {
        if shouldShowVinylOverlay {
            GeometryReader { proxy in
                let side = max(0, min(proxy.size.width, proxy.size.height))
                if side > 1 {
                    VinylRecordView(
                        artworkSide: side,
                        tint: tint,
                        artworkImage: artworkImage,
                        shouldSpinVinyl: shouldSpinVinyl,
                        rotationTurns: vinylTurns
                    )
                    .frame(width: proxy.size.width, height: proxy.size.height)
                }
            }
            .transition(.opacity)
        }
    }

    @ViewBuilder
    private var filmOverlay: some View {
        if shouldShowFilmOverlay {
            FilmGrainDriftOverlay(
                filmDriftScale: filmDriftScale,
                filmDriftOffsetPrimary: filmDriftOffsetPrimary,
                filmDriftOffsetSecondary: filmDriftOffsetSecondary,
                filmGrainOpacity: filmGrainOpacity,
                filmDriftPhase: filmDriftPhase,
                reduceMotion: reduceMotion
            )
            .transition(.opacity)
        }
    }

    private func synchronizeAnimationState(allowVinylSettle: Bool) {
        if shouldSpinVinyl {
            startVinylMotion()
        } else {
            stopVinylMotion(allowSettle: allowVinylSettle)
        }

        if shouldAnimateFilmDrift {
            filmDriftPhase = true
        } else {
            filmDriftPhase = false
        }
    }

    private func startVinylMotion() {
        guard vinylSpinStartDate == nil else { return }
        vinylSpinAnchorTurns = vinylTurns
        vinylSpinStartDate = Date()
        wasVinylSpinning = true
        // One turn, repeated forever: the value restarts each cycle, so the angle is
        // continuous modulo a full rotation and never accumulates unbounded.
        withAnimation(.linear(duration: vinylRotationDuration).repeatForever(autoreverses: false)) {
            vinylTurns = vinylSpinAnchorTurns + 1
        }
    }

    private func stopVinylMotion(allowSettle: Bool) {
        let settled = currentVinylTurns()
        vinylSpinStartDate = nil

        // Cancelling a `repeatForever` animation means writing the value with
        // animation explicitly off; anything less leaves the repeat running.
        var halt = Transaction()
        halt.animation = nil
        halt.disablesAnimations = true
        withTransaction(halt) {
            vinylTurns = settled
        }

        if wasVinylSpinning && allowSettle {
            withAnimation(.easeOut(duration: 0.85)) {
                vinylTurns = settled + 0.08
            }
        }
        wasVinylSpinning = false
    }

    /// The angle the disc is actually showing right now. The spin animation is linear
    /// and repeats every turn, so elapsed time gives the presentation value exactly.
    private func currentVinylTurns() -> Double {
        guard let startDate = vinylSpinStartDate else { return vinylTurns }
        let elapsed = max(0, Date().timeIntervalSince(startDate))
        let progress = (elapsed / vinylRotationDuration).truncatingRemainder(dividingBy: 1)
        return vinylSpinAnchorTurns + progress
    }
}

private struct ArtworkSizeReader: View {
    @Binding var size: CGSize

    var body: some View {
        GeometryReader { geo in
            Color.clear
                .onAppear { size = geo.size }
                .onChange(of: geo.size) { _, newSize in
                    size = newSize
                }
        }
    }
}

/// A free-standing record: just the disc on a round shadow, with whatever is behind it
/// showing in the corners. Shared with the mode morph so the disc is what travels.
struct VinylRecordView: View {
    let artworkSide: CGFloat
    let tint: Color
    let artworkImage: NSImage?
    let shouldSpinVinyl: Bool
    var rotationTurns: Double = 0

    private var vinylDiscDiameter: CGFloat { artworkSide * 0.98 }
    private var vinylCenterLabelDiameter: CGFloat { vinylDiscDiameter * 0.82 }
    private var vinylLabelRingWidth: CGFloat { max(1.6, vinylCenterLabelDiameter * 0.055) }
    private var vinylHubHoleDiameter: CGFloat { vinylCenterLabelDiameter * 0.13 }
    private var vinylGrooveWidth: CGFloat { max(1.4, vinylDiscDiameter * 0.034) }

    var body: some View {
        ZStack {
            // The shadow hangs off this still circle rather than the disc, so the spin
            // never forces its blur to be recomputed.
            Circle()
                .fill(.black)
                .shadow(color: .black.opacity(0.34), radius: 18, x: 0, y: 10)

            ZStack {
                Circle().fill(.black)
                vinylDisc
            }
            .clipShape(Circle())
            // The screen blends composite straight into the destination, so an
            // ancestor's opacity — the settings tab transition, the popover fade —
            // skips them and the disc stays fully visible while everything around
            // it fades. Grouping resolves the blends against the disc's own black
            // fill first, leaving one layer that honours inherited opacity.
            .compositingGroup()
        }
        .frame(width: vinylDiscDiameter, height: vinylDiscDiameter)
        .frame(width: artworkSide, height: artworkSide)
        .allowsHitTesting(false)
    }

    private var vinylDisc: some View {
        ZStack {
            Circle()
                .fill(
                    LinearGradient(
                        colors: [
                            Color.black.opacity(0.94),
                            Color.black.opacity(0.74),
                            Color.black.opacity(0.92)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )

            Circle()
                .stroke(.white.opacity(0.14), lineWidth: 1.1)

            Circle()
                .stroke(tint.opacity(0.18), lineWidth: 1.2)

            Circle()
                .trim(from: 0.03, to: 0.97)
                .stroke(
                    Color.black.opacity(0.38),
                    style: StrokeStyle(lineWidth: vinylGrooveWidth, lineCap: .round)
                )

            Circle()
                .trim(from: 0.08, to: 0.92)
                .stroke(
                    .white.opacity(0.08),
                    style: StrokeStyle(lineWidth: vinylGrooveWidth * 0.42, lineCap: .round)
                )

            Circle()
                .fill(.white.opacity(0.08))
                .blur(radius: vinylDiscDiameter * 0.10)
                .scaleEffect(0.72)
                .offset(x: -vinylDiscDiameter * 0.14, y: -vinylDiscDiameter * 0.14)
                .blendMode(.screen)

            labelArtwork
                .frame(width: vinylCenterLabelDiameter, height: vinylCenterLabelDiameter)
                .clipShape(Circle())
                .overlay(Circle().stroke(.white.opacity(0.26), lineWidth: 1.0))
                .overlay(
                    Circle()
                        .stroke(Color.black.opacity(0.34), lineWidth: vinylLabelRingWidth)
                )

            Circle()
                .fill(Color.black.opacity(0.92))
                .frame(width: vinylHubHoleDiameter, height: vinylHubHoleDiameter)

            Circle()
                .fill(.white.opacity(0.26))
                .frame(width: vinylHubHoleDiameter * 0.42, height: vinylHubHoleDiameter * 0.42)
        }
        .frame(width: vinylDiscDiameter, height: vinylDiscDiameter)
        .rotationEffect(.degrees(rotationTurns * 360))
        .opacity(shouldSpinVinyl ? 0.99 : 0.94)
    }

    @ViewBuilder
    private var labelArtwork: some View {
        if let artworkImage {
            Image(nsImage: artworkImage)
                .resizable()
                .interpolation(.high)
                .scaledToFill()
        } else {
            LinearGradient(
                colors: [tint.opacity(0.58), .black.opacity(0.50)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
    }
}

private struct FilmGrainDriftOverlay: View {
    let filmDriftScale: CGFloat
    let filmDriftOffsetPrimary: CGSize
    let filmDriftOffsetSecondary: CGSize
    let filmGrainOpacity: Double
    let filmDriftPhase: Bool
    let reduceMotion: Bool

    var body: some View {
        ZStack {
            Image(nsImage: FilmGrainTexture.image)
                .resizable()
                .interpolation(.none)
                .scaledToFill()
                .scaleEffect(filmDriftScale)
                .offset(filmDriftOffsetPrimary)
                .opacity(filmGrainOpacity)
                .blendMode(.overlay)

            Image(nsImage: FilmGrainTexture.image)
                .resizable()
                .interpolation(.none)
                .scaledToFill()
                .scaleEffect(filmDriftScale * 1.03)
                .offset(filmDriftOffsetSecondary)
                .opacity(filmGrainOpacity * 0.58)
                .blendMode(.softLight)

            LinearGradient(
                colors: [
                    .white.opacity(filmDriftPhase ? 0.06 : 0.03),
                    .clear,
                    .black.opacity(filmDriftPhase ? 0.05 : 0.02)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .blendMode(.overlay)
            .opacity(reduceMotion ? 0.22 : 0.34)
        }
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .allowsHitTesting(false)
    }
}

private enum FilmGrainTexture {
    static let image: NSImage = {
        let width = 192
        let height = 192
        let fallback = NSImage(size: NSSize(width: 1, height: 1))

        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: width * 4,
            bitsPerPixel: 32
        ), let bytes = bitmap.bitmapData else {
            return fallback
        }

        var state: UInt64 = 0xA24BAED4963EE407
        func nextByte(state: inout UInt64) -> UInt8 {
            state = state &* 6364136223846793005 &+ 1
            return UInt8((state >> 33) & 0xFF)
        }

        for y in 0..<height {
            for x in 0..<width {
                let index = ((y * width) + x) * 4
                let value = Int(nextByte(state: &state))
                let grain = UInt8(min(255, max(0, value + (value > 127 ? 22 : -18))))
                bytes[index] = grain
                bytes[index + 1] = grain
                bytes[index + 2] = grain
                bytes[index + 3] = 180
            }
        }

        let image = NSImage(size: NSSize(width: width, height: height))
        image.addRepresentation(bitmap)
        return image
    }()
}

private struct ArtworkTransitionFadeModifier: ViewModifier {
    let animationKey: String
    let isEnabled: Bool
    let hasContent: Bool
    let animateOnFirstAppear: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var lastAnimationKey: String = ""
    @State private var pendingFadeWhenEnabled = false
    @State private var incomingOpacity: Double = 1
    @State private var incomingScale: CGFloat = 1
    @State private var incomingBlur: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .opacity(incomingOpacity)
            .scaleEffect(incomingScale)
            .blur(radius: incomingBlur)
            .onAppear {
                if animateOnFirstAppear, hasContent {
                    lastAnimationKey = animationKey
                    if isEnabled {
                        pendingFadeWhenEnabled = false
                        runFadeIn()
                    } else {
                        pendingFadeWhenEnabled = true
                        incomingOpacity = 1
                        incomingScale = 1
                        incomingBlur = 0
                    }
                } else {
                    seedPresentationState(for: animationKey)
                }
            }
            .onChange(of: animationKey) { _, _ in
                handlePresentationChange()
            }
            .onChange(of: isEnabled) { _, enabled in
                if enabled {
                    guard pendingFadeWhenEnabled, hasContent else { return }
                    pendingFadeWhenEnabled = false
                    runFadeIn()
                    return
                }

                seedPresentationState(for: animationKey)
            }
    }

    private func seedPresentationState(for key: String) {
        lastAnimationKey = key
        pendingFadeWhenEnabled = false
        incomingOpacity = 1
        incomingScale = 1
        incomingBlur = 0
    }

    private func handlePresentationChange() {
        guard animationKey != lastAnimationKey else { return }
        lastAnimationKey = animationKey

        guard isEnabled else {
            pendingFadeWhenEnabled = hasContent
            incomingOpacity = 1
            incomingScale = 1
            incomingBlur = 0
            return
        }

        guard hasContent else {
            pendingFadeWhenEnabled = false
            incomingOpacity = 1
            incomingScale = 1
            incomingBlur = 0
            return
        }

        pendingFadeWhenEnabled = false
        runFadeIn()
    }

    private func runFadeIn() {
        let duration = reduceMotion ? 0.20 : 0.46
        let startScale: CGFloat = reduceMotion ? 1.0 : 1.018
        let startBlur: CGFloat = reduceMotion ? 0 : 8

        var reset = Transaction(animation: nil)
        reset.disablesAnimations = true
        withTransaction(reset) {
            incomingOpacity = 0
            incomingScale = startScale
            incomingBlur = startBlur
        }

        withAnimation(.easeInOut(duration: duration)) {
            incomingOpacity = 1
            incomingScale = 1
            incomingBlur = 0
        }
    }
}

struct ArtworkBackdropCrossfadeView: View {
    let image: NSImage?
    let animationKey: String
    var isEnabled: Bool = true
    var animateOnFirstAppear: Bool = false
    var maxOpacity: Double = 0.32
    var blurRadius: CGFloat = 32
    var scale: CGFloat = 1.08
    var tint: Color = .white
    var tintOpacity: Double = 0

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var lastAnimationKey: String = ""
    @State private var currentImage: NSImage?
    @State private var outgoingImage: NSImage?
    @State private var currentOpacity: Double = 0
    @State private var outgoingOpacity: Double = 0
    @State private var cleanupWorkItem: DispatchWorkItem?

    var body: some View {
        ZStack {
            if let outgoingImage {
                backdropLayer(for: outgoingImage)
                    .opacity(outgoingOpacity)
            }

            if let currentImage {
                backdropLayer(for: currentImage)
                    .opacity(currentOpacity)
            }
        }
        .onAppear {
            if animateOnFirstAppear, image != nil, isEnabled {
                lastAnimationKey = animationKey
                currentImage = image
                outgoingImage = nil
                outgoingOpacity = 0
                runEntranceFade()
            } else {
                seedPresentationState(for: animationKey, image: image)
            }
        }
        .onChange(of: animationKey) { _, _ in
            handleBackdropChange()
        }
        .onChange(of: isEnabled) { _, enabled in
            guard !enabled else { return }
            seedPresentationState(for: animationKey, image: image)
        }
        .onDisappear {
            cleanupWorkItem?.cancel()
            cleanupWorkItem = nil
        }
    }

    private var crossfadeDuration: Double {
        reduceMotion ? 0.18 : 0.62
    }

    @ViewBuilder
    private func backdropLayer(for image: NSImage) -> some View {
        Image(nsImage: image)
            .resizable()
            .interpolation(.high)
            .scaledToFill()
            .saturation(1.06)
            .scaleEffect(scale)
            .blur(radius: blurRadius)
            .overlay {
                if tintOpacity > 0 {
                    tint
                        .opacity(tintOpacity)
                        .blendMode(.screen)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
    }

    private func seedPresentationState(for key: String, image: NSImage?) {
        cleanupWorkItem?.cancel()
        cleanupWorkItem = nil
        lastAnimationKey = key
        currentImage = image
        outgoingImage = nil
        currentOpacity = image == nil ? 0 : maxOpacity
        outgoingOpacity = 0
    }

    private func handleBackdropChange() {
        guard animationKey != lastAnimationKey else { return }
        lastAnimationKey = animationKey

        guard isEnabled else {
            seedPresentationState(for: animationKey, image: image)
            return
        }

        runCrossfade(to: image)
    }

    private func runEntranceFade() {
        cleanupWorkItem?.cancel()
        cleanupWorkItem = nil

        var reset = Transaction(animation: nil)
        reset.disablesAnimations = true
        withTransaction(reset) {
            currentOpacity = 0
        }

        withAnimation(.timingCurve(0.20, 0.78, 0.16, 1.0, duration: crossfadeDuration)) {
            currentOpacity = maxOpacity
        }
    }

    private func runCrossfade(to nextImage: NSImage?) {
        cleanupWorkItem?.cancel()
        cleanupWorkItem = nil

        let previousImage = currentImage
        currentImage = nextImage
        outgoingImage = previousImage

        var reset = Transaction(animation: nil)
        reset.disablesAnimations = true
        withTransaction(reset) {
            currentOpacity = nextImage == nil ? 0 : 0
            outgoingOpacity = previousImage == nil ? 0 : maxOpacity
        }

        withAnimation(.timingCurve(0.20, 0.78, 0.16, 1.0, duration: crossfadeDuration)) {
            currentOpacity = nextImage == nil ? 0 : maxOpacity
            outgoingOpacity = 0
        }

        let work = DispatchWorkItem {
            outgoingImage = nil
            cleanupWorkItem = nil
        }
        cleanupWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + crossfadeDuration, execute: work)
    }
}

extension View {
    func artworkTransitionFade(
        animationKey: String,
        isEnabled: Bool = true,
        hasContent: Bool = true,
        animateOnFirstAppear: Bool = false
    ) -> some View {
        modifier(
            ArtworkTransitionFadeModifier(
                animationKey: animationKey,
                isEnabled: isEnabled,
                hasContent: hasContent,
                animateOnFirstAppear: animateOnFirstAppear
            )
        )
    }

    func animatedArtworkMotion(
        isEnabled: Bool,
        seed: String,
        style: ArtworkMotionStyle,
        isPlaying: Bool,
        hasAnimatedStream: Bool,
        tint: Color = .white,
        artworkImage: NSImage? = nil
    ) -> some View {
        modifier(
            ArtworkMotionModifier(
                isEnabled: isEnabled,
                seed: seed,
                style: style,
                isPlaying: isPlaying,
                hasAnimatedStream: hasAnimatedStream,
                tint: tint,
                artworkImage: artworkImage
            )
        )
        .id("motion|\(seed)|\(style.rawValue)|\(isEnabled ? 1 : 0)|\(hasAnimatedStream ? 1 : 0)")
    }
}

struct AnimatedArtworkView: View {
    let image: NSImage?
    let tint: Color
    let isEnabled: Bool
    let seed: String
    let style: ArtworkMotionStyle
    let animatedArtworkURL: URL?
    let animatedArtworkIsVisible: Bool
    var cropAnimatedArtworkToSquare: Bool = true
    var animateOnFirstAppear: Bool = true
    var body: some View {
        ArtworkView(
            image: image,
            tint: tint,
            animatedArtworkURL: animatedArtworkURL,
            animatedArtworkIsVisible: animatedArtworkIsVisible,
            cropAnimatedArtworkToSquare: cropAnimatedArtworkToSquare,
            animateOnFirstAppear: animateOnFirstAppear
        )
            .animatedArtworkMotion(
                isEnabled: isEnabled,
                seed: seed,
                style: style,
                isPlaying: true,
                hasAnimatedStream: animatedArtworkURL != nil,
                tint: tint,
                artworkImage: image
            )
    }
}

struct ArtworkView: View {
    let image: NSImage?
    let tint: Color
    let animatedArtworkURL: URL?
    let animatedArtworkIsVisible: Bool
    var cropAnimatedArtworkToSquare: Bool = true
    var animateOnFirstAppear: Bool = true

    /// The album art, edge to edge, on its own shadow.
    ///
    /// It used to sit inset 6pt inside a glass shell — a bright ring, a gloss gradient and
    /// two 1pt strokes wrapped around the one element in the window that never needed
    /// help being seen. The shell is gone: the plate now fills the tile, and the drop
    /// shadow below is what lifts it off the surface.
    var body: some View {
        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height)
            let plate = RoundedRectangle(cornerRadius: regularArtworkCornerRadius, style: .continuous)

            ZStack {
                // A soft bloom of the album's own colour, just outside the plate. Reads as
                // light spilling off the art rather than as a border drawn around it.
                RoundedRectangle(cornerRadius: regularArtworkCornerRadius + 6, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [tint.opacity(0.30), .black.opacity(0.16)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .blur(radius: 14)
                    .scaleEffect(0.94)
                    .opacity(0.85)

                ArtworkStreamTransitionSurface(
                    image: image,
                    animatedArtworkURL: animatedArtworkURL,
                    isActive: animatedArtworkIsVisible,
                    cropAnimatedArtworkToSquare: cropAnimatedArtworkToSquare,
                    animateOnFirstAppear: animateOnFirstAppear
                ) {
                    staticArtworkContent(
                        side: side,
                        cornerRadius: regularArtworkCornerRadius
                    )
                }
                .clipShape(plate, style: FillStyle(eoFill: false, antialiased: true))
                .overlay(plate.stroke(.white.opacity(playerHairlineOpacity), lineWidth: playerHairlineWidth))
            }
            .frame(width: side, height: side)
            .compositingGroup()
        }
        .shadow(color: .black.opacity(0.34), radius: 18, x: 0, y: 10)
    }

    @ViewBuilder
    private func staticArtworkContent(side: CGFloat, cornerRadius: CGFloat) -> some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
                    .background(tint.opacity(0.12))
            } else {
                EmptyArtworkPlaceholderView()
            }
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

struct AnimatedArtworkPlayerView: View {
    let streamURL: URL
    let isActive: Bool
    let cropToSquare: Bool
    var onRenderReadinessChanged: (Bool) -> Void = { _ in }

    var body: some View {
        AnimatedArtworkPlayerRepresentable(
            streamURL: streamURL,
            isActive: isActive,
            cropToSquare: cropToSquare,
            onRenderReadinessChanged: onRenderReadinessChanged
        )
            .background(Color.black.opacity(0.08))
    }
}

private struct AnimatedArtworkPlayerRepresentable: NSViewRepresentable {
    let streamURL: URL
    let isActive: Bool
    let cropToSquare: Bool
    let onRenderReadinessChanged: (Bool) -> Void

    func makeNSView(context: Context) -> AnimatedArtworkPlayerContainerView {
        AnimatedArtworkPlayerContainerView()
    }

    func updateNSView(_ nsView: AnimatedArtworkPlayerContainerView, context: Context) {
        nsView.configure(
            streamURL: streamURL,
            isActive: isActive,
            cropToSquare: cropToSquare,
            onRenderReadinessChanged: onRenderReadinessChanged
        )
    }

    static func dismantleNSView(_ nsView: AnimatedArtworkPlayerContainerView, coordinator: ()) {
        nsView.reset()
    }
}

private final class AnimatedArtworkPlayerContainerView: NSView {
    private let playerLayer = AVPlayerLayer()
    private let edgeFadeMask = CAGradientLayer()
    private var player: AVPlayer?
    private var endObserver: NSObjectProtocol?
    private var itemStatusObservation: NSKeyValueObservation?
    private var layerReadinessObservation: NSKeyValueObservation?
    private var onRenderReadinessChanged: ((Bool) -> Void)?
    private var hasReportedReadyForDisplay = false
    private var shouldBePlaying = false
    private var startedPlaybackForCurrentItem = false
    private var lastNotifiedReadiness: Bool?
    private var currentURL: URL?
    private var cropToSquare = true

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer = CALayer()
        playerLayer.videoGravity = .resizeAspect
        layer?.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func layout() {
        super.layout()
        playerLayer.frame = bounds
        updateVideoEdgeMask()
    }

    deinit {
        teardownPlayer(shouldNotify: false)
    }

    func configure(
        streamURL: URL,
        isActive: Bool,
        cropToSquare: Bool,
        onRenderReadinessChanged: @escaping (Bool) -> Void
    ) {
        self.onRenderReadinessChanged = onRenderReadinessChanged
        shouldBePlaying = isActive
        self.cropToSquare = cropToSquare
        playerLayer.videoGravity = cropToSquare ? .resizeAspectFill : .resizeAspect
        if cropToSquare {
            playerLayer.mask = nil
        } else {
            updateVideoEdgeMask()
        }
        if currentURL != streamURL || player == nil {
            setupPlayer(streamURL: streamURL)
        } else {
            notifyRenderReadiness(hasReportedReadyForDisplay)
        }

        if isActive {
            startPlaybackIfPossible()
        } else {
            player?.pause()
        }
    }

    func reset() {
        // During NSViewRepresentable dismantle, avoid mutating SwiftUI state.
        onRenderReadinessChanged = nil
        teardownPlayer(shouldNotify: false)
    }

    private func setupPlayer(streamURL: URL) {
        teardownPlayer(shouldNotify: false)
        hasReportedReadyForDisplay = false
        startedPlaybackForCurrentItem = false
        notifyRenderReadiness(false)

        let item = AVPlayerItem(url: streamURL)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.actionAtItemEnd = .none
        player.automaticallyWaitsToMinimizeStalling = true
        playerLayer.player = player
        currentURL = streamURL
        self.player = player

        itemStatusObservation = item.observe(\.status, options: [.new, .initial]) { [weak self] observedItem, _ in
            guard let self else { return }
            if observedItem.status == .failed {
                self.hasReportedReadyForDisplay = false
                self.notifyRenderReadiness(false)
            }
        }

        layerReadinessObservation = playerLayer.observe(\.isReadyForDisplay, options: [.new, .initial]) { [weak self] layer, _ in
            guard let self else { return }
            guard layer.isReadyForDisplay else { return }
            guard !self.hasReportedReadyForDisplay else { return }
            self.hasReportedReadyForDisplay = true
            self.updateVideoEdgeMask()
            self.notifyRenderReadiness(true)
            self.startPlaybackIfPossible()
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            guard self.shouldBePlaying else { return }
            self.player?.seek(to: .zero)
            self.player?.play()
        }
    }

    private func teardownPlayer(shouldNotify: Bool) {
        itemStatusObservation = nil
        layerReadinessObservation = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        endObserver = nil
        hasReportedReadyForDisplay = false
        startedPlaybackForCurrentItem = false
        shouldBePlaying = false
        if shouldNotify {
            notifyRenderReadiness(false)
        } else {
            lastNotifiedReadiness = nil
        }
        player?.pause()
        playerLayer.mask = nil
        playerLayer.player = nil
        player = nil
        currentURL = nil
    }

    private func updateVideoEdgeMask() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        guard !cropToSquare else {
            playerLayer.mask = nil
            return
        }

        let layerBounds = playerLayer.bounds
        let videoRect = playerLayer.videoRect.intersection(layerBounds)
        guard playerLayer.isReadyForDisplay,
              layerBounds.width > 1,
              layerBounds.height > 1,
              !videoRect.isNull,
              videoRect.width > 1,
              videoRect.height > 1 else {
            playerLayer.mask = nil
            return
        }

        let horizontalLetterbox = layerBounds.width - videoRect.width > 2
        let verticalLetterbox = layerBounds.height - videoRect.height > 2
        guard horizontalLetterbox || verticalLetterbox else {
            playerLayer.mask = nil
            return
        }

        let transparent = NSColor.clear.cgColor
        let opaque = NSColor.black.cgColor
        edgeFadeMask.frame = layerBounds

        if horizontalLetterbox {
            let edgeTrim = min(14, max(6, videoRect.width * 0.03))
            let visibleMinX = videoRect.minX + edgeTrim
            let visibleMaxX = videoRect.maxX - edgeTrim
            let fadeWidth = min(
                min(36, max(20, videoRect.width * 0.09)),
                max(0, (visibleMaxX - visibleMinX) * 0.45)
            )
            edgeFadeMask.startPoint = CGPoint(x: 0, y: 0.5)
            edgeFadeMask.endPoint = CGPoint(x: 1, y: 0.5)
            edgeFadeMask.colors = [transparent, transparent, opaque, opaque, transparent, transparent]
            edgeFadeMask.locations = [
                0,
                normalized(visibleMinX, within: layerBounds.width),
                normalized(visibleMinX + fadeWidth, within: layerBounds.width),
                normalized(visibleMaxX - fadeWidth, within: layerBounds.width),
                normalized(visibleMaxX, within: layerBounds.width),
                1
            ]
        } else {
            let edgeTrim = min(14, max(6, videoRect.height * 0.03))
            let visibleMinY = videoRect.minY + edgeTrim
            let visibleMaxY = videoRect.maxY - edgeTrim
            let fadeHeight = min(
                min(36, max(20, videoRect.height * 0.09)),
                max(0, (visibleMaxY - visibleMinY) * 0.45)
            )
            edgeFadeMask.startPoint = CGPoint(x: 0.5, y: 0)
            edgeFadeMask.endPoint = CGPoint(x: 0.5, y: 1)
            edgeFadeMask.colors = [transparent, transparent, opaque, opaque, transparent, transparent]
            edgeFadeMask.locations = [
                0,
                normalized(visibleMinY, within: layerBounds.height),
                normalized(visibleMinY + fadeHeight, within: layerBounds.height),
                normalized(visibleMaxY - fadeHeight, within: layerBounds.height),
                normalized(visibleMaxY, within: layerBounds.height),
                1
            ]
        }

        playerLayer.mask = edgeFadeMask
    }

    private func normalized(_ value: CGFloat, within extent: CGFloat) -> NSNumber {
        NSNumber(value: min(max(value / extent, 0), 1))
    }

    private func notifyRenderReadiness(_ isReady: Bool) {
        guard lastNotifiedReadiness != isReady else { return }
        lastNotifiedReadiness = isReady
        let callback = onRenderReadinessChanged
        guard let callback else { return }
        DispatchQueue.main.async {
            callback(isReady)
        }
    }

    private func startPlaybackIfPossible() {
        guard shouldBePlaying else { return }
        guard hasReportedReadyForDisplay else { return }

        if startedPlaybackForCurrentItem {
            player?.play()
            return
        }

        startedPlaybackForCurrentItem = true
        player?.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            guard let self else { return }
            guard self.shouldBePlaying else { return }
            self.player?.play()
        }
    }
}
