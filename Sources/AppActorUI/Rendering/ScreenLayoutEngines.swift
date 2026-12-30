import SwiftUI
import CoreGraphics
import AppActorScreens

// MARK: - Layout Value Keys

struct FlexChildLayoutValueKey: LayoutValueKey {
    static let defaultValue: Int? = nil
}

struct StackAlignSelfLayoutValueKey: LayoutValueKey {
    static let defaultValue: Alignment? = nil
}

// MARK: - Pure Testable Layout Engines

enum GridTrackLayoutEngine {
    struct Result: Sendable, Equatable {
        let columnWidth: CGFloat
        let rows: Int
        let lastRowCount: Int
        let trailingEmptyTracks: Int
    }

    /// Computes uniform column track width for a fixed-column grid.
    /// Trailing empty tracks in an incomplete final row remain empty and never widen last-row items.
    static func compute(
        availableWidth: CGFloat,
        columns: Int,
        columnSpacing: CGFloat,
        itemCount: Int
    ) -> Result {
        let clampedColumns = max(1, min(12, columns))
        let safeWidth = max(0, availableWidth.isFinite ? availableWidth : 0)
        let safeSpacing = max(0, columnSpacing.isFinite ? columnSpacing : 0)
        let safeCount = max(0, itemCount)

        let totalSpacing = safeSpacing * CGFloat(clampedColumns - 1)
        let columnWidth = max(0, (safeWidth - totalSpacing) / CGFloat(clampedColumns))
        let rows = safeCount == 0 ? 0 : Int(ceil(Double(safeCount) / Double(clampedColumns)))
        let lastRowCount = safeCount == 0 ? 0 : safeCount - (rows - 1) * clampedColumns
        let trailingEmptyTracks = safeCount == 0 ? 0 : clampedColumns - lastRowCount

        return Result(
            columnWidth: columnWidth,
            rows: rows,
            lastRowCount: lastRowCount,
            trailingEmptyTracks: trailingEmptyTracks
        )
    }
}

enum WrapLayoutEngine {
    struct PlacedItem: Sendable, Equatable {
        let index: Int
        let x: CGFloat
        let y: CGFloat
        let width: CGFloat
        let height: CGFloat
    }

    struct RunResult: Sendable, Equatable {
        let size: CGSize
        let items: [PlacedItem]
    }

    /// Computes wrapped multi-line run placement using logical coordinates.
    /// SwiftUI mirrors `Layout` coordinates automatically under `.rightToLeft`.
    static func compute(
        sizes: [CGSize],
        maxWidth: CGFloat,
        spacing: CGFloat,
        runSpacing: CGFloat,
        alignment: String,
        crossAxisAlignment: String
    ) -> RunResult {
        guard !sizes.isEmpty else {
            return RunResult(size: .zero, items: [])
        }
        let safeMaxWidth = maxWidth.isFinite && maxWidth > 0 ? maxWidth : CGFloat.greatestFiniteMagnitude
        let safeSpacing = max(0, spacing)
        let safeRunSpacing = max(0, runSpacing)

        struct Run {
            var indices: [Int] = []
            var width: CGFloat = 0
            var height: CGFloat = 0
        }

        var runs: [Run] = []
        var current = Run()

        for (index, itemSize) in sizes.enumerated() {
            let itemW = max(0, itemSize.width)
            let itemH = max(0, itemSize.height)
            let needed = current.indices.isEmpty ? itemW : current.width + safeSpacing + itemW

            if !current.indices.isEmpty && needed > safeMaxWidth {
                runs.append(current)
                current = Run(indices: [index], width: itemW, height: itemH)
            } else {
                current.indices.append(index)
                current.width = needed
                current.height = max(current.height, itemH)
            }
        }
        if !current.indices.isEmpty {
            runs.append(current)
        }

        let contentWidth = runs.map(\.width).max() ?? 0
        let containerWidth = maxWidth.isFinite && maxWidth > 0 ? max(maxWidth, contentWidth) : contentWidth
        var placed: [PlacedItem] = []
        placed.reserveCapacity(sizes.count)
        var cursorY: CGFloat = 0

        for (runIndex, run) in runs.enumerated() {
            let freeWidth = max(0, containerWidth - run.width)
            let leadingOffset: CGFloat
            switch alignment {
            case "center":
                leadingOffset = freeWidth / 2.0
            case "end":
                leadingOffset = freeWidth
            default:
                leadingOffset = 0
            }

            var logicalCursor = leadingOffset
            for index in run.indices {
                let itemSize = sizes[index]
                let itemW = max(0, itemSize.width)
                let itemH = crossAxisAlignment == "stretch" ? run.height : max(0, itemSize.height)
                let itemY: CGFloat
                switch crossAxisAlignment {
                case "center":
                    itemY = cursorY + (run.height - itemH) / 2.0
                case "end":
                    itemY = cursorY + (run.height - itemH)
                default:
                    itemY = cursorY
                }
                placed.append(PlacedItem(index: index, x: logicalCursor, y: itemY, width: itemW, height: itemH))
                logicalCursor += itemW + safeSpacing
            }

            cursorY += run.height
            if runIndex < runs.count - 1 {
                cursorY += safeRunSpacing
            }
        }

        return RunResult(
            size: CGSize(width: maxWidth.isFinite && maxWidth > 0 ? containerWidth : contentWidth, height: cursorY),
            items: placed
        )
    }
}

// MARK: - FlexRowShrinkEngine (Bounded Non-Flex Horizontal Shrink Pass)

enum FlexRowShrinkEngine {
    /// Distributes horizontal overflow across shrinkable non-flex items proportional to remaining shrink room
    /// without going below each item's reported minimum width. Returns `nil` when no shrink is needed.
    static func computeTargetWidths(
        naturalWidths: [CGFloat],
        minWidths: [CGFloat],
        availableWidth: CGFloat
    ) -> [CGFloat]? {
        guard naturalWidths.count == minWidths.count, !naturalWidths.isEmpty else { return nil }
        let safeAvailable = max(0, availableWidth.isFinite ? availableWidth : 0)
        let totalNatural = naturalWidths.reduce(CGFloat(0)) { $0 + max(0, $1.isFinite ? $1 : 0) }
        let overflow = totalNatural - safeAvailable
        guard overflow > 0.5 else { return nil }

        var capacities = [CGFloat](repeating: 0, count: naturalWidths.count)
        var totalCapacity: CGFloat = 0
        for index in naturalWidths.indices {
            let nat = max(0, naturalWidths[index].isFinite ? naturalWidths[index] : 0)
            let minW = min(nat, max(0, minWidths[index].isFinite ? minWidths[index] : nat))
            let cap = max(0, nat - minW)
            capacities[index] = cap
            totalCapacity += cap
        }
        guard totalCapacity > 0.5 else { return nil }

        var reductions = [CGFloat](repeating: 0, count: naturalWidths.count)
        var remainingToShrink = min(overflow, totalCapacity)
        var activeIndices = capacities.indices.filter { capacities[$0] > 0.5 }

        while remainingToShrink > 0.5 && !activeIndices.isEmpty {
            let remainingCapacitySum = activeIndices.reduce(CGFloat(0)) { $0 + (capacities[$1] - reductions[$1]) }
            guard remainingCapacitySum > 0 else { break }
            var nextActive: [Int] = []
            var shrunkThisRound: CGFloat = 0
            for index in activeIndices {
                let remainingCap = capacities[index] - reductions[index]
                guard remainingCap > 0.5 else { continue }
                let share = remainingToShrink * (remainingCap / remainingCapacitySum)
                if share >= remainingCap - 0.01 {
                    reductions[index] = capacities[index]
                    shrunkThisRound += remainingCap
                } else {
                    reductions[index] += share
                    shrunkThisRound += share
                    nextActive.append(index)
                }
            }
            if shrunkThisRound <= 0.01 { break }
            remainingToShrink -= shrunkThisRound
            activeIndices = nextActive
        }

        return naturalWidths.indices.map { index in
            let nat = max(0, naturalWidths[index].isFinite ? naturalWidths[index] : 0)
            return max(0, nat - reductions[index])
        }
    }
}

// MARK: - FlexStackLayout (Row & Column)

struct FlexStackLayout: Layout {
    let axis: Axis
    let spacing: CGFloat
    let mainAxisAlignment: String
    let crossAxisAlignment: String
    let layoutDirection: LayoutDirection
    let fillsMainAxis: Bool
    let fillsCrossAxis: Bool

    init(
        axis: Axis,
        spacing: CGFloat,
        mainAxisAlignment: String,
        crossAxisAlignment: String,
        layoutDirection: LayoutDirection,
        fillsMainAxis: Bool = false,
        fillsCrossAxis: Bool = false
    ) {
        self.axis = axis
        self.spacing = max(0, spacing)
        self.mainAxisAlignment = mainAxisAlignment
        self.crossAxisAlignment = crossAxisAlignment
        self.layoutDirection = layoutDirection
        self.fillsMainAxis = fillsMainAxis
        self.fillsCrossAxis = fillsCrossAxis
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let measured = measure(proposal: proposal, subviews: subviews)
        return measured.size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else { return }
        let finiteProposal = ProposedViewSize(width: bounds.width, height: bounds.height)
        let measured = measure(proposal: finiteProposal, subviews: subviews)

        let mainBound = axis == .horizontal ? bounds.width : bounds.height
        let crossBound = axis == .horizontal ? bounds.height : bounds.width
        let freeSpace = max(0, mainBound - measured.totalMain)

        let (leadingOffset, extraGap) = distribution(
            freeSpace: freeSpace,
            count: subviews.count,
            hasFlexChildren: measured.totalFlex > 0
        )

        var logicalMain = leadingOffset

        let safeCeil: (CGFloat, CGFloat) -> CGFloat = { value, limit in
            guard value.isFinite, value > 0 else { return 0 }
            let ceiled = ceil(value)
            return limit.isFinite && limit > 0 ? min(max(value, limit), ceiled) : ceiled
        }

        for (index, subview) in subviews.enumerated() {
            let childSize = measured.childSizes[index]
            let isFlexChild = (subview[FlexChildLayoutValueKey.self] ?? 0) > 0
            let childMain = axis == .horizontal ? childSize.width : childSize.height
            let rawChildCross = crossAxisAlignment == "stretch" ? crossBound : (axis == .horizontal ? childSize.height : childSize.width)
            let proposedMain = isFlexChild ? childMain : safeCeil(childMain, mainBound)
            let proposedCross = crossAxisAlignment == "stretch" ? crossBound : safeCeil(rawChildCross, crossBound)

            let crossOffset: CGFloat
            if axis == .horizontal && crossAxisAlignment == "baseline" {
                crossOffset = measured.maxBaseline - measured.baselines[index]
            } else {
                switch crossAxisAlignment {
                case "center":
                    crossOffset = (crossBound - proposedCross) / 2.0
                case "end":
                    crossOffset = crossBound - proposedCross
                default:
                    crossOffset = 0
                }
            }

            let origin: CGPoint
            let childProposal: ProposedViewSize
            if axis == .horizontal {
                origin = CGPoint(x: bounds.minX + logicalMain, y: bounds.minY + crossOffset)
                childProposal = ProposedViewSize(width: proposedMain, height: proposedCross)
            } else {
                origin = CGPoint(x: bounds.minX + crossOffset, y: bounds.minY + logicalMain)
                childProposal = ProposedViewSize(width: proposedCross, height: proposedMain)
            }

            subview.place(at: origin, anchor: .topLeading, proposal: childProposal)
            logicalMain += childMain
            if index < subviews.count - 1 {
                logicalMain += spacing + extraGap
            }
        }
    }

    private struct Measurement {
        let size: CGSize
        let childSizes: [CGSize]
        let baselines: [CGFloat]
        let maxBaseline: CGFloat
        let totalMain: CGFloat
        let totalFlex: Int
    }

    private func measure(proposal: ProposedViewSize, subviews: Subviews) -> Measurement {
        guard !subviews.isEmpty else {
            return Measurement(size: .zero, childSizes: [], baselines: [], maxBaseline: 0, totalMain: 0, totalFlex: 0)
        }

        let proposedMain = axis == .horizontal ? proposal.width : proposal.height
        let proposedCross = axis == .horizontal ? proposal.height : proposal.width
        let mainIsBounded = proposedMain.map { $0.isFinite && $0 < 1_000_000 } ?? false
        let crossIsBounded = proposedCross.map { $0.isFinite && $0 < 1_000_000 } ?? false
        let spacingTotal = spacing * CGFloat(max(0, subviews.count - 1))
        let usesBaseline = axis == .horizontal && crossAxisAlignment == "baseline"

        var childSizes = Array(repeating: CGSize.zero, count: subviews.count)
        var baselines = Array(repeating: CGFloat.zero, count: subviews.count)
        var nonFlexMain: CGFloat = 0
        var maxCross: CGFloat = 0
        var maxBaseline: CGFloat = 0
        var maxDescent: CGFloat = 0
        var totalFlex = 0

        let crossProposal: CGFloat? = (crossAxisAlignment == "stretch" && crossIsBounded) ? proposedCross : proposedCross

        var nonFlexIndices: [Int] = []
        for (index, subview) in subviews.enumerated() {
            if let flex = subview[FlexChildLayoutValueKey.self], flex > 0 {
                totalFlex += flex
                continue
            }
            nonFlexIndices.append(index)
            let childProposal = axis == .horizontal
                ? ProposedViewSize(width: nil, height: crossProposal)
                : ProposedViewSize(width: crossProposal, height: nil)
            if usesBaseline {
                let dims = subview.dimensions(in: childProposal)
                let size = CGSize(width: dims.width, height: dims.height)
                let baseline = dims[VerticalAlignment.firstTextBaseline]
                childSizes[index] = size
                baselines[index] = baseline
                maxBaseline = max(maxBaseline, baseline)
                maxDescent = max(maxDescent, max(0, size.height - baseline))
                nonFlexMain += size.width
            } else {
                let size = subview.sizeThatFits(childProposal)
                childSizes[index] = size
                nonFlexMain += (axis == .horizontal ? size.width : size.height)
                maxCross = max(maxCross, axis == .horizontal ? size.height : size.width)
            }
        }

        if axis == .horizontal && mainIsBounded && !nonFlexIndices.isEmpty {
            let availableForNonFlex = max(0, (proposedMain ?? 0) - spacingTotal)
            if nonFlexMain > availableForNonFlex + 0.5 {
                let naturalWidths = nonFlexIndices.map { childSizes[$0].width }
                let minWidths = nonFlexIndices.map { index -> CGFloat in
                    let minSize = subviews[index].sizeThatFits(ProposedViewSize(width: 0, height: crossProposal))
                    return minSize.width.isFinite ? max(0, minSize.width) : childSizes[index].width
                }
                if let targetWidths = FlexRowShrinkEngine.computeTargetWidths(
                    naturalWidths: naturalWidths,
                    minWidths: minWidths,
                    availableWidth: availableForNonFlex
                ) {
                    nonFlexMain = 0
                    maxCross = 0
                    maxBaseline = 0
                    maxDescent = 0
                    for (offset, index) in nonFlexIndices.enumerated() {
                        let targetWidth = targetWidths[offset]
                        let natWidth = naturalWidths[offset]
                        if abs(targetWidth - natWidth) > 0.25 {
                            let shrunkProposal = ProposedViewSize(width: targetWidth, height: crossProposal)
                            if usesBaseline {
                                let dims = subviews[index].dimensions(in: shrunkProposal)
                                let size = CGSize(width: dims.width, height: dims.height)
                                childSizes[index] = size
                                baselines[index] = dims[VerticalAlignment.firstTextBaseline]
                            } else {
                                childSizes[index] = subviews[index].sizeThatFits(shrunkProposal)
                            }
                        }
                        nonFlexMain += childSizes[index].width
                        if usesBaseline {
                            let baseline = baselines[index]
                            maxBaseline = max(maxBaseline, baseline)
                            maxDescent = max(maxDescent, max(0, childSizes[index].height - baseline))
                        } else {
                            maxCross = max(maxCross, childSizes[index].height)
                        }
                    }
                }
            }
        }

        if totalFlex > 0 {
            let remaining = mainIsBounded ? max(0, (proposedMain ?? 0) - spacingTotal - nonFlexMain) : 0
            for (index, subview) in subviews.enumerated() {
                guard let flex = subview[FlexChildLayoutValueKey.self], flex > 0 else { continue }
                let share = mainIsBounded ? remaining * (CGFloat(flex) / CGFloat(totalFlex)) : nil
                let childProposal = axis == .horizontal
                    ? ProposedViewSize(width: share, height: crossProposal)
                    : ProposedViewSize(width: crossProposal, height: share)
                if usesBaseline {
                    let dims = subview.dimensions(in: childProposal)
                    let resolvedSize = share.map { CGSize(width: $0, height: dims.height) } ?? CGSize(width: dims.width, height: dims.height)
                    let baseline = dims[VerticalAlignment.firstTextBaseline]
                    childSizes[index] = resolvedSize
                    baselines[index] = baseline
                    maxBaseline = max(maxBaseline, baseline)
                    maxDescent = max(maxDescent, max(0, resolvedSize.height - baseline))
                    nonFlexMain += resolvedSize.width
                } else {
                    let size = subview.sizeThatFits(childProposal)
                    if let share {
                        childSizes[index] = axis == .horizontal
                            ? CGSize(width: share, height: size.height)
                            : CGSize(width: size.width, height: share)
                    } else {
                        childSizes[index] = size
                    }
                    nonFlexMain += (axis == .horizontal ? childSizes[index].width : childSizes[index].height)
                    maxCross = max(maxCross, axis == .horizontal ? childSizes[index].height : childSizes[index].width)
                }
            }
        }

        if usesBaseline {
            maxCross = maxBaseline + maxDescent
        }

        let totalMain = nonFlexMain + spacingTotal
        let resolvedMain: CGFloat
        if (totalFlex > 0 || fillsMainAxis || mainAxisAlignment != "start") && mainIsBounded {
            resolvedMain = max(totalMain, proposedMain ?? totalMain)
        } else {
            resolvedMain = totalMain
        }
        let resolvedCross = ((crossAxisAlignment == "stretch" || fillsCrossAxis) && crossIsBounded)
            ? max(maxCross, proposedCross ?? maxCross)
            : maxCross

        let finalSize = axis == .horizontal
            ? CGSize(width: resolvedMain, height: resolvedCross)
            : CGSize(width: resolvedCross, height: resolvedMain)
        return Measurement(
            size: finalSize,
            childSizes: childSizes,
            baselines: baselines,
            maxBaseline: maxBaseline,
            totalMain: totalMain,
            totalFlex: totalFlex
        )
    }

    private func distribution(freeSpace: CGFloat, count: Int, hasFlexChildren: Bool) -> (leading: CGFloat, extraGap: CGFloat) {
        guard freeSpace > 0, !hasFlexChildren else { return (0, 0) }
        switch mainAxisAlignment {
        case "center":
            return (freeSpace / 2.0, 0)
        case "end":
            return (freeSpace, 0)
        case "spaceBetween":
            return count > 1 ? (0, freeSpace / CGFloat(count - 1)) : (0, 0)
        case "spaceAround":
            let gap = freeSpace / CGFloat(max(1, count))
            return (gap / 2.0, gap)
        case "spaceEvenly":
            let gap = freeSpace / CGFloat(count + 1)
            return (gap, gap)
        default:
            return (0, 0)
        }
    }
}

// MARK: - StackOverlayLayout (ZStack with per-child alignSelf & RTL)

struct StackOverlayLayout: Layout {
    let defaultAlignment: Alignment
    let layoutDirection: LayoutDirection
    let fillsWidth: Bool
    let fillsHeight: Bool

    init(
        defaultAlignment: Alignment = .topLeading,
        layoutDirection: LayoutDirection,
        fillsWidth: Bool = false,
        fillsHeight: Bool = false
    ) {
        self.defaultAlignment = defaultAlignment
        self.layoutDirection = layoutDirection
        self.fillsWidth = fillsWidth
        self.fillsHeight = fillsHeight
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        var maxWidth: CGFloat = 0
        var maxHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(proposal)
            maxWidth = max(maxWidth, size.width.isFinite ? size.width : 0)
            maxHeight = max(maxHeight, size.height.isFinite ? size.height : 0)
        }
        let widthIsBounded = proposal.width.map { $0.isFinite && $0 < 1_000_000 } ?? false
        let heightIsBounded = proposal.height.map { $0.isFinite && $0 < 1_000_000 } ?? false
        let resolvedWidth = (fillsWidth && widthIsBounded) ? max(maxWidth, proposal.width ?? maxWidth) : maxWidth
        let resolvedHeight = (fillsHeight && heightIsBounded) ? max(maxHeight, proposal.height ?? maxHeight) : maxHeight
        return CGSize(width: resolvedWidth, height: resolvedHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let safeCeil: (CGFloat, CGFloat) -> CGFloat = { value, limit in
            guard value.isFinite, value > 0 else { return 0 }
            let ceiled = ceil(value)
            return limit.isFinite && limit > 0 ? min(max(value, limit), ceiled) : ceiled
        }
        for subview in subviews {
            let alignment = subview[StackAlignSelfLayoutValueKey.self] ?? defaultAlignment
            let childSize = subview.sizeThatFits(ProposedViewSize(width: bounds.width, height: bounds.height))
            let placedWidth = safeCeil(childSize.width, bounds.width)
            let placedHeight = safeCeil(childSize.height, bounds.height)

            let x: CGFloat
            switch alignment.horizontal {
            case .center:
                x = bounds.midX - placedWidth / 2.0
            case .trailing:
                x = bounds.maxX - placedWidth
            default: // .leading
                x = bounds.minX
            }

            let y: CGFloat
            switch alignment.vertical {
            case .center:
                y = bounds.midY - placedHeight / 2.0
            case .bottom:
                y = bounds.maxY - placedHeight
            default: // .top
                y = bounds.minY
            }

            subview.place(
                at: CGPoint(x: x, y: y),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: placedWidth, height: placedHeight)
            )
        }
    }
}

// MARK: - WrapLayout (iOS 16+ Custom Wrapping Layout)

struct ScreenWrapLayout: Layout {
    let spacing: CGFloat
    let runSpacing: CGFloat
    let alignment: String
    let crossAxisAlignment: String
    let layoutDirection: LayoutDirection

    init(
        spacing: CGFloat,
        runSpacing: CGFloat,
        alignment: String,
        crossAxisAlignment: String,
        layoutDirection: LayoutDirection
    ) {
        self.spacing = spacing
        self.runSpacing = runSpacing
        self.alignment = alignment
        self.crossAxisAlignment = crossAxisAlignment
        self.layoutDirection = layoutDirection
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let childProposal = measuredChildProposal(for: proposal.width)
        let sizes = subviews.map { $0.sizeThatFits(childProposal) }
        return WrapLayoutEngine.compute(
            sizes: sizes,
            maxWidth: proposal.width ?? .infinity,
            spacing: spacing,
            runSpacing: runSpacing,
            alignment: alignment,
            crossAxisAlignment: crossAxisAlignment
        ).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let childProposal = measuredChildProposal(for: bounds.width)
        let sizes = subviews.map { $0.sizeThatFits(childProposal) }
        let result = WrapLayoutEngine.compute(
            sizes: sizes,
            maxWidth: bounds.width,
            spacing: spacing,
            runSpacing: runSpacing,
            alignment: alignment,
            crossAxisAlignment: crossAxisAlignment
        )
        for placed in result.items where placed.index < subviews.count {
            let placedW = placed.width > 0 ? min(max(placed.width, bounds.width), ceil(placed.width)) : 0
            let placedH = placed.height > 0 ? ceil(placed.height) : 0
            subviews[placed.index].place(
                at: CGPoint(x: bounds.minX + placed.x, y: bounds.minY + placed.y),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: placedW, height: placedH)
            )
        }
    }

    private func measuredChildProposal(for maxWidth: CGFloat?) -> ProposedViewSize {
        if let maxWidth, maxWidth.isFinite, maxWidth > 0 {
            return ProposedViewSize(width: maxWidth, height: nil)
        }
        return .unspecified
    }
}

// MARK: - GridTrackLayout (Uniform Column Widths, Empty Trailing Tracks)

struct ScreenGridTrackLayout: Layout {
    let columns: Int
    let rowSpacing: CGFloat
    let columnSpacing: CGFloat
    let crossAxisAlignment: String
    let layoutDirection: LayoutDirection

    init(
        columns: Int,
        rowSpacing: CGFloat,
        columnSpacing: CGFloat,
        crossAxisAlignment: String,
        layoutDirection: LayoutDirection
    ) {
        self.columns = max(1, min(12, columns))
        self.rowSpacing = max(0, rowSpacing)
        self.columnSpacing = max(0, columnSpacing)
        self.crossAxisAlignment = crossAxisAlignment
        self.layoutDirection = layoutDirection
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard !subviews.isEmpty else { return .zero }
        let availableWidth = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 0
        let track = GridTrackLayoutEngine.compute(
            availableWidth: availableWidth,
            columns: columns,
            columnSpacing: columnSpacing,
            itemCount: subviews.count
        )
        let columnWidth = track.columnWidth > 0 ? track.columnWidth : nil
        var totalHeight: CGFloat = 0

        for row in 0..<track.rows {
            let start = row * columns
            let end = min(start + columns, subviews.count)
            var rowHeight: CGFloat = 0
            for index in start..<end {
                let size = subviews[index].sizeThatFits(ProposedViewSize(width: columnWidth, height: nil))
                rowHeight = max(rowHeight, size.height)
            }
            totalHeight += rowHeight
            if row < track.rows - 1 {
                totalHeight += rowSpacing
            }
        }
        return CGSize(width: availableWidth > 0 ? availableWidth : totalWidthFallback(subviews), height: totalHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else { return }
        let track = GridTrackLayoutEngine.compute(
            availableWidth: bounds.width,
            columns: columns,
            columnSpacing: columnSpacing,
            itemCount: subviews.count
        )
        var cursorY = bounds.minY

        for row in 0..<track.rows {
            let start = row * columns
            let end = min(start + columns, subviews.count)
            var rowHeights: [CGFloat] = []
            rowHeights.reserveCapacity(end - start)
            var maxRowHeight: CGFloat = 0

            for index in start..<end {
                let size = subviews[index].sizeThatFits(ProposedViewSize(width: track.columnWidth, height: nil))
                rowHeights.append(size.height)
                maxRowHeight = max(maxRowHeight, size.height)
            }

            for offset in 0..<(end - start) {
                let index = start + offset
                let col = offset
                let logicalX = CGFloat(col) * (track.columnWidth + columnSpacing)
                let x = bounds.minX + logicalX
                let naturalHeight = rowHeights[offset]
                let itemHeight = crossAxisAlignment == "stretch" ? maxRowHeight : naturalHeight
                let yOffset: CGFloat
                switch crossAxisAlignment {
                case "center":
                    yOffset = (maxRowHeight - itemHeight) / 2.0
                case "end":
                    yOffset = maxRowHeight - itemHeight
                default:
                    yOffset = 0
                }
                subviews[index].place(
                    at: CGPoint(x: x, y: cursorY + yOffset),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(width: track.columnWidth, height: itemHeight)
                )
            }

            cursorY += maxRowHeight
            if row < track.rows - 1 {
                cursorY += rowSpacing
            }
        }
    }

    private func totalWidthFallback(_ subviews: Subviews) -> CGFloat {
        subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
    }
}
