// Packages/AnnotationKit/Sources/AnnotationKit/Objects/CounterObject.swift
import AppKit
import CoreGraphics
import CoreText
import Foundation
import os
import SharedKit
import Synchronization

public final class CounterObject: AnnotationObject, TrackedAnnotationObject, @unchecked Sendable {
    private static let badgeStrokeColor = CGColor(gray: 0, alpha: 0.25)
    private static let whiteColor = CGColor(gray: 1, alpha: 1)

    private struct LabelCacheKey: Hashable {
        let number: Int
        let fontSizeBits: UInt64
    }

    private struct CachedLabel: @unchecked Sendable {
        let line: CTLine
        let width: CGFloat
        let baselineOffset: CGFloat
    }

    private static let labelCache = OSAllocatedUnfairLock(initialState: [LabelCacheKey: CachedLabel]())
    private static let maxLabelCacheEntries = 256

    public let id = ObjectID()
    internal let spatialTag = AnnotationMutationTracker.allocateTag()
    private let _mutationRevision = Atomic<UInt64>(0)
    internal var lastCapturedDragSessionID: UInt64 = 0

    internal var mutationRevision: UInt64 {
        _mutationRevision.load(ordering: .relaxed)
    }

    @inline(__always)
    private func willMutate() {
        AnnotationMutationTracker.willMutate(self)
    }

    @inline(__always)
    private func didMutate() {
        _mutationRevision.wrappingAdd(1, ordering: .relaxed)
        AnnotationMutationTracker.didMutate(tag: spatialTag)
    }

    public var style: StrokeStyle {
        willSet { willMutate() }
        didSet { didMutate() }
    }
    public var center: CGPoint {
        willSet { willMutate() }
        didSet { didMutate() }
    }
    public var tip: CGPoint? {
        willSet { willMutate() }
        didSet { didMutate() }
    }
    public var radius: CGFloat {
        willSet { willMutate() }
        didSet { didMutate() }
    }
    public var number: Int {
        willSet { willMutate() }
        didSet { didMutate() }
    }

    public static let arrowClearance: CGFloat = 6

    public init(center: CGPoint, tip: CGPoint? = nil, number: Int, radius: CGFloat = 20, style: StrokeStyle = StrokeStyle()) {
        self.center = center
        self.tip = tip
        self.number = number
        self.radius = radius
        self.style = style
    }

    public var hasArrow: Bool {
        guard let tip else { return false }
        let dx = tip.x - center.x
        let dy = tip.y - center.y
        let minDist = radius + Self.arrowClearance
        return dx * dx + dy * dy >= minDist * minDist
    }

    private var arrowLineWidth: CGFloat {
        max(2, min(style.lineWidth, radius * 0.28))
    }

    private var arrowHeadLength: CGFloat {
        max(10, arrowLineWidth * 3)
    }

    public var bounds: CGRect {
        let circle = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
        guard hasArrow, let tip else { return circle }
        return circle.union(CGRect(
            x: tip.x - arrowHeadLength,
            y: tip.y - arrowHeadLength,
            width: arrowHeadLength * 2,
            height: arrowHeadLength * 2
        ))
    }

    public func hitTest(point: CGPoint, threshold: CGFloat) -> Bool {
        let dx = point.x - center.x
        let dy = point.y - center.y
        let limit = radius + threshold
        if dx * dx + dy * dy <= limit * limit {
            return true
        }
        guard hasArrow, let tip else { return false }
        let maxDist = threshold + arrowLineWidth / 2
        return AnnotationGeometry.distanceSquaredToSegment(point: point, start: center, end: tip)
            <= maxDist * maxDist
    }

    private static func cachedLabel(number: Int, fontSize: CGFloat) -> CachedLabel {
        let key = LabelCacheKey(number: number, fontSizeBits: Double(fontSize).bitPattern)
        if let existing = labelCache.withLock({ $0[key] }) {
            return existing
        }

        let font = NSFont.safeSystemFont(ofSize: fontSize, weight: .bold)
        let attrs: [CFString: Any] = [
            kCTFontAttributeName: font as CTFont,
            kCTForegroundColorAttributeName: Self.whiteColor,
        ]
        let attrString = CFAttributedStringCreate(nil, "\(number)" as CFString, attrs as CFDictionary)!
        let line = CTLineCreateWithAttributedString(attrString)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        let baselineOffset = (ascent - descent) * 0.5
        let entry = CachedLabel(line: line, width: width, baselineOffset: baselineOffset)

        labelCache.withLock { cache in
            if cache.count >= maxLabelCacheEntries {
                cache.removeAll(keepingCapacity: true)
            }
            cache[key] = entry
        }
        return entry
    }

    public func render(in ctx: CGContext) {
        let circleRect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
        let color = style.color.cgColor

        ctx.saveGState()
        if hasArrow, let tip {
            ctx.setStrokeColor(color)
            ctx.setLineWidth(arrowLineWidth)
            ctx.setLineCap(.round)
            ctx.move(to: center)
            ctx.addLine(to: tip)
            ctx.strokePath()

            let angle = atan2(tip.y - center.y, tip.x - center.x)
            let headAngle: CGFloat = .pi / 6
            let hl = arrowHeadLength
            let p1 = CGPoint(
                x: tip.x - hl * cos(angle - headAngle),
                y: tip.y - hl * sin(angle - headAngle)
            )
            let p2 = CGPoint(
                x: tip.x - hl * cos(angle + headAngle),
                y: tip.y - hl * sin(angle + headAngle)
            )
            ctx.move(to: tip)
            ctx.addLine(to: p1)
            ctx.move(to: tip)
            ctx.addLine(to: p2)
            ctx.strokePath()
        }

        ctx.setFillColor(color)
        ctx.fillEllipse(in: circleRect)
        ctx.setStrokeColor(Self.badgeStrokeColor)
        ctx.setLineWidth(1.5)
        ctx.strokeEllipse(in: circleRect)

        let fontSize: CGFloat = number < 10 ? radius * 1.1 : radius * 0.85
        let label = Self.cachedLabel(number: number, fontSize: fontSize)
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        ctx.textPosition = CGPoint(
            x: center.x - label.width * 0.5,
            y: center.y + label.baselineOffset
        )
        CTLineDraw(label.line, ctx)
        ctx.restoreGState()
    }

    public func move(by delta: CGSize) {
        center = CGPoint(x: center.x + delta.width, y: center.y + delta.height)
        if let existingTip = tip {
            tip = CGPoint(x: existingTip.x + delta.width, y: existingTip.y + delta.height)
        }
    }

    public func copy() -> any AnnotationObject {
        CounterObject(center: center, tip: tip, number: number, radius: radius, style: style)
    }
}
