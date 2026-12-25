// App/Sources/AnnotationEditor/Crop/CropEditorView.swift
import AppKit
import Observation
import SwiftUI
import AnnotationKit
import SharedKit

enum CropImageTransform: Sendable, Equatable {
    case rotate90CCW
    case flipHorizontal

    func apply(to image: CGImage) -> CGImage? {
        switch self {
        case .rotate90CCW:
            return ImageTransforms.rotate90CCW(image)
        case .flipHorizontal:
            return ImageTransforms.flipHorizontal(image)
        }
    }

    func apply(to rect: CGRect, in size: CGSize) -> CGRect {
        switch self {
        case .rotate90CCW:
            return RectTransforms.rotate90CCW(rect, in: size)
        case .flipHorizontal:
            return RectTransforms.flipHorizontal(rect, in: size)
        }
    }
}

/// Coordinates background rotate/flip transforms for `CropEditorView`,
/// freezing crop edits while a transform is in flight and validating
/// `cropEditRevision` before writing back so late completions can never
/// silently overwrite intervening user edits.
@MainActor
@Observable
final class CropTransformCoordinator {
    typealias ImageTransformer = @Sendable (CGImage, CropImageTransform) async -> CGImage?

    private(set) var isTransformingImage: Bool = false
    @ObservationIgnored private(set) var transformGeneration: Int = 0
    @ObservationIgnored private(set) var cropEditRevision: Int = 0

    @ObservationIgnored private let imageTransformer: ImageTransformer
    @ObservationIgnored private var transformTask: Task<Void, Never>?

    init(imageTransformer: ImageTransformer? = nil) {
        self.imageTransformer = imageTransformer ?? { image, transform in
            let work = Task.detached(priority: .userInitiated) { () -> CGImage? in
                guard !Task.isCancelled else { return nil }
                return transform.apply(to: image)
            }
            return await withTaskCancellationHandler {
                await work.value
            } onCancel: {
                work.cancel()
            }
        }
    }

    func recordUserCropEdit() {
        cropEditRevision += 1
    }

    func cancelPendingTransform() {
        transformGeneration += 1
        transformTask?.cancel()
        transformTask = nil
        isTransformingImage = false
    }

    func startTransform(
        _ transform: CropImageTransform,
        canTransformImage: Bool,
        inputImage: CGImage,
        inputSize: CGSize,
        inputCropRect: CGRect,
        onComplete: @escaping @MainActor (CGImage, CGRect) -> Void
    ) {
        guard canTransformImage, !isTransformingImage else { return }
        isTransformingImage = true
        transformGeneration += 1
        let generation = transformGeneration
        let expectedCropEditRevision = cropEditRevision
        let runTransform = imageTransformer

        transformTask?.cancel()
        transformTask = Task { @MainActor [weak self] in
            let transformed = await runTransform(inputImage, transform)
            guard let self,
                  !Task.isCancelled,
                  generation == self.transformGeneration else {
                return
            }
            self.isTransformingImage = false
            self.transformTask = nil
            guard expectedCropEditRevision == self.cropEditRevision,
                  let newImage = transformed else {
                return
            }
            let newCropRect = transform.apply(to: inputCropRect, in: inputSize)
            onComplete(newImage, newCropRect)
        }
    }
}

struct CropEditorView: View {
    let sourceImage: CGImage
    let initialCropRect: CGRect?
    let initialOutputSize: CGSize?
    /// True when the document already has annotations. Rotate and flip are
    /// disabled in that case to avoid orphaning annotations whose coordinates
    /// assume the pre-transform image space.
    let canTransformImage: Bool
    let onCancel: () -> Void
    /// Receives the (possibly transformed) image and the committed crop rect.
    /// `image` is nil if no rotate/flip was applied (caller keeps its existing
    /// source image). `cropRect` is nil when the rect covers the full image.
    let onCommit: (_ image: CGImage?, _ cropRect: CGRect?, _ outputSize: CGSize?) -> Void

    /// The live preview image. Starts equal to `sourceImage` and accumulates
    /// rotate/flip transforms on user action. Never mutated by Cancel.
    @State private var displayImage: CGImage
    @State private var cropRect: CGRect
    @State private var resizeOutputEnabled: Bool
    @State private var outputWidthDraft: String
    @State private var outputHeightDraft: String
    @State private var outputAspectLocked = true
    /// Persist the most recently chosen ratio preset across editor sessions.
    @AppStorage("annotationLastCropPreset") private var preset: CropPreset = .freeform
    @AppStorage("annotationCropSnapEnabled") private var snapEnabled: Bool = true
    @State private var zoomScale: CGFloat
    @State private var viewportSize: CGSize = .zero
    /// Non-nil when a user-defined ratio is the active constraint; its
    /// aspect overrides `preset.ratio(imageSize:)`. Cleared when the user
    /// selects a built-in preset from the menu. Not persisted.
    @State private var selectedCustom: CustomCropRatio?

    /// Undo/redo stacks for modal-local edits. Each snapshot captures both
    /// `cropRect` and `preset` so reverting feels like undoing a gesture.
    @State private var undoStack: [(CGRect, CropPreset)] = []
    @State private var redoStack: [(CGRect, CropPreset)] = []
    /// True while we're programmatically restoring a snapshot. Prevents
    /// `onChange(of: preset)` from both re-recording the restore AND
    /// running `applyPresetRatio` which would mutate cropRect.
    @State private var isApplyingHistory = false

    /// `true` once the user has applied a rotate or flip. Drives the commit
    /// callback so the caller knows to swap its source image.
    @State private var didTransformImage: Bool = false
    /// Prevents concurrent background rotate/flip allocations and stale writebacks.
    @State private var transformCoordinator: CropTransformCoordinator
    @State private var isApplyingTransform: Bool = false
    @FocusState private var focusedOutputField: OutputField?

    private enum OutputField { case width, height }

    private var isTransformingImage: Bool {
        transformCoordinator.isTransformingImage
    }

    init(
        sourceImage: CGImage,
        initialCropRect: CGRect?,
        initialOutputSize: CGSize?,
        initialZoomScale: CGFloat? = nil,
        canTransformImage: Bool,
        transformCoordinator: CropTransformCoordinator? = nil,
        onCancel: @escaping () -> Void,
        onCommit: @escaping (_ image: CGImage?, _ cropRect: CGRect?, _ outputSize: CGSize?) -> Void
    ) {
        self.sourceImage = sourceImage
        self.initialCropRect = initialCropRect
        self.initialOutputSize = initialOutputSize
        self.canTransformImage = canTransformImage
        self.onCancel = onCancel
        self.onCommit = onCommit
        let size = CGSize(width: sourceImage.width, height: sourceImage.height)
        let cropSize = initialCropRect?.size ?? size
        let outputSize = initialOutputSize ?? cropSize
        self._displayImage = State(initialValue: sourceImage)
        self._cropRect = State(initialValue: CGRect(origin: initialCropRect?.origin ?? .zero, size: cropSize))
        self._resizeOutputEnabled = State(initialValue: initialOutputSize != nil)
        self._outputWidthDraft = State(initialValue: "\(Int(outputSize.width.rounded()))")
        self._outputHeightDraft = State(initialValue: "\(Int(outputSize.height.rounded()))")
        self._zoomScale = State(initialValue: initialZoomScale ?? Self.defaultInitialZoomScale(imageSize: size))
        self._transformCoordinator = State(initialValue: transformCoordinator ?? CropTransformCoordinator())
    }

    private static func defaultInitialZoomScale(imageSize: CGSize) -> CGFloat {
        let screen = NSScreen.main ?? NSScreen.screens.first
        let backingScale = screen?.backingScaleFactor ?? 2
        let visibleSize = screen?.visibleFrame.size ?? CGSize(width: 1440, height: 900)
        let chromeHeight: CGFloat = 110
        let contentSize = AnnotationEditorWindowGeometry.contentSize(
            imagePixelSize: imageSize,
            backingScaleFactor: backingScale,
            visibleSize: visibleSize,
            chromeHeight: chromeHeight
        )
        return Self.fitScale(
            imageSize: imageSize,
            available: CGSize(
                width: max(contentSize.width, 1),
                height: max(contentSize.height - chromeHeight, 1)
            )
        )
    }

    static func fitScale(imageSize: CGSize, available: CGSize) -> CGFloat {
        AnnotationEditorWindowGeometry.fitZoomScale(
            contentPixelSize: imageSize,
            availableViewportSize: available,
            viewportPadding: 20
        )
    }

    private var imageSize: CGSize {
        CGSize(width: displayImage.width, height: displayImage.height)
    }

    private var isIdentityCrop: Bool {
        abs(cropRect.origin.x) < 0.5 &&
        abs(cropRect.origin.y) < 0.5 &&
        abs(cropRect.width - imageSize.width) < 0.5 &&
        abs(cropRect.height - imageSize.height) < 0.5
    }

    /// Effective aspect ratio for the currently-selected constraint.
    /// Custom ratios win when active; otherwise fall back to the built-in preset.
    private var activeAspectRatio: CGFloat? {
        selectedCustom?.ratio ?? preset.ratio(imageSize: imageSize)
    }

    var body: some View {
        VStack(spacing: 0) {
            CropToolbar(
                preset: $preset,
                selectedCustom: $selectedCustom,
                cropRect: $cropRect,
                imageSize: imageSize,
                canTransformImage: canTransformImage && !isTransformingImage,
                isTransformingImage: isTransformingImage,
                onRotateCCW: rotateCCW,
                onFlipH: flipHorizontal,
                onCancel: handleCancel,
                onCommit: commit
            )
            Divider()

            GeometryReader { geo in
                ScrollView([.horizontal, .vertical]) {
                    ZStack {
                        Image(decorative: displayImage, scale: 1.0)
                            .resizable()
                            .frame(
                                width: imageSize.width * zoomScale,
                                height: imageSize.height * zoomScale
                            )
                        CropAreaView(
                            cropRect: $cropRect,
                            imageSize: imageSize,
                            zoomScale: zoomScale,
                            aspectRatio: activeAspectRatio,
                            snapEnabled: snapEnabled,
                            isInteractionDisabled: isTransformingImage,
                            onDragEnded: { oldRect in
                                guard !isTransformingImage else { return }
                                pushHistory(rect: oldRect, preset: preset)
                            },
                            onCommit: commit,
                            onCancel: handleCancel
                        )
                        .allowsHitTesting(!isTransformingImage)
                        .frame(
                            width: imageSize.width * zoomScale,
                            height: imageSize.height * zoomScale
                        )
                    }
                    .frame(
                        width: imageSize.width * zoomScale,
                        height: imageSize.height * zoomScale
                    )
                    .frame(
                        minWidth: geo.size.width,
                        minHeight: geo.size.height,
                        alignment: .center
                    )
                }
                .background(Color(white: 0.12))
                .onAppear {
                    viewportSize = geo.size
                    fitToWindow(available: geo.size)
                }
                .onChange(of: geo.size) { _, newSize in
                    viewportSize = newSize
                    fitToWindow(available: newSize)
                }
                .onChange(of: preset) { oldPreset, newPreset in
                    guard !isApplyingHistory, !isTransformingImage else { return }
                    transformCoordinator.recordUserCropEdit()
                    pushHistory(rect: cropRect, preset: oldPreset)
                    applyRatio(newPreset.ratio(imageSize: imageSize))
                }
                .onChange(of: selectedCustom) { _, newCustom in
                    guard !isApplyingHistory, !isTransformingImage else { return }
                    if let newCustom {
                        transformCoordinator.recordUserCropEdit()
                        applyRatio(newCustom.ratio)
                    }
                }
                .onChange(of: cropRect) { _, _ in
                    if !isApplyingTransform {
                        transformCoordinator.recordUserCropEdit()
                    }
                }
            }

            Divider()
            bottomBar
        }
        .background(Color(white: 0.12))
        .focusable()
        .focusEffectDisabled()
        .onKeyPress(keys: ["r"]) { press in
            guard !isTransformingImage else { return .handled }
            cyclePreset(forward: !press.modifiers.contains(.shift))
            return .handled
        }
        .onKeyPress(keys: ["1", "2", "3", "4", "5", "6"]) { press in
            guard !isTransformingImage else { return .handled }
            selectPreset(byDigit: press.characters)
            return .handled
        }
        .onKeyPress(keys: ["z"]) { press in
            guard press.modifiers.contains(.command) else { return .ignored }
            guard !isTransformingImage else { return .handled }
            if press.modifiers.contains(.shift) {
                redo(); return .handled
            }
            undo(); return .handled
        }
        .onDisappear {
            cancelPendingTransform()
        }
        .environment(\.colorScheme, .dark)
        .preferredColorScheme(.dark)
    }

    private func handleCancel() {
        cancelPendingTransform()
        onCancel()
    }

    private func cancelPendingTransform() {
        transformCoordinator.cancelPendingTransform()
    }

    private func commit() {
        guard !isTransformingImage else { return }
        onCommit(
            didTransformImage ? displayImage : nil,
            isIdentityCrop ? nil : cropRect,
            committedOutputSize
        )
    }

    private func pushHistory(rect: CGRect, preset: CropPreset) {
        undoStack.append((rect, preset))
        redoStack.removeAll()
    }

    private func undo() {
        guard !isTransformingImage else { return }
        guard let snapshot = undoStack.popLast() else { return }
        transformCoordinator.recordUserCropEdit()
        redoStack.append((cropRect, preset))
        isApplyingHistory = true
        cropRect = snapshot.0
        preset = snapshot.1
        DispatchQueue.main.async { isApplyingHistory = false }
    }

    private func redo() {
        guard !isTransformingImage else { return }
        guard let snapshot = redoStack.popLast() else { return }
        transformCoordinator.recordUserCropEdit()
        undoStack.append((cropRect, preset))
        isApplyingHistory = true
        cropRect = snapshot.0
        preset = snapshot.1
        DispatchQueue.main.async { isApplyingHistory = false }
    }

    private func cyclePreset(forward: Bool) {
        guard !isTransformingImage else { return }
        let cases = CropPreset.allCases
        guard let idx = cases.firstIndex(of: preset) else { return }
        let next = forward
            ? (idx + 1) % cases.count
            : (idx - 1 + cases.count) % cases.count
        preset = cases[next]
    }

    private func selectPreset(byDigit digit: String) {
        guard !isTransformingImage else { return }
        guard let n = Int(digit), (1...CropPreset.allCases.count).contains(n) else { return }
        preset = CropPreset.allCases[n - 1]
    }

    private var bottomBar: some View {
        HStack(spacing: 12) {
            Text("\(Int(zoomScale * 100))%")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 44)

            Toggle("Snap handles to image edges", isOn: $snapEnabled)
                .toggleStyle(.checkbox)
                .controlSize(.small)
                .help("When dragging a crop handle near the image boundary, snap it exactly to that edge. Hold ⌘ while dragging to temporarily disable.")
            Text("Hold ⌘ while dragging to disable temporarily.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)

            Spacer()

            outputResizeControls
                .disabled(isTransformingImage)

            Divider().frame(height: 18)

            if !isIdentityCrop {
                Button("Revert to Original") {
                    guard !isTransformingImage else { return }
                    cropRect = CGRect(origin: .zero, size: imageSize)
                    preset = .freeform
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isTransformingImage)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
    }

    private var outputResizeControls: some View {
        HStack(spacing: 8) {
            Toggle("Resize output", isOn: resizeOutputBinding)
                .toggleStyle(.checkbox)
                .controlSize(.small)

            if resizeOutputEnabled {
                outputDimensionField(draft: $outputWidthDraft, field: .width)
                    .help("Output width in pixels")
                Text("×")
                    .foregroundStyle(.secondary)
                    .font(.system(size: 12))
                outputDimensionField(draft: $outputHeightDraft, field: .height)
                    .help("Output height in pixels")
                Text("px")
                    .foregroundStyle(.secondary)
                    .font(.system(size: 11))

                Button {
                    outputAspectLocked.toggle()
                    if outputAspectLocked {
                        commitOutputDraft(for: .width)
                    }
                } label: {
                    Image(systemName: outputAspectLocked ? "lock.fill" : "lock.open")
                        .font(.system(size: 11, weight: .medium))
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.borderless)
                .help(outputAspectLocked ? "Keep crop aspect ratio" : "Allow custom output ratio")
            }
        }
        .onChange(of: focusedOutputField) { oldField, newField in
            if let oldField, newField != oldField {
                commitOutputDraft(for: oldField)
            }
        }
    }

    @ViewBuilder
    private func outputDimensionField(draft: Binding<String>, field: OutputField) -> some View {
        TextField("", text: draft)
            .textFieldStyle(.roundedBorder)
            .controlSize(.small)
            .font(.system(size: 12, design: .monospaced))
            .multilineTextAlignment(.center)
            .frame(width: 62)
            .focused($focusedOutputField, equals: field)
            .onSubmit { commitOutputDraft(for: field) }
    }

    private var resizeOutputBinding: Binding<Bool> {
        Binding(
            get: { resizeOutputEnabled },
            set: { enabled in
                resizeOutputEnabled = enabled
                if enabled {
                    syncOutputDraftsToCrop()
                }
            }
        )
    }

    private var committedOutputSize: CGSize? {
        guard resizeOutputEnabled,
              let width = Int(outputWidthDraft),
              let height = Int(outputHeightDraft),
              width > 0,
              height > 0 else {
            return nil
        }
        return CGSize(width: width, height: height)
    }

    private func syncOutputDraftsToCrop() {
        outputWidthDraft = "\(max(1, Int(cropRect.width.rounded())))"
        outputHeightDraft = "\(max(1, Int(cropRect.height.rounded())))"
    }

    private func commitOutputDraft(for field: OutputField) {
        let rawWidth = max(1, Int(outputWidthDraft) ?? max(1, Int(cropRect.width.rounded())))
        let rawHeight = max(1, Int(outputHeightDraft) ?? max(1, Int(cropRect.height.rounded())))

        guard outputAspectLocked, cropRect.width > 0, cropRect.height > 0 else {
            outputWidthDraft = "\(rawWidth)"
            outputHeightDraft = "\(rawHeight)"
            return
        }

        let ratio = cropRect.width / cropRect.height
        switch field {
        case .width:
            outputWidthDraft = "\(rawWidth)"
            outputHeightDraft = "\(max(1, Int((CGFloat(rawWidth) / ratio).rounded())))"
        case .height:
            outputHeightDraft = "\(rawHeight)"
            outputWidthDraft = "\(max(1, Int((CGFloat(rawHeight) * ratio).rounded())))"
        }
    }

    private func rotateCCW() {
        performImageTransform(.rotate90CCW)
    }

    private func flipHorizontal() {
        performImageTransform(.flipHorizontal)
    }

    private func performImageTransform(_ transform: CropImageTransform) {
        transformCoordinator.startTransform(
            transform,
            canTransformImage: canTransformImage,
            inputImage: displayImage,
            inputSize: imageSize,
            inputCropRect: cropRect
        ) { newImage, newCropRect in
            isApplyingTransform = true
            displayImage = newImage
            cropRect = newCropRect
            didTransformImage = true
            selectedCustom = nil
            // History is not tracked across transforms in v1: undo after a rotate
            // would need to also roll back the displayImage, not just the rect.
            undoStack.removeAll()
            redoStack.removeAll()
            if transform == .rotate90CCW, viewportSize.width > 0, viewportSize.height > 0 {
                fitToWindow(available: viewportSize)
            }
            DispatchQueue.main.async { isApplyingTransform = false }
        }
    }

    private func fitToWindow(available: CGSize) {
        guard imageSize.width > 0, imageSize.height > 0,
              available.width > 0, available.height > 0 else { return }
        zoomScale = Self.fitScale(imageSize: imageSize, available: available)
    }

    /// Re-fit the current crop rect to enforce a new aspect ratio, keeping
    /// the center fixed and clamping to the image bounds. Called when either
    /// the built-in preset or the active custom ratio changes.
    private func applyRatio(_ ratio: CGFloat?) {
        guard let ratio else { return }
        let center = CGPoint(x: cropRect.midX, y: cropRect.midY)
        let currentRatio = cropRect.width / max(cropRect.height, 1)
        var newW = cropRect.width
        var newH = cropRect.height
        if currentRatio > ratio {
            newW = cropRect.height * ratio
        } else {
            newH = cropRect.width / ratio
        }
        var newRect = CGRect(x: center.x - newW / 2, y: center.y - newH / 2, width: newW, height: newH)
        if newRect.minX < 0 { newRect.origin.x = 0 }
        if newRect.minY < 0 { newRect.origin.y = 0 }
        if newRect.maxX > imageSize.width { newRect.origin.x = imageSize.width - newRect.width }
        if newRect.maxY > imageSize.height { newRect.origin.y = imageSize.height - newRect.height }
        cropRect = newRect
    }
}
