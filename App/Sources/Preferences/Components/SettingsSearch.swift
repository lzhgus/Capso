import Foundation

enum SettingsSearch {
    struct Entry: Hashable {
        let tab: PreferencesTab
        let group: String
        let label: String
        let sublabel: String?
        let keywords: [String]
        let targetsGroup: Bool

        init(_ tab: PreferencesTab, _ group: String, _ label: String, _ sublabel: String? = nil,
             keywords: [String] = [], targetsGroup: Bool = false) {
            self.tab = tab
            self.group = group
            self.label = label
            self.sublabel = sublabel
            self.keywords = keywords
            self.targetsGroup = targetsGroup
        }
    }

    static func matches(
        _ query: String,
        includeUpdates: Bool,
        includeCloud: Bool = false,
        localize: (String) -> String = { NSLocalizedString($0, comment: "") }
    ) -> [Entry] {
        func fold(_ text: String) -> String {
            text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        }

        let words = fold(query).split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return [] }
        let phrase = words.joined(separator: " ")

        var prefixes: [Entry] = []
        var contains: [Entry] = []
        var others: [Entry] = []
        for entry in index {
            if !includeCloud && (entry.tab == .cloud || entry == agentUploads) { continue }
            if !includeUpdates && entry.group == "Updates" { continue }
            let labels = [fold(entry.label), fold(localize(entry.label))]
            let keys = [entry.group, entry.tab.title, entry.sublabel].compactMap { $0 } + entry.keywords
            let fields = labels + keys.flatMap { [fold($0), fold(localize($0))] }
            guard words.allSatisfy({ word in fields.contains { $0.contains(word) } }) else { continue }
            if labels.contains(where: { $0.hasPrefix(phrase) }) {
                prefixes.append(entry)
            } else if labels.contains(where: { $0.contains(phrase) }) {
                contains.append(entry)
            } else {
                others.append(entry)
            }
        }
        return prefixes + contains + others
    }

    private static let agentUploads = Entry(.agents, "Privacy", "Allow Upload Requests",
        "Ask every time before sharing a screenshot or recording on Capso Cloud.")

    static let index: [Entry] = [
        .init(.general, "Language", "Interface Language", keywords: ["System Default", "语言", "語言"]),
        .init(.general, "Startup", "Launch at Login", "Start Capso when you log in"),
        .init(.general, "Startup", "Show Menu Bar Icon", "Hide for a minimalist menu bar — shortcuts still work"),
        .init(.general, "Menu Bar Icon Click", "Left Click", "What a click on the menu bar icon does"),
        .init(.general, "Menu Bar Icon Click", "Right Click",
              "Also applies to Control-click. Option-click always shows the menu."),
        .init(.general, "Menu Bar Icon Click", "Menu Bar Items", keywords: ["Customize…", "reorder"]),
        .init(.general, "Automation", "Automation URLs",
              "Allow Alfred, Raycast, Shortcuts, and other apps to trigger captures"),
        .init(.general, "Automation", "Supported URLs", "View all commands for Raycast, Alfred, and Shortcuts"),
        .init(.general, "Sound", "Shutter Sound", "Play sound after capture"),
        .init(.general, "Privacy", "Offline Mode",
              "Disable update checks, Cloud Share, and online translation",
              keywords: ["Managed by your organization", "Relaunch"]),
        .init(.general, "Updates", "Automatically Check for Updates", "Look for new versions in the background"),
        .init(.general, "Updates", "Check Frequency"),
        .init(.general, "Updates", "Automatically Install Updates", "Install updates in the background when available"),
        .init(.general, "Updates", "Check for Updates", "Look for a new version now"),
        .init(.general, "History", "Save to History", "Automatically save all captures"),
        .init(.general, "History", "Keep History", "Auto-delete older captures"),
        .init(.general, "Diagnostics", "Diagnostic Logging", "Write local troubleshooting logs when enabled"),
        .init(.general, "Diagnostics", "Diagnostic Logs", "Open Capso's local log folder"),
        .init(.general, "Diagnostics", "Crash Reports", "Open macOS DiagnosticReports"),
        .init(.general, "About", "Version"),
        .init(.general, "About", "Report a Bug", "Found something broken?"),
        .init(.general, "About", "Request a Feature", "Have an idea?"),
        .init(.general, "About", "Source Code", "View on GitHub"),
        .init(.general, "About", "Follow on X", "Updates from @lzhgus"),
        .init(.general, "More Apps", "More Apps", targetsGroup: true),

        .init(.permissions, "Privacy & Security", "Screen Recording", "Required for screenshots and recording"),
        .init(.permissions, "Privacy & Security", "Accessibility", "Required for selected text translation"),
        .init(.permissions, "Privacy & Security", "Input Monitoring", "Required to show key presses while recording"),
        .init(.permissions, "Privacy & Security", "Camera", "Required for camera overlay"),
        .init(.permissions, "Privacy & Security", "Microphone", "Required for microphone recording"),

        .init(.screenshots, "After Capture", "Show Preview", "Display thumbnail with quick actions"),
        .init(.screenshots, "After Capture", "Open Editor After Capture",
              "Copy or save from the editor instead of the preview"),
        .init(.screenshots, "After Capture", "Copy to Clipboard", "Copy screenshot immediately"),
        .init(.screenshots, "After Capture", "Clipboard Content",
              keywords: [
                  "Clipboard Format", "PNG", "JPEG", "TIFF", "File Path",
                  "Copy image data to the clipboard", "Copy the saved path, or keep a temporary file for 24 hours",
              ]),
        .init(.screenshots, "After Capture", "Auto Save", "Save to file automatically"),
        .init(.screenshots, "Capture", "Show Cursor", "Include the mouse pointer in screenshots"),
        .init(.screenshots, "Capture", "Dim Screen While Selecting"),
        .init(.screenshots, "Capture", "Capture Window Shadow", "Include shadow in window captures"),
        .init(.screenshots, "Capture", "Show Magnifier", "Show pixel magnifier and color value while selecting"),
        .init(.screenshots, "Timestamp", "Add Timestamp",
              "Draw the capture time onto screenshots",
              keywords: ["Position", "Format", "Color", "Font Size"]),
        .init(.screenshots, "Annotate Window Toolbar", "Annotate Window Toolbar",
              keywords: ["reorder", "hidden tools"],
              targetsGroup: true),
        .init(.screenshots, "Beautify", "Beautify Every Screenshot",
              "Uses the background, padding, corners and shadow last set in the editor's Beautify panel"),
        .init(.screenshots, "Self-Timer", "Default Duration", "Delay before the screenshot fires"),
        .init(.screenshots, "Self-Timer", "Tick Sound", "Play a sound on each second of the countdown"),
        .init(.screenshots, "Capture Presets", "Capture Presets",
              "Constrain area capture to preset aspect ratios or fixed sizes",
              keywords: ["Add Custom Preset", "Aspect Ratio", "Fixed Size"]),

        .init(.recording, "Cursor", "Show Cursor"),
        .init(.recording, "Cursor", "Highlight Clicks", "Radial pulse on mouse click"),
        .init(.recording, "Cursor", "Show Key Presses", keywords: ["Input Monitoring", "keyboard overlay"]),
        .init(.recording, "Behavior", "Frame Rate",
              "60 fps looks smoother but makes larger files. Doesn't apply to GIFs."),
        .init(.recording, "Behavior", "Show Countdown", "3-second countdown before recording"),
        .init(.recording, "Behavior", "Hide Desktop Icons", "Cover desktop icons with the wallpaper while recording"),
        .init(.recording, "Behavior", "Open Editor After Recording", "Edit, trim, and add effects before exporting"),
        .init(.recording, "Behavior", "Copy to Clipboard", "Copy the finished recording as an MP4 or GIF file"),
        .init(.recording, "Behavior", "Remember Last Recording Area"),
        .init(.recording, "Camera PiP", "Fade on Hover",
              "Solid until you hover — then nearly transparent so you can see behind it. Stays solid in fullscreen. Recorded output matches what you see."),
        .init(.recording, "Camera PiP", "Click Through PiP",
              "While the pointer is over the small camera view, clicks pass through to whatever is behind it. Independent of Fade on Hover. Never applies in fullscreen."),

        .init(.quickAccess, "Position", "Preview Position", "Where the floating preview appears", targetsGroup: true),
        .init(.quickAccess, "Position", "Card size"),
        .init(.quickAccess, "Position", "Follow Pointer Across Displays"),
        .init(.quickAccess, "Trackpad", "Swipe Gestures",
              "Swipe a preview toward the screen edge to close it, or down to tuck it away"),
        .init(.quickAccess, "Auto-Close", "Auto-Close Preview", "Dismiss after timeout"),
        .init(.quickAccess, "Auto-Close", "Close After"),
        .init(.quickAccess, "Auto-Close", "Close After Dragging", "Close the preview once it's dropped into another app"),

        .init(.cloudShare, "Cloud Share", "Cloud Share",
              keywords: [
                  "Set up Cloud Share", "Status", "Behavior", "Actions", "Provider", "Public URL Prefix",
                  "Bucket", "Region / Endpoint", "Path Prefix", "Automatically Upload New Captures",
                  "Copy Link When Upload Starts", "Change Provider", "Test Connection", "Reset Configuration",
                  "credentials",
              ],
              targetsGroup: true),

        .init(.cloud, "Account", "Account", keywords: [
            "Capso Cloud", "Sign In…", "Login", "Email", "Send Code", "Sign Out", "Subscription", "Subscribe Monthly", "Subscribe for One Year",
            "Devices", "This Mac", "Rename Mac", "Sign Out…", "Choose a Mac to sign out",
            "Manage…", "Request a Refund…", "Renew for One Year", "Contact Us…",
            "Changed your mind?", "Not happy with it?", "Problem with a payment?",
            "Monthly", "One year", "Sign in to use Capso Cloud",
            "Sign out of Capso Cloud on this Mac?", "Still confirming. This can take a minute.",
        ], targetsGroup: true),

        .init(.agents, "", "Allow AI agents to use Capso",
              "Read screenshots and annotations, and capture windows open on the current desktop", keywords: ["MCP"]),
        .init(.agents, "Connections", "Claude Code", keywords: ["MCP", "Connect"]),
        .init(.agents, "Connections", "Codex", keywords: ["MCP", "Connect"]),
        .init(.agents, "Connections", "Grok Build (Cursor)", keywords: ["MCP", "Connect", "Grok", "Cursor"]),
        .init(.agents, "Connections", "Other Clients", keywords: ["MCP", "Copy Configuration"]),
        .init(.agents, "Approved Agents", "Approved Agents", keywords: ["Remove", "Signer"], targetsGroup: true),
        .init(.agents, "Privacy", "Hide Credentials", "Try to hide credentials in images and text. Some may be missed."),
        agentUploads,

        .init(.export, "Quality", "Export Quality", "Applies to video and GIF exports", targetsGroup: true),
        .init(.export, "Quality", "Video Codec", "HEVC creates smaller files; H.264 is most compatible"),
        .init(.export, "Quality", "Screenshot Format",
              "HEIC produces the smallest files; PNG is lossless",
              keywords: ["JPEG", "Screenshot Quality"]),
        .init(.export, "Save Location", "Export To"),
        .init(.export, "Save Location", "Monthly Screenshot Folders", "Save screenshots into yyyy-MM subfolders"),
        .init(.export, "Save Location", "Screenshot Filename",
              "Extension is added automatically",
              keywords: ["Filename Tokens", "Preview"],
              targetsGroup: true),
        .init(.export, "Opened Images", "When Saving an Opened Image",
              "Applies to images opened from Finder or the Open Image panel"),

        .init(.ocr, "Text Recognition", "Keep Line Breaks", "Keep each line as recognized. Turn off to join wrapped text into paragraphs.", keywords: ["OCR"]),
        .init(.ocr, "Text Recognition", "Detect Links", "Auto-detect and linkify URLs", keywords: ["OCR"]),
        .init(.ocr, "Translation", "Target Language", "Language to translate text into"),
        .init(.ocr, "Translation", "Second Language", "Used when the original is already in the target language."),
        .init(.ocr, "Translation", "Provider",
              keywords: [
                  "API Key", "Stored in Keychain", "Endpoint", "Model", "Connection", "Test Connection",
                  "On-device Apple Translation only in Offline Mode",
              ]),
        .init(.ocr, "Translation", "Auto-Copy Translation", "Copy result to clipboard automatically"),
        .init(.ocr, "Translation", "Show Original Text", "Display source text alongside translation"),
        .init(.ocr, "Translation", "Auto-Dismiss", "When to close the translation panel"),

        .init(.shortcuts, "Customizable Shortcuts", "All-in-One",
              keywords: ["Swap All-in-One and Capture Area shortcuts", "Open Keyboard Settings", "Use ⇧⌘3 / ⇧⌘4 / ⇧⌘5"]),
        .init(.shortcuts, "Customizable Shortcuts", "Capture Area"),
        .init(.shortcuts, "Customizable Shortcuts", "Capture Fullscreen"),
        .init(.shortcuts, "Customizable Shortcuts", "Capture Window"),
        .init(.shortcuts, "Customizable Shortcuts", "Capture Text (OCR)"),
        .init(.shortcuts, "Customizable Shortcuts", "Scrolling Capture",
              keywords: ["滚动", "滚动截图", "长截图", "长图", "長截圖", "長圖", "gundong", "long screenshot", "full page"]),
        .init(.shortcuts, "Customizable Shortcuts", "Self-Timer"),
        .init(.shortcuts, "Customizable Shortcuts", "Capture Area to Clipboard"),
        .init(.shortcuts, "Customizable Shortcuts", "Capture and Share to Cloud"),
        .init(.shortcuts, "Customizable Shortcuts", "Capture Area & Annotate"),
        .init(.shortcuts, "Customizable Shortcuts", "Capture Area & Pin"),
        .init(.shortcuts, "Customizable Shortcuts", "Pin from Clipboard"),
        .init(.shortcuts, "Customizable Shortcuts", "Edit Clipboard Image"),
        .init(.shortcuts, "Customizable Shortcuts", "Hide / Show All Pins"),
        .init(.shortcuts, "Customizable Shortcuts", "Capture & Translate"),
        .init(.shortcuts, "Customizable Shortcuts", "Translate Selected Text"),
        .init(.shortcuts, "Customizable Shortcuts", "Translate Typed Text"),
        .init(.shortcuts, "Customizable Shortcuts", "Capture Previous Area"),
        .init(.shortcuts, "Customizable Shortcuts", "Adjust Previous Area"),
        .init(.shortcuts, "Customizable Shortcuts", "Record Area"),
        .init(.shortcuts, "Customizable Shortcuts", "Record Full Screen"),
        .init(.shortcuts, "Customizable Shortcuts", "Screenshot History"),
        .init(.shortcuts, "Contextual Shortcuts", "Contextual Shortcuts",
              keywords: ["Center 1:1 from click", "Selection", "Quick Access", "Window Capture", "All-in-One"],
              targetsGroup: true),
        .init(.shortcuts, "Annotation Tools", "Annotation Tools",
              keywords: [
                  "Press 1–9 or ⌘1–⌘9 to select the first nine tools in the toolbar. Letter shortcuts stay the same.",
                  "Number keys", "数字键", "數字鍵", "Select", "Arrow", "Line", "Rectangle", "Ellipse", "Text",
                  "Draw", "Pixelate / Blur", "Counter", "Highlighter", "Spotlight", "Magnifier",
              ], targetsGroup: true),
    ]
}
