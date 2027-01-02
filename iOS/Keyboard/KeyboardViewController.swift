import SwiftUI
import UIKit

final class KeyboardViewController: UIInputViewController {
    private var model: KeyboardModel!
    private var host: UIHostingController<KeyboardRootView>?
    private var heightConstraint: NSLayoutConstraint?
    /// Tells this controller's lines apart from an earlier or later one's.
    let instance = String(UUID().uuidString.prefix(4))

    override func viewDidLoad() {
        super.viewDidLoad()
        KeyboardDiagnostics.controllerLoaded(instance, needsGlobe: needsInputModeSwitchKey, fullAccess: hasFullAccess)
        model = KeyboardModel(controller: self)
        let root = KeyboardRootView(model: model)
        let host = UIHostingController(rootView: root)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        host.view.backgroundColor = .clear
        addChild(host)
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)
        self.host = host

        let height = view.heightAnchor.constraint(equalToConstant: KeyboardMetrics.height)
        height.priority = .defaultHigh
        height.isActive = true
        heightConstraint = height
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        KeyboardDiagnostics.log(L("键盘#\(instance) 出现", "Keyboard #\(instance) appearing"))
        model.appeared()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        KeyboardDiagnostics.log(L("键盘#\(instance) 消失（\(model.phaseDescription)）", "Keyboard #\(instance) disappeared (\(model.phaseDescription))"))
        model.disappeared()
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        KeyboardDiagnostics.memoryWarning(instance)
    }

    deinit {
        // iOS holds on to the view of every keyboard it has shown until the
        // process ends, and a new app gets a new keyboard in the same
        // process. Emptied, a kept view costs next to nothing; with the
        // panel in it, about 2.5 MB each time. An app that is closed doesn't
        // make the keyboard disappear first, so this is the only place that
        // sees all of them. In-keyboard recording's web view goes too.
        viewIfLoaded?.subviews.forEach { $0.removeFromSuperview() }
        SharedLog.add(L("键盘#\(instance) 释放", "Keyboard #\(instance) released"))
    }

    override func selectionDidChange(_ textInput: UITextInput?) {
        super.selectionDidChange(textInput)
        model.refreshSelection()
        // Copying in the field itself shows up on the next cursor move.
        model.refreshClipboard()
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        model.noteFieldChange()
        model.refreshReturnKey()
        model.refreshSelection()
        model.refreshClipboard()
    }

    // MARK: - Proxy helpers used by the model

    var proxy: UITextDocumentProxy { textDocumentProxy }

    /// Keyboards may open their own app (App Review 4.4.1), but
    /// `UIApplication.shared` is unavailable to extensions, so the
    /// application instance is found through the responder chain.
    func openContainingApp(_ url: URL) {
        var responder: UIResponder? = self
        let selector = NSSelectorFromString("openURL:options:completionHandler:")
        while let current = responder {
            if let application = current as? UIApplication, application.responds(to: selector) {
                typealias OpenURL = @convention(c) (AnyObject, Selector, NSURL, NSDictionary, Any?) -> Void
                let implementation = application.method(for: selector)
                let open = unsafeBitCast(implementation, to: OpenURL.self)
                open(application, selector, url as NSURL, NSDictionary(), nil)
                return
            }
            responder = current.next
        }
    }
}

enum KeyboardMetrics {
    static let height: CGFloat = 268
}

/// The strip the keys and mic use. On a screen that is regular both ways
/// (iPhone Duo open) they keep a phone keyboard's width instead of spreading
/// across the display, and while the device is partly folded they step to
/// one side of the fold so the mic never rests in the crease.
struct KeyboardLane: Equatable {
    var minX: CGFloat
    var width: CGFloat

    static let maxWidth: CGFloat = 560

    init(proxy: GeometryProxy, wide: Bool) {
        let full = proxy.size.width
        guard wide, full > Self.maxWidth else {
            minX = 0
            width = full
            return
        }
        guard let fold = FoldGeometry.verticalFold(in: proxy, includeInactive: false) else {
            width = Self.maxWidth
            minX = (full - width) / 2
            return
        }
        // The roomier side, the trailing one when they match.
        let leadingRoom = fold.minX
        let trailingRoom = full - fold.maxX
        if trailingRoom >= leadingRoom {
            width = min(Self.maxWidth, trailingRoom)
            minX = fold.maxX + (trailingRoom - width) / 2
        } else {
            width = min(Self.maxWidth, leadingRoom)
            minX = (leadingRoom - width) / 2
        }
    }
}
