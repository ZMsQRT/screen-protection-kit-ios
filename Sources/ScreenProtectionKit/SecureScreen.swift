import SwiftUI
import UIKit

// MARK: - 截屏 / 录屏保护

/// 在录屏、投屏或场景失活时，用遮罩覆盖需要保护的窗口。
/// 捕获状态用于持续录屏和投屏，手动截屏由系统处理。
@MainActor
public final class SecureScreen {
    /// 生产环境共享实例；测试可通过 init 注入环境和独立通知中心。
    public static let shared = SecureScreen()

    /// 将系统查询集中起来，便于验证窗口切换、场景失活和捕获状态，无需实际录制用户内容。
    @MainActor
    public struct Environment {
        /// 查询所有已连接场景的窗口，不只查询全局第一个 key window。
        /// 是否可见、是否为普通业务窗口等筛选统一由 refresh() 负责。
        var windows: () -> [UIWindow] = {
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        }
        /// 兜底读取当前活动状态；已收到的场景生命周期事件优先于这个即时查询值。
        /// 有场景时按场景判断，避免其他场景仍在前台时把后台窗口误认为活动窗口。
        var isActive: (UIWindow) -> Bool = { window in
            if let scene = window.windowScene { return scene.activationState == .foregroundActive }
            return UIApplication.shared.applicationState == .active
        }
        /// 这里的捕获指录屏 / 镜像等持续状态，不是用户按下截图键的提前通知。
        var isCaptured: (UIWindow) -> Bool = { window in
            // iOS 17 起使用场景级状态，避免某个显示器录屏导致其他场景一起被遮挡。
            switch window.traitCollection.sceneCaptureState {
            case .active: return true
            case .inactive: return false
            // 场景状态未指定或系统新增枚举值时，才退回屏幕级查询。
            default: return window.screen.isCaptured
            }
        }
        public init() {}

        public init(windows: @escaping () -> [UIWindow], isActive: @escaping (UIWindow) -> Bool,
                    isCaptured: @escaping (UIWindow) -> Bool) {
            self.windows = windows
            self.isActive = isActive
            self.isCaptured = isCaptured
        }
    }

    /// 一个 SwiftUI 容器的声明；外部字典用 owner UUID 区分容器。
    /// secure == false 也是有效声明，可以让支付等豁免页面覆盖较早的保护策略。
    private struct Request {
        /// 不延长窗口生命周期；窗口释放后，下一次刷新会移除这条声明。
        weak var window: UIWindow?
        var secure: Bool
        /// 声明最后实际变更的序号，用于与同窗口其他声明及 native 全局开关比较。
        var order: UInt64
    }

    /// 是否存在要求保护的候选窗口；没有候选窗口时反映 native 的默认策略。
    /// 这是策略状态，不代表遮罩正在显示，也不代表系统截图已确认被拦截。
    public private(set) var isSecure = false
    /// 调试用聚合值：只要有一个仍挂在视图树上且未隐藏的遮罩，就返回 true。
    public var isOverlayVisible: Bool {
        covers.values.contains { $0.superview != nil && !$0.isHidden }
    }

    /// Accessibility description for the privacy cover; updates existing covers as well.
    public var privacyAccessibilityLabel: String = "Privacy Protection" {
        didSet { covers.values.forEach { $0.accessibilityLabel = privacyAccessibilityLabel } }
    }

    public struct AccessibilityIdentifiers: Equatable {
        public let cover: String
        public let blur: String

        public init(cover: String = "screenprotectionkit.cover", blur: String = "screenprotectionkit.blur") {
            self.cover = cover
            self.blur = blur
        }
    }

    /// Identifiers for the cover and blur views, including covers already installed.
    public var accessibilityIdentifiers = AccessibilityIdentifiers() {
        didSet {
            guard accessibilityIdentifiers != oldValue else { return }
            covers.values.forEach { $0.updateAccessibilityIdentifiers(accessibilityIdentifiers) }
        }
    }

    /// 系统依赖与通知源由初始化注入，单元测试无需操作真实录屏或共享通知。
    private let environment: Environment
    private let center: NotificationCenter
    /// native 的全局策略及其最后一次调用序号；没有更新的窗口声明时采用此策略。
    private var defaultSecure = false
    private var defaultOrder: UInt64 = 0
    /// owner -> 容器声明。移除一个 owner 不会删除同窗口其他容器的声明。
    private var requests: [UUID: Request] = [:]
    /// native 与 SwiftUI 共用变更序号，因此两种入口之间也能判断谁更新得更晚。
    private var order: UInt64 = 0
    /// window 的对象标识 -> 已安装的保护，避免 key window 改变后丢失旧窗口记录。
    private var covers: [ObjectIdentifier: ProtectionCover] = [:]
    /// 通知中心返回的观察令牌；不再需要观察时逐个注销。
    private var observers: [NSObjectProtocol] = []
    /// 直接记录 willResignActive 事件，不依赖通知发出时可能尚未变化的 applicationState。
    private var applicationInactive = false
    /// 场景最近一次活动事件的结果；没有事件记录时才查询 environment.isActive。
    private var sceneActivity: [ObjectIdentifier: Bool] = [:]
    /// 断开的场景可能仍被声明中的弱窗口引用短暂看到，刷新时需明确排除。
    private var disconnectedScenes: Set<ObjectIdentifier> = []

    /// 测试可以注入窗口、状态查询和通知中心。
    public convenience init(notificationCenter: NotificationCenter = .default) {
        self.init(environment: Environment(), notificationCenter: notificationCenter)
    }

    public init(environment: Environment, notificationCenter: NotificationCenter = .default) {
        self.environment = environment
        self.center = notificationCenter
    }

    /// native 桥接仍可显式切换所有窗口；之后发生变化的 SwiftUI 策略再覆盖所属窗口。
    /// 即使 secure 与上次相同，也记录本次调用的优先级，保留 native 显式重申策略的语义。
    public func setSecure(_ secure: Bool) {
        order &+= 1
        defaultOrder = order
        defaultSecure = secure
        updateObservation()
        refresh()
    }

    /// 同一窗口存在嵌套容器时，最后变更的策略优先；容器卸载后恢复仍存在的策略。
    /// 仅窗口或布尔值变化时更新序号，避免 SwiftUI 普通重绘抢走较新的临时策略。
    public func setSecure(_ secure: Bool, for owner: UUID, in window: UIWindow) {
        if let existing = requests[owner], existing.window === window, existing.secure == secure { return }
        order &+= 1
        requests[owner] = Request(window: window, secure: secure, order: order)
        updateObservation()
        refresh()
    }

    /// 撤销指定容器的声明并重新计算有效策略，不直接对整个 App 调用 setSecure(false)。
    /// 因此一个页面销毁时，不会无意关闭其他窗口或其他仍存在容器的保护。
    public func removeProtection(for owner: UUID) {
        requests.removeValue(forKey: owner)
        updateObservation()
        refresh()
    }

    // MARK: - 系统事件与状态同步

    /// 按需安装一组观察者，后续重复声明复用同一组令牌。
    /// 即使声明值为 false，只要 owner 仍存在也保留观察，直到最后一条声明被撤销。
    private func updateObservation() {
        guard defaultSecure || !requests.isEmpty else {
            // 默认策略关闭且没有容器声明：注销观察，并清掉上一轮生命周期事件缓存。
            // 实际遮罩由紧接着执行的 refresh() 统一清理。
            observers.forEach(center.removeObserver)
            observers.removeAll()
            applicationInactive = false
            sceneActivity.removeAll()
            disconnectedScenes.removeAll()
            return
        }
        guard observers.isEmpty else { return }
        // 捕获通知兼容屏幕级变化；应用 / 场景通知负责后台快照时序；
        // 窗口通知补上启动时还没有窗口、窗口切换以及隐藏后的清理。
        let names: [Notification.Name] = [
            UIScreen.capturedDidChangeNotification,
            UIApplication.willResignActiveNotification, UIApplication.didBecomeActiveNotification,
            UIScene.willDeactivateNotification, UIScene.didActivateNotification,
            UIScene.didEnterBackgroundNotification, UIScene.willConnectNotification,
            UIScene.didDisconnectNotification,
            UIWindow.didBecomeKeyNotification, UIWindow.didBecomeVisibleNotification,
            UIWindow.didBecomeHiddenNotification,
        ]
        observers = names.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                // queue 为主队列，在通知返回前完成遮挡；另起 Task 可能错过系统的后台快照。
                // Notification 不是 Sendable；通知中心按上面的 `.main` 队列同步交付，
                // 这里不跨任务传递，仅在同一次主执行器调用内读取。
                // nonisolated(unsafe) 只用于桥接这一处非 Sendable 值；不能将该值留给异步任务。
                // assumeIsolated 的前提是上面明确指定了主队列，不能把观察队列改成任意后台队列。
                nonisolated(unsafe) let mainNotification = notification
                MainActor.assumeIsolated { self?.handle(mainNotification) }
            }
        }
    }

    /// 先根据通知含义写入状态，再立即刷新，而不是等待 UIKit 的状态属性稍后更新。
    /// 一个场景失活只影响该场景；应用整体失活标志则会使所有受保护窗口显示遮罩。
    private func handle(_ notification: Notification) {
        switch notification.name {
        case UIApplication.willResignActiveNotification: applicationInactive = true
        case UIApplication.didBecomeActiveNotification: applicationInactive = false
        case UIScene.willDeactivateNotification, UIScene.didEnterBackgroundNotification:
            if let scene = notification.object as? UIScene { sceneActivity[ObjectIdentifier(scene)] = false }
        case UIScene.didActivateNotification:
            if let scene = notification.object as? UIScene { sceneActivity[ObjectIdentifier(scene)] = true }
        case UIScene.didDisconnectNotification:
            // 断开后立即排除该场景，并删除活动状态，避免使用之前的前台活动记录。
            if let scene = notification.object as? UIScene {
                let id = ObjectIdentifier(scene)
                disconnectedScenes.insert(id)
                sceneActivity.removeValue(forKey: id)
            }
        case UIScene.willConnectNotification:
            // 场景重新连接后允许参与窗口筛选；是否活动仍由事件或系统查询决定。
            if let scene = notification.object as? UIScene { disconnectedScenes.remove(ObjectIdentifier(scene)) }
        default: break
        }
        refresh()
    }

    // MARK: - 按窗口应用与恢复保护

    /// 所有策略入口和系统状态变化最终汇入这里；重复调用会复用遮罩。
    private func refresh() {
        // 弱引用窗口已经释放时，不再保留对应容器的陈旧声明。
        requests = requests.filter { $0.value.window != nil }
        var windows: [ObjectIdentifier: UIWindow] = [:]
        // 合并系统窗口列表与探针实际挂载的窗口：探针可能先于全局窗口查询发现目标窗口。
        // 对象标识去重，保证同一个窗口只创建一份遮罩。
        for window in environment.windows() + requests.values.compactMap(\.window) {
            // 只处理可见且有根控制器的普通业务窗口，不把键盘 / 系统高层级窗口纳入管理。
            guard !window.isHidden, window.windowLevel == .normal, window.rootViewController != nil else { continue }
            if let scene = window.windowScene, disconnectedScenes.contains(ObjectIdentifier(scene)) { continue }
            windows[ObjectIdentifier(window)] = window
        }
        // 每个窗口只选择最新的容器声明，再与 native 最近一次全局调用比较序号。
        // 较新的 false 声明同样能胜出，因此登录 / 支付等豁免页面可以解除保护。
        let protected = windows.filter { _, window in
            if let request = requests.values.filter({ $0.window === window }).max(by: { $0.order < $1.order }),
               request.order > defaultOrder { return request.secure }
            return defaultSecure
        }
        isSecure = !protected.isEmpty || (windows.isEmpty && defaultSecure)
        // 先清除失效的遮罩，避免切换窗口或关闭策略后残留。
        for id in Array(covers.keys) where protected[id] == nil {
            guard let cover = covers.removeValue(forKey: id) else { continue }
            cover.captureDidChange = nil
            cover.removeFromSuperview()
        }
        for (id, window) in protected {
            let cover: ProtectionCover
            if let existing = covers[id] {
                cover = existing
            } else {
                cover = ProtectionCover(frame: window.bounds, accessibilityIdentifiers: accessibilityIdentifiers)
                // 遮罩继承窗口的录屏 trait，变化时重新计算。
                cover.captureDidChange = { [weak self] in self?.refresh() }
                covers[id] = cover
            }
            cover.accessibilityLabel = privacyAccessibilityLabel
            let active = window.windowScene.flatMap { sceneActivity[ObjectIdentifier($0)] } ?? environment.isActive(window)
            cover.isHidden = !(applicationInactive || !active || environment.isCaptured(window))
            cover.frame = window.bounds
            if cover.superview !== window { window.addSubview(cover) }
            window.bringSubviewToFront(cover)
        }
    }
}

/// 遮罩随窗口调整尺寸，并直接观察 iOS 17 的场景录屏 trait。
/// 只显示系统高斯模糊背景：出现时拦截触摸，隐藏时恢复正常交互。
@MainActor
private final class ProtectionCover: UIView {
    /// 不在视图内决定策略，交回服务判断窗口是否仍需保护。
    var captureDidChange: (() -> Void)?
    private let blurView = UIVisualEffectView(effect: UIBlurEffect(style: .systemThickMaterial))

    init(frame: CGRect, accessibilityIdentifiers: SecureScreen.AccessibilityIdentifiers) {
        super.init(frame: frame)
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        backgroundColor = .clear
        isOpaque = false
        // 原生材质实时模糊底层画面，覆盖整个窗口（包含安全区）。
        // 保持整层 alpha 为 1，不对模糊效果做淡入淡出。
        blurView.frame = bounds
        blurView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        blurView.isUserInteractionEnabled = false
        addSubview(blurView)

        // 不绘制文字或图标，只向辅助功能说明当前状态，并限制焦点访问底层内容。
        isAccessibilityElement = true
        accessibilityLabel = "Privacy Protection"
        accessibilityViewIsModal = true
        updateAccessibilityIdentifiers(accessibilityIdentifiers)
        // 即使遮罩隐藏，也继续接收场景捕获 trait 变化。
        registerForTraitChanges([UITraitSceneCaptureState.self]) { (view: ProtectionCover, _: UITraitCollection) in
            view.captureDidChange?()
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func updateAccessibilityIdentifiers(_ identifiers: SecureScreen.AccessibilityIdentifiers) {
        accessibilityIdentifier = identifiers.cover
        blurView.accessibilityIdentifier = identifiers.blur
    }
}
