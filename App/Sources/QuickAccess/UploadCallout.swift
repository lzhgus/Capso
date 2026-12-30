import SwiftUI

/// The card can be narrower than a localized action. Keep the badge outside
/// its clipping bounds without changing the card's size or hit area.
struct UploadCallout<Content: View>: NSViewRepresentable {
    @ViewBuilder let content: Content

    func makeNSView(context: Context) -> Anchor { Anchor() }

    func updateNSView(_ anchor: Anchor, context: Context) {
        anchor.host.rootView = AnyView(content.frame(maxWidth: 380).fixedSize(horizontal: false, vertical: true))
        anchor.attach()
    }

    static func dismantleNSView(_ anchor: Anchor, coordinator: ()) { anchor.detach() }

    final class Anchor: NSView {
        let host = NSHostingView(rootView: AnyView(EmptyView()))
        private let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                    backing: .buffered, defer: false)

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            attach()
        }

        func attach() {
            guard let parent = window as? QuickAccessWindow else { detach(); return }
            if panel.parent !== parent {
                panel.isOpaque = false
                panel.backgroundColor = .clear
                panel.level = parent.level
                panel.contentView = host
                panel.hidesOnDeactivate = false
                parent.addChildWindow(panel, ordered: .above)
            }
            let frame = parent.frame
            let screen = parent.screen?.visibleFrame ?? frame.insetBy(dx: -400, dy: -100)
            let size = host.fittingSize
            let x = max(screen.minX, min(frame.midX - size.width / 2, screen.maxX - size.width))
            let above = frame.maxY + 8
            let y = above + size.height <= screen.maxY ? above : frame.minY - size.height - 8
            panel.setFrame(NSRect(origin: NSPoint(x: x, y: y), size: size).integral, display: true)
        }

        func detach() {
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
        }
    }
}

struct CloudFailureBadge: View {
    let problem: CloudUploadProblem
    let retry: () -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
            Text(problem.message).fixedSize(horizontal: false, vertical: true)
            if let action = problem.action {
                Button(action.title) { dismiss(); action.open() }
            } else {
                Button("Retry", action: retry)
            }
            Button(action: dismiss) { Image(systemName: "xmark") }.buttonStyle(.plain)
        }
        .font(.system(size: 12))
        .controlSize(.small)
        .padding(.horizontal, 14).padding(.vertical, 6)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 15))
    }
}

struct CloudCopiedBadge: View {
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            Text("Link copied")
        }
        .font(.system(size: 12))
        .padding(.horizontal, 14).padding(.vertical, 6)
        .background(.regularMaterial, in: Capsule())
    }
}
