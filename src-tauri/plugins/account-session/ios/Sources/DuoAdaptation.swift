import Foundation
import Tauri
import UIKit
import WebKit

// iPhone Duo 第三层适配：铰链 / 保留区域桥 + 原生液态玻璃 rail。
//
// 编译守卫（关键）：UIHingeInteraction 与 UIView.reservedRegions 是
// iOS 27.1 SDK 才有的符号，Xcode 27.0 SDK 里根本没有声明，
// if #available 挡不住编译期符号解析。必须整段用
// #if canImport(UIKit, _version: 9127.0.85)（27.1 SDK 的 UIKit
// module version）排除，内层再叠 #available(iOS 27.1, *) 做运行时守卫。
// 对外门面只暴露 String / Double / Bool / CGRect 等旧类型，
// 27.1 类型绝不出现在 #if 之外（包括存储属性与函数签名）。
// 玻璃 API 是 iOS 26.0 首发，用 #if compiler(>=6.2)（Xcode 26+）
// + #available(iOS 26.0, *) 双守卫；旧 SDK / 旧系统自动回退，
// 前端继续用第二层 CSS rail。

struct DuoStatePayload: Encodable {
  var kind: String = "duoState"
  // 27.1 铰链/保留区域 API 是否可用（编译期 + 运行时双满足）
  var supported: Bool = false
  // unknown / closed / partiallyOpen / fullyOpen / unavailable
  var hingeStatus: String = "unavailable"
  var hingeAngleDegrees: Double = -1
  var windowWidth: Double = 0
  var windowHeight: Double = 0
  var safeTop: Double = 0
  var safeLeft: Double = 0
  var safeBottom: Double = 0
  var safeRight: Double = 0
  // right = 右侧竖排栏形态（外屏/内屏横向）或内屏展开；none = 普通形态
  var railSide: String = "none"
  var foldActive: Bool = false
  // vertical = 书本姿态竖折痕；horizontal = 桌面姿态横折痕；none
  var foldOrientation: String = "none"
  var foldX: Double = 0
  var foldY: Double = 0
  var foldWidth: Double = 0
  var foldHeight: Double = 0
  var occlusionActive: Bool = false
  var occlusionX: Double = 0
  var occlusionY: Double = 0
  var occlusionWidth: Double = 0
  var occlusionHeight: Double = 0
  // 原生玻璃 rail 当前是否真实显示；前端据此隐藏 CSS rail，防双 rail
  var nativeRailVisible: Bool = false
}

struct DuoTabEventPayload: Encodable {
  var kind: String = "duoTabSelected"
  var tab: String
}

struct DuoBackEventPayload: Encodable {
  var kind: String = "duoBackSelected"
}

/// 门面：插件与前端只跟它打交道，不直接碰 27.1 类型。
final class DuoBridge {
  static let shared = DuoBridge()

  private weak var hostWebView: WKWebView?
  private var channel: Channel?
  private var impl: AnyObject?
  private var lastEmittedSignature: String = ""

  // 原生 rail 状态（B 层写入，A 层恒为 false）
  var nativeRailVisible: Bool = false {
    didSet {
      if nativeRailVisible != oldValue {
        refresh(force: true)
      }
    }
  }
  /// 原生 rail 的 tab 点击回调（B 层设置）
  var onNativeTabSelected: ((String) -> Void)?

  private var hingeStatus: String = "unavailable"
  private var hingeAngleDegrees: Double = -1
  private var supported: Bool = false
  private var foldFrame: CGRect?
  private var occlusionFrame: CGRect?

  private init() {}

  func attach(webview: WKWebView) {
    hostWebView = webview
    #if canImport(UIKit, _version: 9127.0.85)
    if #available(iOS 27.1, *) {
      if impl == nil {
        let monitor = DuoMonitorImpl()
        monitor.onHinge = { [weak self] status, angleDegrees in
          guard let self = self else { return }
          self.hingeStatus = status
          self.hingeAngleDegrees = angleDegrees
          self.refresh()
        }
        monitor.onRegions = { [weak self] fold, occlusion in
          guard let self = self else { return }
          self.foldFrame = fold
          self.occlusionFrame = occlusion
          self.refresh()
        }
        impl = monitor
        supported = true
        monitor.attach(to: webview)
      } else if let monitor = impl as? DuoMonitorImpl {
        monitor.attach(to: webview)
      }
    }
    #endif
    refresh(force: true)
  }

  func setChannel(_ channel: Channel) {
    self.channel = channel
    lastEmittedSignature = ""
    refresh(force: true)
  }

  func currentPayload() -> DuoStatePayload {
    var payload = DuoStatePayload()
    payload.supported = supported
    payload.hingeStatus = hingeStatus
    payload.hingeAngleDegrees = hingeAngleDegrees
    payload.nativeRailVisible = nativeRailVisible
    if let wv = hostWebView {
      let bounds = wv.bounds
      payload.windowWidth = Double(bounds.width)
      payload.windowHeight = Double(bounds.height)
      let insets = wv.safeAreaInsets
      payload.safeTop = Double(insets.top)
      payload.safeLeft = Double(insets.left)
      payload.safeBottom = Double(insets.bottom)
      payload.safeRight = Double(insets.right)
      // 与第二层 CSS 一致：宽度 >=560（内屏展开）或右安全区 >0
      // （外屏/内屏横向竖排栏形态）时 rail 在右侧；普通 iPhone 为 none。
      payload.railSide = (bounds.width >= 560 || insets.right > 0) ? "right" : "none"
    }
    if let fold = foldFrame, fold.width > 0 || fold.height > 0 {
      payload.foldActive = true
      payload.foldOrientation = fold.height > fold.width ? "vertical" : "horizontal"
      payload.foldX = Double(fold.origin.x)
      payload.foldY = Double(fold.origin.y)
      payload.foldWidth = Double(fold.width)
      payload.foldHeight = Double(fold.height)
    }
    if let occ = occlusionFrame, occ.width > 0, occ.height > 0 {
      payload.occlusionActive = true
      payload.occlusionX = Double(occ.origin.x)
      payload.occlusionY = Double(occ.origin.y)
      payload.occlusionWidth = Double(occ.width)
      payload.occlusionHeight = Double(occ.height)
    }
    return payload
  }

  /// 折叠/旋转/relayout 后调用；状态没实质变化时不重复上报
  /// （角度连续变化不触发上报，前端只判 status）。
  func refresh(force: Bool = false) {
    let payload = currentPayload()
    let signature = [
      payload.supported ? "1" : "0",
      payload.hingeStatus,
      "\(Int(payload.windowWidth))x\(Int(payload.windowHeight))",
      "\(Int(payload.safeTop)),\(Int(payload.safeLeft)),\(Int(payload.safeBottom)),\(Int(payload.safeRight))",
      payload.railSide,
      payload.foldActive
        ? "\(payload.foldOrientation):\(Int(payload.foldX)),\(Int(payload.foldY)),\(Int(payload.foldWidth)),\(Int(payload.foldHeight))"
        : "nofold",
      payload.occlusionActive
        ? "\(Int(payload.occlusionX)),\(Int(payload.occlusionY)),\(Int(payload.occlusionWidth)),\(Int(payload.occlusionHeight))"
        : "noocc",
      payload.nativeRailVisible ? "rail1" : "rail0",
    ].joined(separator: "|")
    if !force && signature == lastEmittedSignature {
      return
    }
    lastEmittedSignature = signature
    if let channel = channel {
      try? channel.send(payload)
    }
  }

  func emitNativeBackSelected() {
    if let channel = channel {
      try? channel.send(DuoBackEventPayload())
    }
  }

  func emitNativeTabSelected(_ tab: String) {
    if let channel = channel {
      try? channel.send(DuoTabEventPayload(tab: tab))
    }
    onNativeTabSelected?(tab)
  }
}

#if canImport(UIKit, _version: 9127.0.85)
/// 探针 view：铺满宿主 superview，在 updateConstraints 里读保留区域。
/// Apple 的正式机制是 UIKit 追踪 updateConstraints 中读过的 region，
/// region 变化时自动重跑；layoutSubviews 里再兜底重查一次。
@available(iOS 27.1, *)
final class DuoProbeView: UIView {
  var onRegions: ((_ fold: CGRect?, _ occlusion: CGRect?) -> Void)?

  override func updateConstraints() {
    readRegions()
    super.updateConstraints()
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    readRegions()
  }

  private func readRegions() {
    // 默认只返回 active 且与本 view 相交的 region；
    // division active = 半开折痕，occlusion active = 相机/灵动岛等遮挡。
    let divisions = reservedRegions(kind: .division)
    let fold = divisions.first(where: { $0.isActive })?.frame
    let occlusions = reservedRegions(kind: .occlusion)
    // 取面积最大的遮挡区（相机/状态簇），供 rail 与顶栏避让
    let occlusion = occlusions
      .filter { $0.isActive }
      .max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height })?
      .frame
    onRegions?(fold, occlusion)
  }
}

@available(iOS 27.1, *)
final class DuoMonitorImpl {
  var onHinge: ((_ status: String, _ angleDegrees: Double) -> Void)?
  var onRegions: ((_ fold: CGRect?, _ occlusion: CGRect?) -> Void)?

  private var interaction: UIHingeInteraction?
  private var probe: DuoProbeView?
  private weak var attachedSuperview: UIView?

  func attach(to webview: WKWebView) {
    guard let superview = webview.superview else {
      // superview 还没就位时稍后重试，插件 relayout 也会再调 refresh
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self, weak webview] in
        guard let self = self, let webview = webview else { return }
        self.attach(to: webview)
      }
      return
    }
    if attachedSuperview === superview, probe != nil {
      probe?.setNeedsUpdateConstraints()
      probe?.setNeedsLayout()
      return
    }
    attachedSuperview = superview

    let probeView = DuoProbeView()
    probeView.isUserInteractionEnabled = false
    probeView.backgroundColor = .clear
    probeView.translatesAutoresizingMaskIntoConstraints = false
    superview.addSubview(probeView)
    NSLayoutConstraint.activate([
      probeView.topAnchor.constraint(equalTo: superview.topAnchor),
      probeView.bottomAnchor.constraint(equalTo: superview.bottomAnchor),
      probeView.leadingAnchor.constraint(equalTo: superview.leadingAnchor),
      probeView.trailingAnchor.constraint(equalTo: superview.trailingAnchor),
    ])
    probeView.onRegions = { [weak self] fold, occlusion in
      self?.onRegions?(fold, occlusion)
    }
    probe = probeView

    // 铰链交互挂在常驻 hierarchy 的 superview 上；
    // handler 里不直接读 reservedRegions（有读到旧值的实测报告），
    // 只触发失效重排，让下一轮 updateConstraints/layout 再读。
    let hingeInteraction = UIHingeInteraction { [weak self] _, update in
      guard let self = self else { return }
      guard let hinge = update.hinge else {
        self.onHinge?("unavailable", -1)
        return
      }
      let status: String
      switch hinge.status {
      case .closed:
        status = "closed"
      case .partiallyOpen:
        status = "partiallyOpen"
      case .fullyOpen:
        status = "fullyOpen"
      default:
        status = "unknown"
      }
      self.onHinge?(status, Double(hinge.angle) * 180.0 / Double.pi)
      self.probe?.setNeedsUpdateConstraints()
      self.probe?.setNeedsLayout()
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
        self?.probe?.setNeedsUpdateConstraints()
        self?.probe?.setNeedsLayout()
      }
    }
    interaction = hingeInteraction
    superview.addInteraction(hingeInteraction)
    probeView.setNeedsUpdateConstraints()
  }
}
#endif

// MARK: - 原生真液态玻璃 rail（B 层）
//
// 只在真玻璃可用（Xcode 26+ SDK 编译 + iOS 26+ 运行）且 Duo 形态
// （内屏展开宽度 >=560，或外屏/横向右安全区 >0）且前端说可见时显示；
// 其余情况一律不显示，前端 CSS rail 接管，绝不双 rail / 无导航。
// 普通 iPhone 右安全区为 0 且宽度 <560，保持底部栏。
final class DuoNativeRail {
  static let shared = DuoNativeRail()

  private weak var hostWebView: WKWebView?
  private var railView: UIVisualEffectView?
  private var buttons: [String: UIButton] = [:]
  private var badgeLabel: UILabel?
  private var warnDot: UIView?
  private var updateDot: UIView?
  private var keyboardHeight: CGFloat = 0
  private var keyboardObservers: [NSObjectProtocol] = []

  private var selectedTab: String = "messages"
  private var previewTab: String?
  private var frontendVisible: Bool = false
  private var showBack: Bool = false
  private var themeDark: Bool = false
  private var backButton: UIButton?
  private var stackView: UIStackView?
  private let selectionFeedback = UISelectionFeedbackGenerator()
  private var unreadCount: Int = 0
  private var hasAuthWarning: Bool = false
  private var hasUpdate: Bool = false

  private let tabOrder = ["messages", "contacts", "me"]

  private init() {
    let center = NotificationCenter.default
    keyboardObservers.append(center.addObserver(
      forName: UIResponder.keyboardWillShowNotification, object: nil, queue: .main
    ) { [weak self] note in
      if let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect {
        self?.keyboardHeight = frame.height
        self?.refreshLayout()
      }
    })
    keyboardObservers.append(center.addObserver(
      forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main
    ) { [weak self] _ in
      self?.keyboardHeight = 0
      self?.refreshLayout()
    })
  }

  private var glassAvailable: Bool {
    #if compiler(>=6.2)
    if #available(iOS 26.0, *) {
      return true
    }
    #endif
    return false
  }

  func attach(webview: WKWebView) {
    hostWebView = webview
    refreshLayout()
  }

  func setState(tab: String, visible: Bool, showBack: Bool, theme: String, unread: Int, warn: Bool, update: Bool) {
    selectedTab = tab
    frontendVisible = visible
    self.showBack = showBack
    themeDark = theme == "dark"
    unreadCount = unread
    hasAuthWarning = warn
    hasUpdate = update
    refreshLayout()
  }

  func refreshLabels() {
    updateButtonAppearances()
  }

  private func ensureRailView(in superview: UIView) -> UIVisualEffectView? {
    if let existing = railView, existing.superview === superview {
      return existing
    }
    railView?.removeFromSuperview()
    buttons = [:]

    #if compiler(>=6.2)
    if #available(iOS 26.0, *) {
      let glass = UIGlassEffect(style: .regular)
      glass.isInteractive = true
      let effectView = UIVisualEffectView(effect: glass)
      effectView.cornerConfiguration = .capsule()
      effectView.clipsToBounds = true
      superview.addSubview(effectView)

      let stack = UIStackView()
      stack.axis = .vertical
      stack.spacing = 6
      stack.alignment = .fill
      stack.distribution = .fillEqually
      stack.translatesAutoresizingMaskIntoConstraints = false
      effectView.contentView.addSubview(stack)
      NSLayoutConstraint.activate([
        stack.topAnchor.constraint(equalTo: effectView.contentView.topAnchor, constant: 10),
        stack.bottomAnchor.constraint(equalTo: effectView.contentView.bottomAnchor, constant: -10),
        stack.leadingAnchor.constraint(equalTo: effectView.contentView.leadingAnchor, constant: 6),
        stack.trailingAnchor.constraint(equalTo: effectView.contentView.trailingAnchor, constant: -6),
      ])

      stackView = stack
      let back = UIButton(type: .system)
      back.addTarget(self, action: #selector(backTapped), for: .touchUpInside)
      stack.addArrangedSubview(back)
      backButton = back
      for tab in tabOrder {
        let button = UIButton(type: .system)
        button.tag = tabOrder.firstIndex(of: tab) ?? 0
        button.addTarget(self, action: #selector(tabTapped(_:)), for: .touchUpInside)
        stack.addArrangedSubview(button)
        buttons[tab] = button
      }

      let badge = UILabel()
      badge.font = .systemFont(ofSize: 10, weight: .semibold)
      badge.textColor = .white
      badge.backgroundColor = .systemRed
      badge.textAlignment = .center
      badge.layer.cornerRadius = 8
      badge.clipsToBounds = true
      badge.isHidden = true
      effectView.contentView.addSubview(badge)
      badgeLabel = badge

      let warn = UIView()
      warn.backgroundColor = .systemOrange
      warn.layer.cornerRadius = 4
      warn.isHidden = true
      effectView.contentView.addSubview(warn)
      warnDot = warn

      let dot = UIView()
      dot.backgroundColor = .systemRed
      dot.layer.cornerRadius = 4
      dot.isHidden = true
      effectView.contentView.addSubview(dot)
      updateDot = dot

      let pan = UIPanGestureRecognizer(target: self, action: #selector(railPanned(_:)))
      pan.cancelsTouchesInView = false
      effectView.addGestureRecognizer(pan)
      railView = effectView
      updateButtonAppearances()
      return effectView
    }
    #endif
    return nil
  }

  @objc private func tabTapped(_ sender: UIButton) {
    guard sender.tag >= 0, sender.tag < tabOrder.count else { return }
    let tab = tabOrder[sender.tag]
    selectedTab = tab
    updateButtonAppearances(animated: true)
    DuoBridge.shared.emitNativeTabSelected(tab)
  }

  @objc private func backTapped() {
    // 网页会话嵌入时先关会话，再通知前端收尾（单聊 modal / 群聊返回）
    AccountSessionCoordinator.shared.closeEmbeddedSessionFromRail()
    DuoBridge.shared.emitNativeBackSelected()
  }

  /// 手指划选：按住上下滑高亮跟随，松手落点切换（系统 tab bar 手感）
  @objc private func railPanned(_ gesture: UIPanGestureRecognizer) {
    guard let rail = railView, let stack = stackView else { return }
    let point = gesture.location(in: rail)
    let tabs = tabOrder
    func tabAtPoint() -> String? {
      for tab in tabs {
        guard let button = buttons[tab] else { continue }
        let frame = button.convert(button.bounds, to: rail)
        if point.y >= frame.minY - 3 && point.y <= frame.maxY + 3 {
          return tab
        }
      }
      // 滑出上下界时钳到首/末项
      if let first = buttons[tabs[0]], point.y < first.convert(first.bounds, to: rail).minY {
        return tabs[0]
      }
      return tabs[tabs.count - 1]
    }
    switch gesture.state {
    case .began, .changed:
      guard abs(gesture.translation(in: rail).y) > 6 || previewTab != nil else { return }
      if let tab = tabAtPoint(), tab != previewTab {
        previewTab = tab
        selectionFeedback.selectionChanged()
        updateButtonAppearances(animated: true)
      }
    case .ended:
      if let tab = previewTab {
        previewTab = nil
        if tab != selectedTab {
          selectedTab = tab
          DuoBridge.shared.emitNativeTabSelected(tab)
        }
        updateButtonAppearances(animated: true)
      }
    case .cancelled, .failed:
      previewTab = nil
      updateButtonAppearances(animated: true)
    default:
      break
    }
    _ = stack
  }

  private func symbolName(for tab: String, selected: Bool) -> String {
    switch tab {
    case "messages":
      return selected ? "bubble.left.and.bubble.right.fill" : "bubble.left.and.bubble.right"
    case "contacts":
      return selected ? "person.2.fill" : "person.2"
    default:
      return selected ? "person.crop.circle.fill" : "person.crop.circle"
    }
  }

  private func title(for tab: String) -> String {
    switch tab {
    case "messages":
      return AccountSessionLanguage.text("消息", "Chats")
    case "contacts":
      return AccountSessionLanguage.text("联系人", "Contacts")
    default:
      return AccountSessionLanguage.text("我", "Me")
    }
  }

  private func updateButtonAppearances(animated: Bool = false) {
    if let back = backButton {
      back.isHidden = !showBack
      var backConfig = UIButton.Configuration.plain()
      backConfig.image = UIImage(
        systemName: "chevron.backward",
        withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold)
      )
      backConfig.title = AccountSessionLanguage.text("返回", "Back")
      backConfig.imagePlacement = .top
      backConfig.imagePadding = 3
      backConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attrs in
        var attrs = attrs
        attrs.font = .systemFont(ofSize: 10.5, weight: .semibold)
        return attrs
      }
      backConfig.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 2, bottom: 6, trailing: 2)
      backConfig.baseForegroundColor = .label
      back.configuration = backConfig
    }
    for tab in tabOrder {
      guard let button = buttons[tab] else { continue }
      let selected = tab == (previewTab ?? selectedTab)
      var config = UIButton.Configuration.plain()
      config.image = UIImage(
        systemName: symbolName(for: tab, selected: selected),
        withConfiguration: UIImage.SymbolConfiguration(
          pointSize: 20, weight: selected ? .semibold : .regular
        )
      )
      config.imagePlacement = .top
      config.imagePadding = 3
      config.title = title(for: tab)
      config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attrs in
        var attrs = attrs
        attrs.font = .systemFont(ofSize: 10.5, weight: selected ? .semibold : .regular)
        return attrs
      }
      config.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: 2, bottom: 5, trailing: 2)
      config.baseForegroundColor = selected ? .white : .secondaryLabel
      if selected {
        // 选中色全 App 统一深蓝灰（与网页 --select #334155 同色），绿色只留在线点
        config.background.backgroundColor = UIColor(
          red: 51.0 / 255.0, green: 65.0 / 255.0, blue: 85.0 / 255.0, alpha: 1.0
        )
        config.background.cornerRadius = 16
      } else {
        config.background.backgroundColor = .clear
      }
      // 划选/点选高亮 spring 弹性；减弱动态效果时直接落定
      if animated && !UIAccessibility.isReduceMotionEnabled {
        UIView.transition(
          with: button, duration: 0.2, options: [.transitionCrossDissolve, .allowUserInteraction]
        ) {
          button.configuration = config
        }
        if selected {
          button.transform = CGAffineTransform(scaleX: 1.07, y: 1.07)
          UIView.animate(
            withDuration: 0.38, delay: 0,
            usingSpringWithDamping: 0.55, initialSpringVelocity: 0.6,
            options: [.allowUserInteraction]
          ) {
            button.transform = .identity
          }
        }
      } else {
        button.configuration = config
      }
    }
    if let badge = badgeLabel {
      badge.isHidden = unreadCount <= 0
      badge.text = unreadCount > 99 ? "99+" : "\(unreadCount)"
    }
    warnDot?.isHidden = !(unreadCount <= 0 && hasAuthWarning)
    updateDot?.isHidden = !hasUpdate
  }

  /// 折叠/旋转/键盘/relayout 后调用；位置与第二层 CSS rail 一致：
  /// 右侧安全区带、垂直居中、避右上状态簇，键盘弹出时上移不遮输入框。
  func refreshLayout() {
    guard let wv = hostWebView, let superview = wv.superview else {
      DuoBridge.shared.nativeRailVisible = false
      return
    }
    let bounds = superview.bounds
    let duoForm = bounds.width >= 560 || wv.safeAreaInsets.right > 0
    let shouldShow = glassAvailable && frontendVisible && duoForm && bounds.width > 0
    guard shouldShow, let rail = ensureRailView(in: superview) else {
      railView?.isHidden = true
      DuoBridge.shared.nativeRailVisible = false
      return
    }
    superview.bringSubviewToFront(rail)
    rail.isHidden = false
    // 与网页主题同步 trait，玻璃明暗与前景色才对（治灰紫发白）
    rail.overrideUserInterfaceStyle = themeDark ? .dark : .light

    let width: CGFloat = bounds.width >= 560 ? 64 : 56
    let height: CGFloat = showBack ? 252 : 196
    let x = bounds.width - 10 - width
    var y = (bounds.height - height) / 2
    // 避开右上状态簇与 home indicator
    let minY = wv.safeAreaInsets.top + 64
    let maxY = bounds.height - wv.safeAreaInsets.bottom - height - 12
    if keyboardHeight > 0 {
      y = min(y, bounds.height - keyboardHeight - height - 12)
    }
    y = max(minY, min(y, max(minY, maxY)))
    rail.frame = CGRect(x: x, y: y, width: width, height: height)

    // 角标定位：消息按钮右上 / 我按钮右上
    if let badge = badgeLabel, !badge.isHidden {
      let badgeWidth: CGFloat = unreadCount > 9 ? 26 : 16
      badge.frame = CGRect(x: width - badgeWidth - 4, y: showBack ? 64 : 8, width: badgeWidth, height: 16)
    }
    warnDot?.frame = CGRect(x: width - 16, y: showBack ? 66 : 10, width: 8, height: 8)
    updateDot?.frame = CGRect(x: width - 16, y: height - 58, width: 8, height: 8)

    updateButtonAppearances()
    DuoBridge.shared.nativeRailVisible = true
  }
}
