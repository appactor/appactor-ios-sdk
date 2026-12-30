import Foundation

/// Color scheme used when sampling adaptive `<Sequence>` color tracks.
public enum ColorSchemeMode: String, Codable, Sendable, Equatable {
    case light
    case dark
}

public enum MotionMathError: Error, Sendable, Equatable {
    case nonFiniteValue(String)
    case invalidRange(String)
    case invalidHexColor(String)
}

/// Deterministic motion curve math.
public enum MotionCurves {
    private static let bezierEpsilon = 1e-10
    private static let bezierMaxIterations = 64
    private static let springZeta = 0.72
    private static let springOmega0 = 10.5
    private static let springNorm = rawSpringResponse(1, zeta: springZeta, omega0: springOmega0)

    /// Evaluate a named motion curve at normalized progress `t`.
    /// Clamps `t <= 0` to exact `0` and `t >= 1` to exact `1`.
    public static func evaluateCurve(_ curve: MotionCurveName, t: Double) throws -> Double {
        guard t.isFinite else {
            throw MotionMathError.nonFiniteValue("t")
        }
        if t <= 0 { return 0 }
        if t >= 1 { return 1 }

        switch curve {
        case .linear:
            return t
        case .easeIn:
            return evaluateCubicBezier(p1x: 0.42, p1y: 0, p2x: 1, p2y: 1, t: t)
        case .easeOut:
            return evaluateCubicBezier(p1x: 0, p1y: 0, p2x: 0.58, p2y: 1, t: t)
        case .easeInOut:
            return evaluateCubicBezier(p1x: 0.42, p1y: 0, p2x: 0.58, p2y: 1, t: t)
        case .spring:
            return rawSpringResponse(t, zeta: springZeta, omega0: springOmega0) / springNorm
        }
    }

    /// Linear interpolation between `from` and `to` at `progress`.
    /// Non-finite inputs or overflow fall back safely to `from` (or `0` if `from` is non-finite).
    public static func lerp(from: Double, to: Double, progress: Double) -> Double {
        guard from.isFinite, to.isFinite, progress.isFinite else {
            return from.isFinite ? from : 0
        }
        let result = from + (to - from) * progress
        return result.isFinite ? result : from
    }

    /// Sample eased motion progress directly at `elapsedMs` (stateless seek).
    public static func sampleProgress(
        elapsedMs: Double,
        delayMs: Double = 0,
        durationMs: Double,
        curve: MotionCurveName = .easeOut,
        loop: Bool = false
    ) throws -> Double {
        guard elapsedMs.isFinite else { throw MotionMathError.nonFiniteValue("elapsedMs") }
        guard delayMs.isFinite else { throw MotionMathError.nonFiniteValue("delayMs") }
        guard durationMs.isFinite else { throw MotionMathError.nonFiniteValue("durationMs") }
        guard delayMs >= 0 else { throw MotionMathError.invalidRange("delayMs must be zero or greater") }
        guard durationMs > 0 else { throw MotionMathError.invalidRange("durationMs must be greater than 0") }

        if elapsedMs <= delayMs { return 0 }

        let active = elapsedMs - delayMs
        let t = loop ? active.truncatingRemainder(dividingBy: durationMs) / durationMs : min(1, active / durationMs)
        return try evaluateCurve(curve, t: t)
    }

    private static func bezierCoefficients(p1: Double, p2: Double) -> (a: Double, b: Double, c: Double) {
        let c = 3 * p1
        let b = 3 * (p2 - p1) - c
        let a = 1 - c - b
        return (a, b, c)
    }

    private static func sampleBezier(a: Double, b: Double, c: Double, u: Double) -> Double {
        ((a * u + b) * u + c) * u
    }

    private static func sampleBezierDerivative(a: Double, b: Double, c: Double, u: Double) -> Double {
        (3 * a * u + 2 * b) * u + c
    }

    private static func evaluateCubicBezier(p1x: Double, p1y: Double, p2x: Double, p2y: Double, t: Double) -> Double {
        let xCoeff = bezierCoefficients(p1: p1x, p2: p2x)
        let yCoeff = bezierCoefficients(p1: p1y, p2: p2y)

        var lo = 0.0
        var hi = 1.0
        var u = t

        for _ in 0..<bezierMaxIterations {
            let err = sampleBezier(a: xCoeff.a, b: xCoeff.b, c: xCoeff.c, u: u) - t
            if abs(err) < bezierEpsilon { break }

            if err < 0 {
                lo = u
            } else {
                hi = u
            }

            let derivative = sampleBezierDerivative(a: xCoeff.a, b: xCoeff.b, c: xCoeff.c, u: u)
            let candidate = abs(derivative) > 1e-12 ? u - err / derivative : .nan
            if candidate.isFinite && candidate > lo && candidate < hi {
                u = candidate
            } else {
                u = 0.5 * (lo + hi)
            }
        }

        return sampleBezier(a: yCoeff.a, b: yCoeff.b, c: yCoeff.c, u: u)
    }

    private static func rawSpringResponse(_ s: Double, zeta: Double, omega0: Double) -> Double {
        let omegaD = omega0 * sqrt(1 - zeta * zeta)
        let decay = exp(-zeta * omega0 * s)
        return 1 - decay * (cos(omegaD * s) + ((zeta * omega0) / omegaD) * sin(omegaD * s))
    }
}

/// Canonical hex normalization and channel-clamped color interpolation.
public enum HexColorMath {
    private static let hexRegex = try! NSRegularExpression(
        pattern: #"^#([0-9a-fA-F]{3}|[0-9a-fA-F]{6}|[0-9a-fA-F]{8})$"#
    )

    /// Expand `#RGB`, `#RRGGBB`, or `#RRGGBBAA` into uppercase canonical `#RRGGBBAA`.
    public static func normalizeHexColor(_ value: String) throws -> String {
        let literal = ConditionEvaluator.trimJSSpaces(value)
        let range = NSRange(literal.startIndex..<literal.endIndex, in: literal)
        guard hexRegex.firstMatch(in: literal, range: range) != nil else {
            throw MotionMathError.invalidHexColor(value)
        }
        let hex = String(literal.dropFirst())
        let digits: String
        if hex.count == 3 {
            digits = hex.map { "\($0)\($0)" }.joined()
        } else {
            digits = hex
        }
        return "#\((digits.count == 6 ? "\(digits)FF" : digits).uppercased())"
    }

    /// Linearly interpolate between two hex colors at eased `progress`, clamping channels to `0...255`.
    public static func interpolateHexColor(from fromHex: String, to toHex: String, progress: Double) throws -> String {
        guard progress.isFinite else {
            throw MotionMathError.nonFiniteValue("progress")
        }
        let from = try normalizeHexColor(fromHex)
        let to = try normalizeHexColor(toHex)
        if progress == 0 { return from }
        if progress == 1 { return to }

        let (r1, g1, b1, a1) = parseRgba(from)
        let (r2, g2, b2, a2) = parseRgba(to)

        let r = clampChannel(MotionCurves.lerp(from: Double(r1), to: Double(r2), progress: progress))
        let g = clampChannel(MotionCurves.lerp(from: Double(g1), to: Double(g2), progress: progress))
        let b = clampChannel(MotionCurves.lerp(from: Double(b1), to: Double(b2), progress: progress))
        let a = clampChannel(MotionCurves.lerp(from: Double(a1), to: Double(a2), progress: progress))

        return String(format: "#%02X%02X%02X%02X", r, g, b, a)
    }

    /// Matches JavaScript `Math.round(value)` (`floor(value + 0.5)`) clamped to `[0, 255]`.
    private static func clampChannel(_ value: Double) -> Int {
        guard value.isFinite else { return 0 }
        let clamped = min(255.0, max(0.0, value))
        return min(255, max(0, Int(floor(clamped + 0.5))))
    }

    private static func parseRgba(_ canonicalHex: String) -> (Int, Int, Int, Int) {
        let bytes = Array(canonicalHex.utf8)
        func byte(_ offset: Int) -> Int {
            (hexNibble(bytes[offset]) << 4) | hexNibble(bytes[offset + 1])
        }
        return (byte(1), byte(3), byte(5), byte(7))
    }

    private static func hexNibble(_ ch: UInt8) -> Int {
        if ch >= 0x30 && ch <= 0x39 { return Int(ch - 0x30) }
        if ch >= 0x41 && ch <= 0x46 { return Int(ch - 0x41 + 10) }
        return Int(ch - 0x61 + 10)
    }
}

/// Sampled property value produced by `MotionSampler`.
public enum SequenceSampleValue: Sendable, Equatable {
    case number(Double)
    case string(String)
    case null

    public var numberValue: Double? {
        if case .number(let value) = self { return value }
        return nil
    }

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }
}

/// Deterministic sampled state for a `<Sequence>` at a single timestamp.
public struct SequenceSample: Sendable, Equatable {
    public let elapsedMs: Double
    public let sampleMs: Double
    public let phaseIndex: Int
    public let phaseName: String?
    public let parts: [[String: SequenceSampleValue]]
    public let byName: [String: [String: SequenceSampleValue]]

    public init(
        elapsedMs: Double,
        sampleMs: Double,
        phaseIndex: Int,
        phaseName: String?,
        parts: [[String: SequenceSampleValue]],
        byName: [String: [String: SequenceSampleValue]]
    ) {
        self.elapsedMs = elapsedMs
        self.sampleMs = sampleMs
        self.phaseIndex = phaseIndex
        self.phaseName = phaseName
        self.parts = parts
        self.byName = byName
    }
}

/// Pure stateless sampler for compiled `<Sequence>` models.
public enum MotionSampler {
    private static let colorProperties: Set<String> = ["background", "color", "borderColor"]
    private static let unitProperties: Set<String> = ["opacity", "progress", "reveal"]
    private static let nonNegativeProperties: Set<String> = [
        "width", "height", "cornerRadius", "scale", "scaleX", "scaleY"
    ]

    /// Sample a compiled `<Sequence>` directly at `elapsedMs` (stateless seek).
    /// Negative `elapsedMs` clamps to `0`; `loop: false` clamps to `totalDurationMs`;
    /// `loop: true` wraps modulo `totalDurationMs`.
    public static func sampleSequence(
        _ sequence: CompiledSequence,
        elapsedMs: Double,
        scheme: ColorSchemeMode = .light
    ) throws -> SequenceSample {
        guard elapsedMs.isFinite else {
            throw MotionMathError.nonFiniteValue("elapsedMs")
        }

        let clampedElapsed = elapsedMs < 0 ? 0 : elapsedMs
        var sampleMs = 0.0
        if sequence.totalDurationMs > 0 {
            sampleMs = sequence.loop
                ? clampedElapsed.truncatingRemainder(dividingBy: sequence.totalDurationMs)
                : min(sequence.totalDurationMs, clampedElapsed)
        }

        return try sampleSequenceAt(
            sequence,
            elapsedMs: clampedElapsed,
            sampleMs: sampleMs,
            scheme: scheme,
            maxPhaseIndex: Int.max,
            forcedPhase: nil
        )
    }

    /// Sample the settled Reduce Motion frame without modulo wrapping.
    /// A looping sequence with `stillPhase == nil` renders its final settled frame instead of wrapping to `0`.
    public static func sampleStillSequence(
        _ sequence: CompiledSequence,
        scheme: ColorSchemeMode = .light
    ) throws -> SequenceSample {
        let stillSampleMs: Double
        if sequence.totalDurationMs <= 0 {
            stillSampleMs = 0
        } else {
            let rawStill = sequence.stillSampleMs ?? sequence.totalDurationMs
            stillSampleMs = min(sequence.totalDurationMs, max(0, rawStill))
        }

        let stillIdx: Int
        let forcedPhase: (index: Int, name: String)?
        if let targetPhase = sequence.stillPhase,
           let matchedIdx = sequence.phases.firstIndex(where: { $0.name == targetPhase }) {
            stillIdx = matchedIdx
            forcedPhase = (sequence.phases[matchedIdx].index, sequence.phases[matchedIdx].name)
        } else {
            stillIdx = -1
            forcedPhase = nil
        }

        return try sampleSequenceAt(
            sequence,
            elapsedMs: stillSampleMs,
            sampleMs: stillSampleMs,
            scheme: scheme,
            maxPhaseIndex: stillIdx >= 0 ? stillIdx : Int.max,
            forcedPhase: forcedPhase
        )
    }

    private static func sampleSequenceAt(
        _ sequence: CompiledSequence,
        elapsedMs: Double,
        sampleMs: Double,
        scheme: ColorSchemeMode,
        maxPhaseIndex: Int,
        forcedPhase: (index: Int, name: String)?
    ) throws -> SequenceSample {
        var parts: [[String: SequenceSampleValue]] = sequence.parts.map { part in
            var state: [String: SequenceSampleValue] = [:]
            state.reserveCapacity(part.initial.count)
            for (prop, value) in part.initial {
                state[prop] = resolveValue(value, scheme: scheme)
            }
            return state
        }

        for (phaseIdx, phase) in sequence.phases.enumerated() {
            if phaseIdx > maxPhaseIndex { break }
            for track in phase.tracks {
                if sampleMs < track.startMs || (sampleMs == track.startMs && track.endMs > track.startMs) {
                    continue
                }
                guard track.partIndex >= 0 && track.partIndex < parts.count else { continue }

                if sampleMs >= track.endMs {
                    let resolvedTo = resolveValue(track.to, scheme: scheme)
                    if case .number(let num) = resolvedTo {
                        parts[track.partIndex][track.property] = .number(clampNumeric(property: track.property, value: num))
                    } else {
                        parts[track.partIndex][track.property] = resolvedTo
                    }
                    continue
                }

                let span = track.endMs - track.startMs
                let t = span <= 0 ? 1 : (sampleMs - track.startMs) / span
                let progress = try MotionCurves.evaluateCurve(track.curve, t: t)

                if colorProperties.contains(track.property) {
                    let fromHex = resolveValue(track.from, scheme: scheme).stringValue ?? "#00000000"
                    let toHex = resolveValue(track.to, scheme: scheme).stringValue ?? "#00000000"
                    let interpolated = try HexColorMath.interpolateHexColor(from: fromHex, to: toHex, progress: progress)
                    parts[track.partIndex][track.property] = .string(interpolated)
                } else {
                    let toNum = track.to.numberValue ?? 0
                    if let fromNum = track.from.numberValue {
                        let value = MotionCurves.lerp(from: fromNum, to: toNum, progress: progress)
                        parts[track.partIndex][track.property] = .number(clampNumeric(property: track.property, value: value))
                    } else {
                        parts[track.partIndex][track.property] = .number(clampNumeric(property: track.property, value: toNum))
                    }
                }
            }
        }

        var byName: [String: [String: SequenceSampleValue]] = [:]
        byName.reserveCapacity(sequence.parts.count)
        for (index, part) in sequence.parts.enumerated() {
            byName[part.name] = parts[index]
        }

        let phaseInfo = forcedPhase ?? activePhaseAt(sequence.phases, sampleMs: sampleMs, totalDurationMs: sequence.totalDurationMs)

        return SequenceSample(
            elapsedMs: elapsedMs,
            sampleMs: sampleMs,
            phaseIndex: phaseInfo.index,
            phaseName: phaseInfo.name,
            parts: parts,
            byName: byName
        )
    }

    private static func resolveValue(_ value: SequenceMotionValue, scheme: ColorSchemeMode) -> SequenceSampleValue {
        switch value {
        case .number(let num):
            return .number(num)
        case .colorPair(let pair):
            return .string(scheme == .light ? pair.light : pair.dark)
        case .null:
            return .null
        }
    }

    private static func clampNumeric(property: String, value: Double) -> Double {
        if unitProperties.contains(property) {
            if value < 0 { return 0 }
            if value > 1 { return 1 }
            return value
        }
        if nonNegativeProperties.contains(property) {
            return value < 0 ? 0 : value
        }
        return value
    }

    private static func activePhaseAt(
        _ phases: [CompiledSequencePhase],
        sampleMs: Double,
        totalDurationMs: Double
    ) -> (index: Int, name: String?) {
        guard let last = phases.last else { return (-1, nil) }
        if sampleMs >= totalDurationMs {
            return (last.index, last.name)
        }
        for phase in phases {
            if sampleMs >= phase.startMs && sampleMs < phase.endMs {
                return (phase.index, phase.name)
            }
        }
        return (last.index, last.name)
    }
}
