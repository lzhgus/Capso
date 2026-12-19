// Packages/MotionKit/Sources/MotionKit/BuiltInMotionTemplates.swift

import EditorKit
import Foundation

/// Errors thrown when resolving an HTML motion template.
public enum BuiltInMotionTemplateError: Error, LocalizedError, Sendable, Equatable {
    case templateNotFound(String)
    case resourceLoadFailed(String)

    public var errorDescription: String? {
        switch self {
        case .templateNotFound(let id):
            return "HTML motion template '\(id)' was not found."
        case .resourceLoadFailed(let name):
            return "Failed to load bundled HTML motion template resource '\(name)'."
        }
    }
}

/// Descriptor and pre-parsed metadata for a bundled offline HTML motion template.
public struct BuiltInMotionTemplate: Sendable, Identifiable, Equatable {
    public let id: String
    public let name: String
    public let description: String
    public let category: String
    public let resourceName: String
    public let defaultDuration: TimeInterval
    public let defaultRect: NormalizedRect
    public let html: String
    public let schema: [HTMLParamSchema]

    public var defaultParameters: [String: HTMLParamValue] {
        HTMLMotionContract.defaultParameters(from: schema)
    }

    public init(
        id: String,
        name: String,
        description: String,
        category: String,
        resourceName: String,
        defaultDuration: TimeInterval,
        defaultRect: NormalizedRect,
        html: String,
        schema: [HTMLParamSchema]
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.category = category
        self.resourceName = resourceName
        self.defaultDuration = defaultDuration
        self.defaultRect = defaultRect
        self.html = html
        self.schema = schema
    }

    /// Creates a ready-to-insert `HTMLOverlayPayload` populated with this template's defaults.
    public func makeDefaultPayload(rect: NormalizedRect? = nil) -> HTMLOverlayPayload {
        HTMLOverlayPayload(
            templateID: id,
            customHTMLContent: nil,
            parameters: defaultParameters,
            rect: rect ?? defaultRect
        )
    }
}

/// Registry of the 6 built-in offline HTML motion templates bundled with `MotionKit`.
public enum BuiltInMotionTemplates: Sendable {

    public static let titleCardID = "title-card"
    public static let lowerThirdID = "lower-third"
    public static let calloutBadgeID = "callout-badge"
    public static let stepIndicatorID = "step-indicator"
    public static let commandBannerID = "command-banner"
    public static let endCardID = "end-card"

    private struct TemplateSpec: Sendable {
        let id: String
        let name: String
        let description: String
        let category: String
        let resourceName: String
        let defaultDuration: TimeInterval
        let defaultRect: NormalizedRect
    }

    private static let specs: [TemplateSpec] = [
        TemplateSpec(
            id: titleCardID,
            name: "Chapter Title Card",
            description: "Bold chapter title and subtitle with a sliding accent rule.",
            category: "Titles",
            resourceName: "title-card",
            defaultDuration: 3.5,
            defaultRect: .fullFrame
        ),
        TemplateSpec(
            id: lowerThirdID,
            name: "Lower Third",
            description: "Speaker or feature nameplate anchored cleanly in the lower corner.",
            category: "Titles",
            resourceName: "lower-third",
            defaultDuration: 4.0,
            defaultRect: NormalizedRect(x: 0.03, y: 0.70, width: 0.56, height: 0.25)
        ),
        TemplateSpec(
            id: calloutBadgeID,
            name: "Highlight Callout Badge",
            description: "Attention-grabbing tip badge with icon ring and detail text.",
            category: "Callouts",
            resourceName: "callout-badge",
            defaultDuration: 3.5,
            defaultRect: NormalizedRect(x: 0.54, y: 0.06, width: 0.42, height: 0.22)
        ),
        TemplateSpec(
            id: stepIndicatorID,
            name: "Step Indicator",
            description: "Tutorial step counter (01 / 04) with title and progress bar.",
            category: "Tutorials",
            resourceName: "step-indicator",
            defaultDuration: 4.0,
            defaultRect: NormalizedRect(x: 0.03, y: 0.04, width: 0.48, height: 0.22)
        ),
        TemplateSpec(
            id: commandBannerID,
            name: "Command Banner",
            description: "Keycap shortcut or terminal command banner with dark, light, and terminal themes.",
            category: "Tutorials",
            resourceName: "command-banner",
            defaultDuration: 3.0,
            defaultRect: NormalizedRect(x: 0.16, y: 0.74, width: 0.68, height: 0.20)
        ),
        TemplateSpec(
            id: endCardID,
            name: "End Card / CTA",
            description: "Closing call-to-action card with headline, subtext, and URL pill.",
            category: "Outro",
            resourceName: "end-card",
            defaultDuration: 4.5,
            defaultRect: .fullFrame
        ),
    ]

    /// All 6 built-in offline templates, loaded and parsed from `Bundle.module`.
    public static let all: [BuiltInMotionTemplate] = {
        specs.compactMap { spec in
            guard let html = loadBundledHTML(resourceName: spec.resourceName) else {
                return nil
            }
            let schema = (try? HTMLMotionContract.parseSchema(from: html)) ?? []
            return BuiltInMotionTemplate(
                id: spec.id,
                name: spec.name,
                description: spec.description,
                category: spec.category,
                resourceName: spec.resourceName,
                defaultDuration: spec.defaultDuration,
                defaultRect: spec.defaultRect,
                html: html,
                schema: schema
            )
        }
    }()

    private static let byID: [String: BuiltInMotionTemplate] = {
        Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
    }()

    /// Looks up a built-in template by identifier (accepts either `"title-card"` or `"title-card.html"`).
    public static func template(id: String) -> BuiltInMotionTemplate? {
        let normalized = normalizeTemplateID(id)
        return byID[normalized]
    }

    /// Returns the raw HTML string for a built-in template identifier.
    public static func html(forTemplateID id: String) -> String? {
        template(id: id)?.html
    }

    /// Returns the parsed `[HTMLParamSchema]` for a built-in template identifier.
    public static func schema(forTemplateID id: String) -> [HTMLParamSchema] {
        template(id: id)?.schema ?? []
    }

    /// Returns a default `HTMLOverlayPayload` for the given built-in template identifier.
    public static func defaultPayload(forTemplateID id: String) -> HTMLOverlayPayload? {
        template(id: id)?.makeDefaultPayload()
    }

    /// Resolves and validates the HTML source for an `HTMLOverlayPayload`.
    /// Custom imported HTML is validated statically via `HTMLMotionValidator` before rendering.
    public static func resolveHTML(for payload: HTMLOverlayPayload) throws -> (html: String, schema: [HTMLParamSchema]) {
        if let customHTML = payload.customHTMLContent,
           !customHTML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            try HTMLMotionValidator.validate(html: customHTML)
            let schema = try HTMLMotionContract.parseSchema(from: customHTML)
            return (customHTML, schema)
        }

        guard let builtIn = template(id: payload.templateID) else {
            throw BuiltInMotionTemplateError.templateNotFound(payload.templateID)
        }
        return (builtIn.html, builtIn.schema)
    }

    // MARK: - Private Helpers

    private static func normalizeTemplateID(_ rawID: String) -> String {
        let trimmed = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasSuffix(".html") {
            return String(trimmed.dropLast(5))
        }
        return trimmed
    }

    private static func loadBundledHTML(resourceName: String) -> String? {
        if let url = Bundle.module.url(forResource: resourceName, withExtension: "html"),
           let contents = try? String(contentsOf: url, encoding: .utf8) {
            return contents
        }
        if let url = Bundle.module.url(
            forResource: resourceName,
            withExtension: "html",
            subdirectory: "BuiltInTemplates"
        ),
           let contents = try? String(contentsOf: url, encoding: .utf8) {
            return contents
        }
        return nil
    }
}
