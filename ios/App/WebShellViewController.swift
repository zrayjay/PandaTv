import AVFoundation
import UIKit
import WebKit

final class WebShellViewController: UIViewController, WKNavigationDelegate, WKUIDelegate {
  private var webView: WKWebView!
  private var proxyServer: LocalProxyServer?
  private var bootErrorLabel: UILabel?
  private var isFullscreen = false
  private var offlineActive = 0
  private var offlineBackgroundTask: UIBackgroundTaskIdentifier = .invalid
  private var contentProcessRestarts = 0
  private var recoveringShell = false
  private var platformName = "ios"
  private var appVersion = "1.2.3"
  private let configureWebView: (WKWebViewConfiguration) -> Void

  init(configureWebView: @escaping (WKWebViewConfiguration) -> Void = { _ in }) {
    self.configureWebView = configureWebView
    super.init(nibName: nil, bundle: nil)
  }

  required init?(coder: NSCoder) {
    self.configureWebView = { _ in }
    super.init(coder: coder)
  }

  static var browsingOrientations: UIInterfaceOrientationMask {
    UIDevice.current.userInterfaceIdiom == .pad ? .all : .portrait
  }

  override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
    isFullscreen ? .landscape : Self.browsingOrientations
  }

  override var preferredStatusBarStyle: UIStatusBarStyle {
    .lightContent
  }

  override var prefersStatusBarHidden: Bool {
    isFullscreen
  }

  override var prefersHomeIndicatorAutoHidden: Bool {
    isFullscreen
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = UIColor(red: 11.0 / 255.0, green: 12.0 / 255.0, blue: 15.0 / 255.0, alpha: 1.0)
    NotificationCenter.default.addObserver(self, selector: #selector(applicationDidEnterBackground),
      name: UIApplication.didEnterBackgroundNotification, object: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(applicationWillEnterForeground),
      name: UIApplication.willEnterForegroundNotification, object: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(applicationDidBecomeActive),
      name: UIApplication.didBecomeActiveNotification, object: nil)
    startServerAndLoadWebView()
  }

  // iOS grants only a short while in the background; the page resumes the queue when it returns.
  private func keepOfflineCopiesRunning(_ active: Int) {
    offlineActive = active
    if active > 0 {
      beginOfflineBackgroundTask()
    } else {
      endOfflineBackgroundTask()
    }
  }

  @objc private func applicationDidEnterBackground() {
    if offlineActive > 0 { beginOfflineBackgroundTask() }
  }

  @objc private func applicationWillEnterForeground() {
    recoverShell()
  }

  @objc private func applicationDidBecomeActive() {
    recoverShell()
  }

  private func beginOfflineBackgroundTask() {
    guard offlineBackgroundTask == .invalid else { return }
    offlineBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "panda-offline") { [weak self] in
      self?.endOfflineBackgroundTask()
    }
  }

  private func endOfflineBackgroundTask() {
    guard offlineBackgroundTask != .invalid else { return }
    UIApplication.shared.endBackgroundTask(offlineBackgroundTask)
    offlineBackgroundTask = .invalid
  }

  private func startServerAndLoadWebView() {
    let webRoot = Bundle.main.url(forResource: "WebBundle", withExtension: nil)
      ?? Bundle.main.bundleURL.appendingPathComponent("WebBundle")
    let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      ?? FileManager.default.temporaryDirectory
    let storageRoot = appSupport.appendingPathComponent("panda-storage", isDirectory: true)
    let platform = UIDevice.current.userInterfaceIdiom == .pad ? "ipados" : "ios"
    let version = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.2.3"
    platformName = platform
    appVersion = version

    let server = LocalProxyServer(
      webRoot: webRoot,
      storageRoot: storageRoot,
      platformName: platform,
      appVersion: version,
      offlineRoot: appSupport.appendingPathComponent("panda-offline", isDirectory: true)
    )
    server.onNativeAction = { [weak self] event in
      self?.handleNativeAction(event)
    }
    server.onOfflineActive = { [weak self] active in
      self?.keepOfflineCopiesRunning(active)
    }

    do {
      _ = try server.start()
    } catch {
      showBootError()
      return
    }
    self.proxyServer = server

    let config = WKWebViewConfiguration()
    config.allowsInlineMediaPlayback = true
    config.mediaTypesRequiringUserActionForPlayback = []
    config.allowsPictureInPictureMediaPlayback = true
    config.allowsAirPlayForMediaPlayback = true
    configureWebView(config)

    installBootstrap(on: config.userContentController, server: server)

    let wv = WKWebView(frame: view.bounds, configuration: config)
    wv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    wv.isOpaque = false
    wv.backgroundColor = view.backgroundColor
    wv.scrollView.backgroundColor = view.backgroundColor
    wv.scrollView.contentInsetAdjustmentBehavior = .never
    wv.scrollView.bounces = false
    wv.allowsBackForwardNavigationGestures = false
    wv.navigationDelegate = self
    wv.uiDelegate = self
    view.addSubview(wv)
    self.webView = wv

    if let url = URL(string: "\(server.origin)/index.html") {
      wv.load(URLRequest(url: url))
    }
  }

  private func handleNativeAction(_ event: NativeActionEvent) {
    switch event.name {
    case "fullscreen":
      setFullscreen((event.payload["enabled"] as? Bool) ?? false)

    case "open-url":
      if let raw = event.payload["url"] as? String,
         let url = URL(string: raw),
         let scheme = url.scheme?.lowercased(),
         scheme == "https" || scheme == "http"
      {
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
      }

    default:
      break
    }
  }

  func setFullscreen(_ enabled: Bool) {
    guard isFullscreen != enabled else { return }
    isFullscreen = enabled
    guard let scene = viewIfLoaded?.window?.windowScene else { return }

    UIView.animate(withDuration: 0.2) {
      self.setNeedsStatusBarAppearanceUpdate()
    }
    setNeedsUpdateOfHomeIndicatorAutoHidden()

    let target: UIInterfaceOrientation?
    if enabled && !scene.interfaceOrientation.isLandscape {
      target = .landscapeRight
    } else if !enabled && Self.browsingOrientations == .portrait && scene.interfaceOrientation != .portrait {
      target = .portrait
    } else {
      target = nil
    }

    if #available(iOS 16.0, *) {
      setNeedsUpdateOfSupportedInterfaceOrientations()
      if let target {
        let mask: UIInterfaceOrientationMask = target == .landscapeRight ? .landscapeRight : .portrait
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { error in
          NSLog("Panda orientation request failed: %@", error.localizedDescription)
        }
      }
    } else {
      if let target {
        // UIKit pairs interface landscape values with the opposite device-orientation values.
        UIDevice.current.setValue(target.rawValue, forKey: "orientation")
      }
      UIViewController.attemptRotationToDeviceOrientation()
    }
  }

  private func showBootError(_ message: String = "Panda 启动失败") {
    if let existing = bootErrorLabel {
      existing.text = message
      view.bringSubviewToFront(existing)
      return
    }
    let label = UILabel()
    label.translatesAutoresizingMaskIntoConstraints = false
    label.textColor = UIColor(red: 246.0 / 255.0, green: 247.0 / 255.0, blue: 250.0 / 255.0, alpha: 1.0)
    label.font = .systemFont(ofSize: 15)
    label.numberOfLines = 0
    label.textAlignment = .center
    label.text = message
    label.isUserInteractionEnabled = true
    label.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(retryBoot)))
    view.addSubview(label)
    bootErrorLabel = label
    NSLayoutConstraint.activate([
      label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
      label.centerYAnchor.constraint(equalTo: view.centerYAnchor),
      label.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 24),
      label.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -24),
    ])
  }

  // MARK: - WKNavigationDelegate

  func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
               completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
    let space = challenge.protectionSpace
    let internalPort = proxyServer?.publicProxyPort ?? 0
    if space.isProxy(), internalPort != 0,
       ["127.0.0.1", "localhost"].contains(space.host.lowercased()),
       space.port == Int(internalPort) {
      completionHandler(.cancelAuthenticationChallenge, nil)
      return
    }
    completionHandler(.performDefaultHandling, nil)
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    contentProcessRestarts = 0
    bootErrorLabel?.removeFromSuperview()
    bootErrorLabel = nil
  }

  func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
    if (error as NSError).code != NSURLErrorCancelled { showBootError() }
  }

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    if (error as NSError).code != NSURLErrorCancelled { showBootError() }
  }

  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    // Frequent native seeks, or a long stay in the background, can jetsam the
    // WebContent process. Reload the shell instead of leaving a black screen.
    recoverShell(forceReload: true)
  }

  private func recoverShell(forceReload: Bool = false) {
    guard !recoveringShell, let server = proxyServer, webView != nil else { return }
    recoveringShell = true
    defer { recoveringShell = false }

    try? AVAudioSession.sharedInstance().setActive(true)
    let previousOrigin = server.origin
    let healthy = server.probeServing()
    do {
      _ = try server.recoverIfNeeded()
    } catch {
      showBootError()
      return
    }

    let originChanged = server.origin != previousOrigin
    installBootstrap(on: webView.configuration.userContentController, server: server)
    if forceReload || originChanged || !healthy || bootErrorLabel != nil {
      if bootErrorLabel != nil { contentProcessRestarts = 0 }
      reloadShell()
      return
    }

    webView.evaluateJavaScript("document.readyState") { [weak self] _, error in
      guard let self else { return }
      if error != nil { self.reloadShell() }
    }
  }

  @objc private func retryBoot() {
    contentProcessRestarts = 0
    recoverShell(forceReload: true)
  }

  private func reloadShell() {
    guard contentProcessRestarts < 3, let server = proxyServer else {
      showBootError("请重新打开 Panda")
      return
    }
    contentProcessRestarts += 1
    bootErrorLabel?.removeFromSuperview()
    bootErrorLabel = nil
    webView.load(URLRequest(url: shellURL(for: server)))
  }

  private func shellURL(for server: LocalProxyServer) -> URL {
    if let current = webView.url, current.host == "127.0.0.1" || current.host == "localhost" {
      var components = URLComponents(url: current, resolvingAgainstBaseURL: false)
      components?.scheme = "http"
      components?.host = "127.0.0.1"
      components?.port = Int(server.port)
      if let url = components?.url { return url }
    }
    return URL(string: "\(server.origin)/index.html") ?? URL(fileURLWithPath: "/")
  }

  private func installBootstrap(on controller: WKUserContentController, server: LocalProxyServer) {
    let remaining = controller.userScripts.filter { !$0.source.contains("__PANDA_NATIVE__") }
    controller.removeAllUserScripts()
    remaining.forEach { controller.addUserScript($0) }
    let payload: [String: Any] = [
      "token": server.sessionSecret,
      "platform": platformName,
      "version": appVersion,
      "arch": "arm64",
      "origin": server.origin,
    ]
    guard let jsonData = try? JSONSerialization.data(withJSONObject: payload),
          let jsonText = String(data: jsonData, encoding: .utf8) else { return }
    controller.addUserScript(WKUserScript(
      source: "window.__PANDA_NATIVE__ = \(jsonText);",
      injectionTime: .atDocumentStart,
      forMainFrameOnly: true
    ))
  }

  func webView(
    _ webView: WKWebView,
    decidePolicyFor navigationAction: WKNavigationAction,
    decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
  ) {
    guard let url = navigationAction.request.url else {
      decisionHandler(.allow)
      return
    }
    if url.host == "127.0.0.1" || url.host == "localhost" || url.scheme == "about" || url.scheme == "blob" {
      decisionHandler(.allow)
      return
    }
    if navigationAction.navigationType == .linkActivated,
       let scheme = url.scheme?.lowercased(),
       scheme == "http" || scheme == "https"
    {
      UIApplication.shared.open(url, options: [:], completionHandler: nil)
      decisionHandler(.cancel)
      return
    }
    decisionHandler(.allow)
  }

  func webView(
    _ webView: WKWebView,
    createWebViewWith configuration: WKWebViewConfiguration,
    for navigationAction: WKNavigationAction,
    windowFeatures: WKWindowFeatures
  ) -> WKWebView? {
    if let url = navigationAction.request.url,
       let scheme = url.scheme?.lowercased(),
       scheme == "http" || scheme == "https"
    {
      UIApplication.shared.open(url, options: [:], completionHandler: nil)
    }
    return nil
  }
}
