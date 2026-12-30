import SwiftUI
import AppActorScreens

/// Dispatches resolved `ScreenNode` trees to their corresponding SwiftUI component views.
struct ScreenNodeRenderer: View {
    let node: ScreenNode
    @ObservedObject var session: ScreenPresentationSession
    let screenId: String
    let path: String
    @Environment(\.screenSelectionContext) private var selectionContext
    @Environment(\.screenSequenceSample) private var sequenceSample
    @Environment(\.screenInsideSequence) private var insideSequence

    init(
        node: ScreenNode,
        session: ScreenPresentationSession,
        screenId: String,
        path: String
    ) {
        self.node = node
        self.session = session
        self.screenId = screenId
        self.path = path
    }

    var body: some View {
        let stableId = node.stableIdentity(screenId: screenId, path: path)
        let selectedNode = node.type == "SelectionIndicator"
            ? node
            : ScreenNodePatchHelper.applySelection(to: node, context: selectionContext)
        let partState = insideSequence
            ? ScreenSequenceMath.partState(for: node.partIndex, in: sequenceSample)
            : nil
        let effectiveNode = partState.map {
            ScreenSequenceMath.applyPartState(to: selectedNode, state: $0)
        } ?? selectedNode
        let needsMotionWrapper = effectiveNode.motion != nil
            || (effectiveNode.type != "Button" && effectiveNode.shimmer?.enabled == true)
            || partState != nil

        let rendered = renderedNode(effectiveNode: effectiveNode, stableId: stableId)
        if needsMotionWrapper {
            rendered.modifier(
                ScreenMotionModifier(
                    node: effectiveNode,
                    sourceNode: selectedNode,
                    partState: partState,
                    includeShimmer: effectiveNode.type != "Button",
                    session: session,
                    screenId: screenId
                )
            )
        } else {
            rendered
        }
    }

    @ViewBuilder
    private func renderedNode(effectiveNode: ScreenNode, stableId: String) -> some View {
        switch node.type {
        case "Row":
            ScreenFlexStackView(node: effectiveNode, axis: .horizontal, session: session, screenId: screenId, path: path)
                .id(stableId)
        case "Column":
            ScreenFlexStackView(node: effectiveNode, axis: .vertical, session: session, screenId: screenId, path: path)
                .id(stableId)
        case "Stack":
            ScreenStackView(node: effectiveNode, session: session, screenId: screenId, path: path)
                .id(stableId)
        case "Container":
            ScreenContainerView(node: effectiveNode, session: session, screenId: screenId, path: path)
                .id(stableId)
        case "Spacer":
            ScreenSpacerView(node: effectiveNode)
                .id(stableId)
        case "Match":
            ScreenMatchView(node: effectiveNode, session: session, screenId: screenId, path: path)
                .id(stableId)
        case "HScroll":
            ScreenHScrollView(node: effectiveNode, session: session, screenId: screenId, path: path)
                .id(stableId)
        case "Grid":
            ScreenGridView(node: effectiveNode, session: session, screenId: screenId, path: path)
                .id(stableId)
        case "Wrap":
            ScreenWrapView(node: effectiveNode, session: session, screenId: screenId, path: path)
                .id(stableId)
        case "Divider":
            ScreenDividerView(node: effectiveNode)
                .id(stableId)
        case "Text":
            ScreenTextView(node: effectiveNode, session: session)
                .id(stableId)
        case "RichText":
            ScreenRichTextView(node: effectiveNode, session: session, stableId: stableId)
                .id(stableId)
        case "Icon":
            ScreenIconNodeView(node: effectiveNode)
                .id(stableId)
        case "Image":
            ScreenImageView(node: effectiveNode)
                .id(stableId)
        case "Video":
            ScreenVideoView(node: effectiveNode, session: session, screenId: screenId)
                .id(stableId)
        case "Timeline":
            ScreenTimelineView(node: effectiveNode, session: session, screenId: screenId, path: path)
                .id(stableId)
        case "ChoiceGroup":
            ScreenChoiceGroupView(node: effectiveNode, session: session, screenId: screenId, path: path)
                .id(stableId)
        case "Choice":
            ScreenChoiceOptionView(
                node: effectiveNode,
                groupName: effectiveNode.object("onTap")?["group"]?.stringValue ?? "",
                selectMode: effectiveNode.string("role") == "radio" ? "one" : "many",
                selectionMode: effectiveNode.string("role") == "radio" ? .single : .multi,
                options: [],
                defaults: [],
                maxSelected: nil,
                isSelected: false,
                isEnabled: effectiveNode.bool("enabled") ?? true,
                session: session,
                screenId: screenId,
                path: path
            )
            .id(stableId)
        case "SelectionIndicator":
            ScreenSelectionIndicatorView(node: node)
                .id(stableId)
        case "TextField":
            ScreenTextFieldView(node: effectiveNode, session: session, screenId: screenId, path: path)
                .id(stableId)
        case "Switch":
            ScreenSwitchView(node: effectiveNode, session: session, screenId: screenId, path: path)
                .id(stableId)
        case "Slider":
            ScreenSliderView(node: effectiveNode, session: session, screenId: screenId, path: path)
                .id(stableId)
        case "Picker":
            ScreenPickerView(node: effectiveNode, session: session, screenId: screenId, path: path)
                .id(stableId)
        case "Carousel":
            ScreenCarouselView(node: effectiveNode, session: session, screenId: screenId, path: path)
                .id(stableId)
        case "Page":
            ScreenPageView(node: effectiveNode, session: session, screenId: screenId, path: path)
                .id(stableId)
        case "Tabs":
            ScreenTabsView(node: effectiveNode, session: session, screenId: screenId, path: path)
                .id(stableId)
        case "Tab":
            ScreenTabView(node: effectiveNode, session: session, screenId: screenId, path: path)
                .id(stableId)
        case "Accordion":
            ScreenAccordionView(node: effectiveNode, session: session, screenId: screenId, path: path)
                .id(stableId)
        case "Countdown":
            ScreenCountdownView(node: effectiveNode, session: session, screenId: screenId, path: path)
                .id(stableId)
        case "ProgressBar":
            ScreenProgressBarView(node: effectiveNode, session: session, decorative: insideSequence, screenId: screenId)
                .id(stableId)
        case "Marquee":
            ScreenMarqueeView(node: effectiveNode, session: session, screenId: screenId, path: path)
                .id(stableId)
        case "Sequence":
            ScreenSequenceView(node: effectiveNode, session: session, screenId: screenId, path: path)
                .id(stableId)
        case "Package":
            ScreenPackageView(node: node, session: session, screenId: screenId, path: path)
                .id(stableId)
        case "Button":
            ScreenButtonView(node: effectiveNode, session: session, screenId: screenId, path: path, stableId: stableId)
                .id(stableId)
        default:
            #if DEBUG
            Text(node.type)
                .font(.caption2.monospaced())
                .foregroundColor(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.4)))
                .accessibilityHidden(true)
            #else
            EmptyView()
            #endif
        }
    }
}
