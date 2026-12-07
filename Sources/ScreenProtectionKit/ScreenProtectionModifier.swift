import SwiftUI
import UIKit

// MARK: - SwiftUI 接入

/// 通过真实的 UIView.window 绑定策略，避免全局 keyWindow 误选以及异步 task 覆盖新页面策略。
/// 作为 SwiftUI background 挂载，只负责提供所属窗口及生命周期，不绘制业务内容。
private struct ScreenProtectionProbe: UIViewRepresentable {
    /// SwiftUI 根容器根据栈顶路由计算得到的当前策略。
    let secure: Bool
    let service: SecureScreen
    /// 为当前 SwiftUI 视图身份创建探针；这时可能还没有 window，由 didMoveToWindow 补登记。
    func makeUIView(context: Context) -> ScreenProtectionView {
        ScreenProtectionView(secure: secure, service: service)
    }
    /// 原探针保留 owner 身份，只更新策略；服务会忽略窗口和策略均未变化的普通重绘。
    func updateUIView(_ view: ScreenProtectionView, context: Context) { view.update(secure: secure, service: service) }
    /// SwiftUI 真正拆除这个探针时撤销声明，与 didMoveToWindow(nil) 的清理可以重复调用。
    static func dismantleUIView(_ view: ScreenProtectionView, coordinator: ()) { view.detach() }
}

/// UIKit 侧的生命周期桥梁，owner 跟随视图实例，而不是跟随每次重新生成的 SwiftUI struct。
@MainActor
public final class ScreenProtectionView: UIView {
    /// 稳定的声明身份，保证一个容器销毁或迁移时只撤销 / 更新自己的策略。
    private let owner = UUID()
    /// 即使还没挂到窗口，也先保存最近一次 SwiftUI 更新的策略。
    private var secure: Bool
    private var service: SecureScreen
    public init(secure: Bool, service: SecureScreen? = nil) {
        self.service = service ?? .shared
        self.secure = secure
        super.init(frame: .zero)
        // 探针始终不接收触摸；真正需要拦截触摸时由独立遮罩负责。
        isUserInteractionEnabled = false
    }
    /// 只支持代码创建，初始化时必须明确提供策略。
    public required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    /// 视图进入窗口时登记，离开窗口时撤销；迁移到另一个窗口时复用同一个 owner。
    /// 服务重新计算后会恢复原窗口，并按新窗口的有效策略决定是否安装保护。
    public override func didMoveToWindow() {
        super.didMoveToWindow()
        if let window { service.setSecure(secure, for: owner, in: window) }
        else { detach() }
    }
    /// 尚未挂载时只保存值；已经挂载时立即把最新策略同步到实际窗口。
    public func update(secure: Bool, service newService: SecureScreen? = nil) {
        if let newService, service !== newService {
            detach()
            service = newService
        }
        self.secure = secure
        if let window { service.setSecure(secure, for: owner, in: window) }
    }
    /// 可以由多条销毁路径调用，字典按 owner 删除使重复清理保持幂等。
    public func detach() { service.removeProtection(for: owner) }
}


/// Declares the protection policy for the window containing the modified view.
public struct ScreenProtectionModifier: ViewModifier {
    private let secure: Bool
    private let service: SecureScreen

    @MainActor public init(_ secure: Bool = true, service: SecureScreen? = nil) {
        self.secure = secure
        self.service = service ?? .shared
    }

    public func body(content: Content) -> some View {
        content.background(ScreenProtectionProbe(secure: secure, service: service))
    }
}

public extension View {
    @MainActor func screenProtection(_ secure: Bool = true, service: SecureScreen? = nil) -> some View {
        modifier(ScreenProtectionModifier(secure, service: service))
    }
}
