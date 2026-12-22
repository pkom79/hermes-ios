import SwiftUI
import UIKit

/// The Share sheet entry: hands what was shared to one agent.
@objc(ShareViewController)
final class ShareViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        let items = (extensionContext?.inputItems ?? []).compactMap { $0 as? NSExtensionItem }
        let share = ShareModel(items: items) { [weak self] sent in
            guard let context = self?.extensionContext else { return }
            if sent { context.completeRequest(returningItems: nil) } else { context.cancelRequest(withError: CocoaError(.userCancelled)) }
        }
        let host = UIHostingController(rootView: ShareView(model: share))
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
        isModalInPresentation = true
    }
}
