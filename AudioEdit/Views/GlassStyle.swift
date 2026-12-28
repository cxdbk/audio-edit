import SwiftUI

// MARK: - 液态清透玻璃风格
//
// 设计取向：通透优先 —— 低不透明度填充、背景彩色光晕透出来、
// 顶部细高光描边、轻阴影；不用厚重磨砂（regular/thickMaterial 会发灰）。
// 文字可读性靠深色背景 + 白色文字保底，玻璃层只做提亮不抢对比度。
//
// 关于 iOS 26 的 glassEffect（Liquid Glass）：
// 本仓库 CI（.github/workflows/build.yml）跑在 macos-15 且未指定 Xcode 版本，
// 默认是 Xcode 16.x（iOS 18 SDK）。glassEffect 需要 Xcode 26 / iOS 26 SDK
// 才能编译 —— #available 只是运行时检查，SDK 里没有这个符号时照样编译失败。
// 所以这里一律用 ultraThinMaterial + 低透明填充 + 高光描边模拟清透玻璃，
// iOS 16 起全版本一致。等 CI 升到 macos-26 / Xcode 26 后，可在 glassCard /
// 按钮背景里加：
//   if #available(iOS 26.0, *) { content.glassEffect(.regular, in: shape) }
// 注意届时 SwiftUI 自带同名的 GlassButtonStyle，本文件的同名类型会遮蔽它，
// 升级时建议把本文件按钮样式改名为 ClearGlassButtonStyle 再切换。

/// 玻璃风格共用色值。强调色跟随 App 的 accentColor，不另定一套。
enum GlassTheme {
    /// 主文字：纯白，保证在通透玻璃上可读。
    static let primaryText = Color.white
    /// 次级文字：仍保持较高不透明度，避免在光晕上发虚。
    static let secondaryText = Color.white.opacity(0.72)
    /// 玻璃描边高光（顶部最亮 → 底部几乎消失）。
    static func edgeHighlight(peak: Double = 0.38) -> LinearGradient {
        LinearGradient(
            colors: [Color.white.opacity(peak), Color.white.opacity(0.05)],
            startPoint: .top,
            endPoint: .bottom
        )
    }
}

// MARK: - 全屏背景

/// 全屏深色背景：深蓝黑渐变 + 蓝/紫/青三团低透明模糊光晕。
/// 用法：放在 ZStack 最底层，或 `.background(GlassBackground())`。
/// 自带 ignoresSafeArea，光晕尺寸按屏幕比例缩放，iPhone / iPad 都成立。
struct GlassBackground: View {
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            ZStack {
                LinearGradient(
                    colors: [
                        Color(red: 0.035, green: 0.045, blue: 0.10),
                        Color(red: 0.020, green: 0.025, blue: 0.060),
                        Color(red: 0.008, green: 0.010, blue: 0.025)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )

                // 蓝光晕：左上
                glow(color: Color(red: 0.16, green: 0.38, blue: 1.00),
                     opacity: 0.42, diameter: max(w, h) * 1.05)
                    .offset(x: -w * 0.38, y: -h * 0.34)

                // 紫光晕：右上偏中
                glow(color: Color(red: 0.56, green: 0.26, blue: 1.00),
                     opacity: 0.34, diameter: max(w, h) * 0.95)
                    .offset(x: w * 0.42, y: -h * 0.18)

                // 青光晕：左下
                glow(color: Color(red: 0.10, green: 0.78, blue: 0.90),
                     opacity: 0.26, diameter: max(w, h) * 0.90)
                    .offset(x: -w * 0.30, y: h * 0.42)

                // 顶部一层极淡的白光，给玻璃卡片的高光描边一个光源方向感
                glow(color: .white, opacity: 0.07, diameter: w * 1.4)
                    .offset(y: -h * 0.52)
            }
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }

    /// 一团径向衰减的光斑：中心最亮、边缘完全透明，不需要额外 blur。
    private func glow(color: Color, opacity: Double, diameter: CGFloat) -> some View {
        Circle()
            .fill(
                RadialGradient(
                    gradient: Gradient(stops: [
                        .init(color: color.opacity(opacity), location: 0),
                        .init(color: color.opacity(opacity * 0.45), location: 0.45),
                        .init(color: color.opacity(0), location: 1)
                    ]),
                    center: .center,
                    startRadius: 0,
                    endRadius: diameter / 2
                )
            )
            .frame(width: diameter, height: diameter)
    }
}

// MARK: - 玻璃卡片 / 标签

extension View {
    /// 清透玻璃卡片：ultraThinMaterial（最透的一档材质）+ 白 5% 提亮
    /// + 顶部光泽 + 高光描边（白 0.38 → 0.05）+ 轻阴影。
    /// 内容内边距由调用方自己加，本方法只负责玻璃层本身。
    func glassCard(cornerRadius: CGFloat = 20) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return background {
            ZStack {
                shape.fill(.ultraThinMaterial)
                shape.fill(Color.white.opacity(0.05))
                // 顶部光泽：上缘微微发亮，向下迅速消失，强化"清透"而非"磨砂"
                shape.fill(
                    LinearGradient(
                        colors: [Color.white.opacity(0.10), Color.white.opacity(0)],
                        startPoint: .top,
                        endPoint: .center
                    )
                )
            }
            // 材质按深色渲染，避免浅色模式下发白发灰
            .environment(\.colorScheme, .dark)
            .shadow(color: Color.black.opacity(0.28), radius: 18, x: 0, y: 10)
        }
        .overlay {
            shape.strokeBorder(GlassTheme.edgeHighlight(), lineWidth: 1)
        }
    }

    /// 小胶囊标签（时长、格式、状态等）。selected 时用强调色半透明填充。
    func glassChip(selected: Bool = false) -> some View {
        modifier(GlassChip(selected: selected))
    }

    /// 给系统控件（Toggle / Slider 等）统一强调色。
    /// 只上 tint，不改尺寸 —— 可操作区保持系统默认大小。
    func glassTint(_ color: Color = .accentColor) -> some View {
        tint(color)
    }
}

/// 玻璃小胶囊标签的 ViewModifier 实现，一般经 `glassChip()` 调用。
struct GlassChip: ViewModifier {
    var selected: Bool = false

    func body(content: Content) -> some View {
        content
            .font(.caption.weight(.semibold))
            .foregroundStyle(Color.white.opacity(selected ? 1 : 0.88))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background {
                ZStack {
                    Capsule().fill(.ultraThinMaterial)
                    Capsule().fill(
                        selected
                            ? Color.accentColor.opacity(0.38)
                            : Color.white.opacity(0.07)
                    )
                }
                .environment(\.colorScheme, .dark)
            }
            .overlay {
                Capsule().strokeBorder(
                    GlassTheme.edgeHighlight(peak: selected ? 0.50 : 0.32),
                    lineWidth: 0.8
                )
            }
    }
}

// MARK: - 玻璃按钮

/// 胶囊清透玻璃按钮：低透明填充 + 高光描边，按压时缩小并变亮。
/// 高度至少 44pt，满足系统可点按区域要求。
struct GlassButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        GlassButtonBody(configuration: configuration, prominent: false, tint: .accentColor)
    }
}

/// 强调版玻璃按钮：强调色半透明渐变填充 + 同色轻阴影，
/// 用于主操作（导出、开始处理等）。可传 tint 换强调色。
struct GlassProminentButtonStyle: ButtonStyle {
    var tint: Color = .accentColor

    func makeBody(configuration: Configuration) -> some View {
        GlassButtonBody(configuration: configuration, prominent: true, tint: tint)
    }
}

/// 两种按钮共用的实现；单独成 View 是为了读 isEnabled 做禁用态变暗。
private struct GlassButtonBody: View {
    let configuration: ButtonStyle.Configuration
    let prominent: Bool
    let tint: Color
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Color.white)
            .padding(.horizontal, 18)
            .frame(minHeight: 44)
            .background {
                ZStack {
                    if prominent {
                        Capsule().fill(
                            LinearGradient(
                                colors: [tint.opacity(0.68), tint.opacity(0.45)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        // 顶部光泽，和卡片同一光源方向
                        Capsule().fill(
                            LinearGradient(
                                colors: [Color.white.opacity(0.22), Color.white.opacity(0)],
                                startPoint: .top,
                                endPoint: .center
                            )
                        )
                    } else {
                        Capsule().fill(.ultraThinMaterial)
                        Capsule().fill(Color.white.opacity(configuration.isPressed ? 0.16 : 0.08))
                    }
                }
                .environment(\.colorScheme, .dark)
                .shadow(
                    color: prominent ? tint.opacity(0.38) : Color.black.opacity(0.24),
                    radius: prominent ? 14 : 10,
                    x: 0,
                    y: 6
                )
            }
            .overlay {
                Capsule().strokeBorder(
                    GlassTheme.edgeHighlight(peak: prominent ? 0.55 : 0.40),
                    lineWidth: 1
                )
            }
            .brightness(configuration.isPressed ? 0.07 : 0)
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .opacity(isEnabled ? 1 : 0.45)
            .animation(.easeOut(duration: 0.16), value: configuration.isPressed)
    }
}

// MARK: - 预览

struct GlassStyle_Previews: PreviewProvider {
    static var previews: some View {
        ZStack {
            GlassBackground()
            VStack(spacing: 20) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("玻璃卡片")
                        .font(.headline)
                        .foregroundStyle(GlassTheme.primaryText)
                    Text("低透明填充，背景光晕透出来，文字仍清晰。")
                        .font(.subheadline)
                        .foregroundStyle(GlassTheme.secondaryText)
                    HStack(spacing: 8) {
                        Text("MP3").glassChip()
                        Text("03:24").glassChip()
                        Text("已降噪").glassChip(selected: true)
                    }
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
                .glassCard()

                HStack(spacing: 12) {
                    Button("取消") {}
                        .buttonStyle(GlassButtonStyle())
                    Button("导出") {}
                        .buttonStyle(GlassProminentButtonStyle())
                }

                Toggle("强力降噪", isOn: .constant(true))
                    .foregroundStyle(GlassTheme.primaryText)
                    .glassTint()
                Slider(value: .constant(0.6))
                    .glassTint()
            }
            .padding(24)
        }
        .preferredColorScheme(.dark)
    }
}
