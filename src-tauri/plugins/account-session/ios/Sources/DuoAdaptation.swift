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

  /// 半开折痕框：铰链 partiallyOpen 且保留区域 division active 且
  /// 折痕中心落在窗口 25%–75% 才算半开。任一信号缺失（旧 SDK、
  /// 铰链桥不可用、折痕贴边）返回 nil，调用方回退普通布局，
  /// 不把 fullyOpen 的 division 区域误判成半开。
  var halfOpenFoldFrame: CGRect? {
    guard hingeStatus == "partiallyOpen", let fold = foldFrame,
          fold.width > 0 || fold.height > 0,
          let wv = hostWebView, wv.bounds.width > 0, wv.bounds.height > 0 else {
      return nil
    }
    if fold.height >= fold.width {
      // 竖折痕（横屏半开）：中心 x 在中段
      let cx = fold.midX / wv.bounds.width
      guard cx > 0.25, cx < 0.75 else { return nil }
    } else {
      // 横折痕（竖屏半开）：中心 y 在中段
      let cy = fold.midY / wv.bounds.height
      guard cy > 0.25, cy < 0.75 else { return nil }
    }
    return fold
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
    // 半开进/出时原生会话框与返回胶囊要同步避折痕，不能只等前端。
    // refreshLayout 内部对 nativeRailVisible 的回写有 didSet 去重，
    // 不会递归成环。
    DuoNativeRail.shared.refreshLayout()
    AccountSessionCoordinator.shared.relayoutEmbeddedSession()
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
// 前端语义（第四轮）：visible 只在网页会话打开且无弹窗时为 true——
// 会话铺满右边缘后 CSS rail 被原生会话 VC 盖住，靠这颗悬浮胶囊
// 导航；列表页用 CSS rail。视觉与 CSS 胶囊同款：透亮玻璃 + 浅色
// 透镜 pill，会话上自动深色变体透出底下内容。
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
  private var lensView: UIView?
  private var isPanning = false
  private var lastPanEndedAt: Date = .distantPast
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

  /// 会话框是否可铺满右边缘：原生胶囊能悬浮其上才铺满，
  /// 否则会话框让出 rail 带，CSS rail 回退可用，不会无导航。
  var canFloatOverSession: Bool {
    glassAvailable && frontendVisible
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
    lensView = nil

    #if compiler(>=6.2)
    if #available(iOS 26.0, *) {
      let glass = UIGlassEffect(style: .regular)
      glass.isInteractive = true
      let effectView = UIVisualEffectView(effect: glass)
      effectView.cornerConfiguration = .capsule()
      effectView.clipsToBounds = true
      superview.addSubview(effectView)

      // 透镜 pill：压在按钮之下、玻璃之上，跟手移动（仿微信/网页 .duo-lens）
      let lens = UIView()
      lens.isUserInteractionEnabled = false
      lens.layer.borderWidth = 1
      lens.layer.shadowColor = UIColor.black.cgColor
      lens.layer.shadowOpacity = 0.18
      lens.layer.shadowRadius = 7
      lens.layer.shadowOffset = CGSize(width: 0, height: 3)
      effectView.contentView.addSubview(lens)
      lensView = lens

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
    // 划选松手后按钮的 touchUpInside 可能补发，吞掉防重复切换
    guard Date().timeIntervalSince(lastPanEndedAt) > 0.35 else { return }
    guard sender.tag >= 0, sender.tag < tabOrder.count else { return }
    let tab = tabOrder[sender.tag]
    selectedTab = tab
    updateButtonAppearances(animated: true)
    DuoBridge.shared.emitNativeTabSelected(tab)
  }

  @objc private func backTapped() {
    // 划过返回钮松手不算点按返回
    guard Date().timeIntervalSince(lastPanEndedAt) > 0.35 else { return }
    // 网页会话嵌入时先关会话，再通知前端收尾（单聊 modal / 群聊返回）
    AccountSessionCoordinator.shared.closeEmbeddedSessionFromRail()
    DuoBridge.shared.emitNativeBackSelected()
  }

  /// 手指划选（仿微信）：跨到新项立即发 tab 事件、前端当场切换，
  /// 不等松手；透镜跟手，当前项放大，跨项震动。返回钮不参与划选。
  @objc private func railPanned(_ gesture: UIPanGestureRecognizer) {
    guard let rail = railView, !showBack else { return }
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
      guard abs(gesture.translation(in: rail).y) > 6 || isPanning else { return }
      let wasPanning = isPanning
      isPanning = true
      var crossed = false
      if let tab = tabAtPoint() {
        previewTab = tab
        if tab != selectedTab {
          selectedTab = tab
          crossed = true
          selectionFeedback.selectionChanged()
          DuoBridge.shared.emitNativeTabSelected(tab)
        }
      }
      // 外观只在起滑/跨项时刷新，透镜每帧跟手，避免 crossDissolve 叠加闪烁
      if crossed || !wasPanning {
        updateButtonAppearances(animated: true)
      }
      layoutLens(fingerY: point.y)
    case .ended, .cancelled, .failed:
      if isPanning {
        lastPanEndedAt = Date()
      }
      isPanning = false
      previewTab = nil
      updateButtonAppearances(animated: true)
      layoutLens(animated: true)
    default:
      break
    }
  }

  /// 透镜定位：滑动中中心跟手指（钳在首/末项中心之间）并微放大，
  /// 其余时候弹簧落到当前项。尺寸取当前项按钮框、左右内缩 5。
  private func layoutLens(fingerY: CGFloat? = nil, animated: Bool = false) {
    guard let rail = railView, let lens = lensView, !rail.isHidden else { return }
    let current = previewTab ?? selectedTab
    guard let button = buttons[current] else { return }
    let frame = button.convert(button.bounds, to: rail)
    var centerY = frame.midY
    if let fingerY = fingerY,
       let first = buttons[tabOrder[0]],
       let last = buttons[tabOrder[tabOrder.count - 1]] {
      let minY = first.convert(first.bounds, to: rail).midY
      let maxY = last.convert(last.bounds, to: rail).midY
      centerY = max(minY, min(maxY, fingerY))
    }
    let target = CGRect(
      x: 5, y: centerY - frame.height / 2,
      width: max(0, rail.bounds.width - 10), height: frame.height
    )
    let apply = {
      lens.frame = target
      lens.layer.cornerRadius = target.height / 2
      lens.transform = fingerY != nil
        ? CGAffineTransform(scaleX: 1.07, y: 1.07)
        : .identity
    }
    if animated && !UIAccessibility.isReduceMotionEnabled {
      UIView.animate(
        withDuration: 0.32, delay: 0,
        usingSpringWithDamping: 0.72, initialSpringVelocity: 0.4,
        options: [.allowUserInteraction, .beginFromCurrentState]
      ) { apply() }
    } else {
      apply()
    }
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
    // 透镜与 CSS 胶囊同款：浅色半透 pill + 高光描边；
    // 深色会话上仍是浅色透镜，透出底下内容、文字转白可读
    if let lens = lensView {
      lens.backgroundColor = themeDark
        ? UIColor.white.withAlphaComponent(0.26)
        : UIColor.white.withAlphaComponent(0.62)
      lens.layer.borderColor = UIColor.white
        .withAlphaComponent(themeDark ? 0.45 : 0.85).cgColor
    }
    if let back = backButton {
      back.isHidden = !showBack
      var backConfig = UIButton.Configuration.plain()
      backConfig.image = UIImage(
        systemName: "chevron.backward",
        withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold, scale: .medium)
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
    // 进会话只留返回：tab 钮与透镜全藏，与列表页 CSS 胶囊同尺寸同玻璃，
    // 不再出现巨大双层选中图标
    lensView?.isHidden = showBack
    for tab in tabOrder {
      guard let button = buttons[tab] else { continue }
      button.isHidden = showBack
      let selected = tab == (previewTab ?? selectedTab)
      var config = UIButton.Configuration.plain()
      config.image = UIImage(
        systemName: symbolName(for: tab, selected: selected),
        withConfiguration: UIImage.SymbolConfiguration(
          pointSize: 15, weight: selected ? .semibold : .regular, scale: .medium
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
      // 选中 pill 由透镜承担，按钮本身透明；前景靠 trait 明暗：
      // 深色玻璃上 .label 为白、.secondaryLabel 为半透白
      config.baseForegroundColor = selected ? .label : .secondaryLabel
      config.background.backgroundColor = .clear
      if animated && !UIAccessibility.isReduceMotionEnabled {
        UIView.transition(
          with: button, duration: 0.2, options: [.transitionCrossDissolve, .allowUserInteraction]
        ) {
          button.configuration = config
        }
      } else {
        button.configuration = config
      }
      // 当前项放大（划选中保持，落定后弹簧回落由下一次刷新触发）
      let targetScale: CGFloat = selected && isPanning ? 1.14 : 1.0
      if animated && !UIAccessibility.isReduceMotionEnabled {
        UIView.animate(
          withDuration: 0.24, delay: 0,
          usingSpringWithDamping: 0.6, initialSpringVelocity: 0.5,
          options: [.allowUserInteraction, .beginFromCurrentState]
        ) {
          button.transform = CGAffineTransform(scaleX: targetScale, y: targetScale)
        }
      } else {
        button.transform = CGAffineTransform(scaleX: targetScale, y: targetScale)
      }
    }
    if let badge = badgeLabel {
      badge.isHidden = showBack || unreadCount <= 0
      badge.text = unreadCount > 99 ? "99+" : "\(unreadCount)"
    }
    warnDot?.isHidden = showBack || !(unreadCount <= 0 && hasAuthWarning)
    updateDot?.isHidden = showBack || !hasUpdate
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
      // 胶囊收起（弹窗/关会话/不可用）：会话框回到让 rail 带的框
      AccountSessionCoordinator.shared.relayoutEmbeddedSession()
      return
    }
    superview.bringSubviewToFront(rail)
    rail.isHidden = false
    // 与网页主题同步 trait，玻璃明暗与前景色才对（治灰紫发白）；
    // 会话上前端传 dark，玻璃透出底下深色内容而非灰实心
    rail.overrideUserInterfaceStyle = themeDark ? .dark : .light
    #if compiler(>=6.2)
    if #available(iOS 26.0, *), let glass = rail.effect as? UIGlassEffect {
      glass.tintColor = themeDark
        ? UIColor.black.withAlphaComponent(0.08)
        : UIColor.white.withAlphaComponent(0.06)
    }
    #endif

    let width: CGFloat = bounds.width >= 560 ? 64 : 56
    let height: CGFloat = showBack ? 76 : 196
    let x = bounds.width - 10 - width
    var y = (bounds.height - height) / 2
    // 避开右上状态簇与 home indicator
    let minY = wv.safeAreaInsets.top + 64
    let maxY = bounds.height - wv.safeAreaInsets.bottom - height - 12
    if keyboardHeight > 0 {
      y = min(y, bounds.height - keyboardHeight - height - 12)
    }
    y = max(minY, min(y, max(minY, maxY)))
    // 竖屏半开：返回胶囊落下半屏控制区（折痕以下居中），不压上半屏内容。
    // 横屏半开（竖折痕）胶囊本就在右半屏，位置不变。
    if let fold = DuoBridge.shared.halfOpenFoldFrame, fold.width > fold.height {
      let lowerTop = fold.maxY
      let lowerHeight = bounds.height - lowerTop - wv.safeAreaInsets.bottom
      if lowerHeight > height {
        y = lowerTop + (lowerHeight - height) / 2
      }
    }
    rail.frame = CGRect(x: x, y: y, width: width, height: height)

    // 角标定位：消息按钮右上 / 我按钮右上
    if let badge = badgeLabel, !badge.isHidden {
      let badgeWidth: CGFloat = unreadCount > 9 ? 26 : 16
      badge.frame = CGRect(x: width - badgeWidth - 4, y: showBack ? 64 : 8, width: badgeWidth, height: 16)
    }
    warnDot?.frame = CGRect(x: width - 16, y: showBack ? 66 : 10, width: 8, height: 8)
    updateDot?.frame = CGRect(x: width - 16, y: height - 58, width: 8, height: 8)

    updateButtonAppearances()
    if !isPanning {
      layoutLens()
    }
    DuoBridge.shared.nativeRailVisible = true
    // 胶囊悬浮就位：会话框铺满到右边缘（横向右栏到边/外屏全宽到边）
    AccountSessionCoordinator.shared.relayoutEmbeddedSession()
    // 会话框扩张后把胶囊再提到最前，防被会话 view 盖住
    superview.bringSubviewToFront(rail)
  }
}
