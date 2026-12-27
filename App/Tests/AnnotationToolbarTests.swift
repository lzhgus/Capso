import AnnotationKit
import AppKit
import CaptureKit
import SharedKit
import SwiftUI
import XCTest
@testable import Capso

@MainActor
final class AnnotationToolbarTests: XCTestCase {
    func testNaturalSizeDoesNotDependOnTool() throws {
        let suite = "AnnotationToolbarTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        func size(_ tool: AnnotationTool, mode: RedactionMode = .pixelate) -> CGSize {
            NSHostingView(rootView: toolbar(tool, mode: mode).defaultAppStorage(defaults)).fittingSize
        }

        // Exercise both the variable overflow glyph and a first row so short
        // that the options row sets the window's width.
        let tools = AnnotationTool.allCases
        let fullSize = size(.rectangle)
        XCTAssertEqual(fullSize.height, 108)
        for count in [0, 2, tools.count - 1] {
            let hidden = AnnotationTool.toolbarLayout.rawHidden(Set(tools.suffix(count)))
            defaults.set(hidden, forKey: AppSettings.annotationHiddenToolsKey)
            let expected = size(.rectangle)
            XCTAssertEqual(expected.height, fullSize.height)
            for tool in tools {
                XCTAssertEqual(size(tool), expected, "\(tool), hidden: \(hidden)")
            }
            XCTAssertEqual(size(.pixelate, mode: .solid), expected)
            var editing = toolbar(.arrow)
            editing.isEditingText = true
            XCTAssertEqual(NSHostingView(rootView: editing.defaultAppStorage(defaults)).fittingSize, expected)
        }
        XCTAssertLessThan(size(.rectangle).width, fullSize.width)
    }

    func testEditorOptionsStayAligned() throws {
        let width = NSHostingView(rootView: toolbar(.arrow)).fittingSize.width
        try checkOptionsLayout(regularWidth: width) { tool, mode, editing, _ in
            var view = self.toolbar(tool, mode: mode)
            view.isEditingText = editing
            return view
        }
    }

    func testAllInOneOptionsStayAligned() throws {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let session = AllInOneAnnotationSession(sourceImage: try XCTUnwrap(context.makeImage()), displayScale: 1)
        try checkOptionsLayout(regularWidth: CaptureChromeLayout.fullMainBarWidth) { tool, mode, editing, width in
            session.currentTool = tool
            session.redactionMode = mode
            session.isEditingText = editing
            let count = CaptureChromeLayout.visibleToolCount(availableWidth: width, totalTools: AnnotationTool.allCases.count)
            let state = CaptureAllInOneChromeState(presets: [.freeform], activePreset: .freeform, visibleToolCount: count)
            return CaptureAllInOneChromeView(state: state, session: session, onAction: { _ in }, onPresetSelected: { _ in })
        }
    }

    private struct Positions: Equatable {
        let swatchX: CGFloat
        let sliderX: CGFloat
    }

    private func checkOptionsLayout<Content: View>(
        regularWidth: CGFloat,
        makeView: (AnnotationTool, RedactionMode, Bool, CGFloat) -> Content
    ) throws {
        let narrowWidth: CGFloat = 619
        let wideWidth: CGFloat = 1040

        // Measure the real hit targets inside the live options scroll view.
        func anchors(in view: NSView) -> [NSView] {
            (view is FloatingTooltipAnchorView ? [view] : []) + view.subviews.flatMap(anchors)
        }

        func positions(
            _ tool: AnnotationTool, width: CGFloat, mode: RedactionMode = .pixelate, editing: Bool = false
        ) throws -> Positions {
            let host = NSHostingView(rootView: makeView(tool, mode, editing, width).frame(width: width))
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: .borderless,
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            window.contentView = host
            window.orderFront(nil)
            defer { window.close() }
            host.layoutSubtreeIfNeeded()
            let slider = try XCTUnwrap(anchors(in: host).first { $0.bounds.width == 92 })
            let scroll = try XCTUnwrap(slider.enclosingScrollView)
            let document = try XCTUnwrap(scroll.documentView)
            let controls = anchors(in: document)
            func frame(_ view: NSView) -> NSRect { view.convert(view.bounds, to: host) }
            let firstColor = try XCTUnwrap(controls.first { $0.bounds.width == 21 })
            let last = try XCTUnwrap(controls.max { frame($0).maxX < frame($1).maxX })
            if width == narrowWidth {
                XCTAssertGreaterThan(document.bounds.width, scroll.contentView.bounds.width)
                XCTAssertTrue(frame(scroll).contains(frame(firstColor)))
                last.scrollToVisible(last.bounds)
                host.layoutSubtreeIfNeeded()
                XCTAssertTrue(frame(scroll).contains(frame(last)))
            } else {
                XCTAssertLessThanOrEqual(document.bounds.width, scroll.contentView.bounds.width + 1)
                if tool == .arrow && !editing && width == wideWidth {
                    // The segmented control has 2 pt of padding after its last button.
                    XCTAssertEqual(frame(firstColor).minX, width - frame(last).maxX - 2, accuracy: 1)
                }
            }
            return Positions(swatchX: frame(firstColor).minX, sliderX: frame(slider).minX)
        }

        for width in [regularWidth, wideWidth] {
            let expected = try positions(.arrow, width: width)
            for tool in AnnotationTool.allCases {
                XCTAssertEqual(try positions(tool, width: width), expected, "\(tool)")
            }
            XCTAssertEqual(try positions(.pixelate, width: width, mode: .solid), expected)
            XCTAssertEqual(try positions(.arrow, width: width, editing: true), expected)
        }
        _ = try positions(.arrow, width: narrowWidth)
    }

    func testSteppedSliderSnapsFromLowerBoundAndClampsWithoutDuplicateWrites() {
        var current: CGFloat = 3
        var writes: [CGFloat] = []
        let slider = SteppedSlider(
            value: Binding(get: { current }, set: {
                current = $0
                writes.append($0)
            }),
            range: 3...11,
            step: 2
        )
        let binding = slider.steppedValue
        for proposed: CGFloat in [3.9, 4, 4.8, 5.9, 6.1, 13, 14, -1, 2] {
            binding.wrappedValue = proposed
        }
        XCTAssertEqual(writes, [5, 7, 11, 3])
        XCTAssertEqual(binding.wrappedValue, 3)
    }

    private func toolbar(_ tool: AnnotationTool, mode: RedactionMode = .pixelate) -> AnnotationToolbar {
        AnnotationToolbar(
            currentTool: .constant(tool),
            currentColor: .constant(.red),
            lineWidth: .constant(tool == .text ? 48 : 12),
            strokePattern: .constant(.solid),
            arrowHead: .constant(.standard),
            filled: .constant(false),
            textFillEnabled: .constant(false),
            textOutlineEnabled: .constant(false),
            textStrokeEnabled: .constant(true),
            redactionMode: .constant(mode),
            loupeMagnification: .constant(2),
            showsLoupeMagnification: tool == .loupe,
            isAutoRedacting: false, onAutoRedact: {},
            showBeautifyPanel: .constant(false),
            canUndo: true, canRedo: true, onUndo: {}, onRedo: {},
            onSave: {}, onCopy: {}, onPin: {}, isUploading: false, activity: nil, onUpload: {},
            dragThumbnail: NSImage(size: NSSize(width: 10, height: 10)),
            onPrepareDrag: {}, onDragFileURL: { nil }, onDragPreviewImage: { nil },
            onDragStarted: {}, onDragEnded: {}, isDragDisabled: false,
            onCancel: {}, onCrop: {}
        )
    }
}
