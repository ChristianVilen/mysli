import SwiftUI

/// Uses vector gradients and shapes without `.blur` filter layers so offscreen `PictureWriter` snapshots match live rendering.
struct FeatureSpotlightArtworkView: View {
    let spotlightID: FeatureSpotlightID

    var body: some View {
        Group {
            switch spotlightID {
            case .teamsSpeakerNames:
                TeamsSpeakerNamesArtwork()
            case .knowledgeBases:
                KnowledgeBasesArtwork()
            case .appleOnDeviceSummaries:
                AppleOnDeviceSummariesArtwork()
            case .askAcrossMeetings:
                AskAcrossMeetingsArtwork()
            }
        }
        .accessibilityHidden(true)
    }
}

private struct SpotlightHeroCanvas<Backdrop: View, CardContent: View>: View {
    let backdrop: Backdrop
    let cardContent: CardContent

    init(@ViewBuilder backdrop: () -> Backdrop, @ViewBuilder card: () -> CardContent) {
        self.backdrop = backdrop()
        self.cardContent = card()
    }

    var body: some View {
        let cardShape = UnevenRoundedRectangle(
            topLeadingRadius: 16,
            bottomLeadingRadius: 0,
            bottomTrailingRadius: 0,
            topTrailingRadius: 16,
            style: .continuous
        )
        ZStack(alignment: .bottom) {
            backdrop
            VStack(spacing: 0) {
                Spacer(minLength: 10)
                cardContent
                    .frame(width: 242, alignment: .topLeading)
                    .padding(.horizontal, 18)
                    .padding(.top, 16)
                    .padding(.bottom, 14)
                    .frame(minHeight: 120, maxHeight: 166, alignment: .topLeading)
                    .background(
                        cardShape
                            .fill(Color(red: 0.992, green: 0.992, blue: 0.996))
                            .shadow(color: .black.opacity(0.22), radius: 14, x: 0, y: 6)
                    )
                    .overlay(
                        cardShape
                            .stroke(Color.black.opacity(0.06), lineWidth: 0.5)
                    )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }
}

private struct SoftGlow: View {
    let color: Color
    let center: UnitPoint
    let endRadius: CGFloat

    var body: some View {
        RadialGradient(
            stops: [
                .init(color: color, location: 0.0),
                .init(color: color.opacity(0.45), location: 0.45),
                .init(color: color.opacity(0.0), location: 1.0)
            ],
            center: center,
            startRadius: 0,
            endRadius: endRadius
        )
    }
}

private struct SkeletonLine: View {
    let width: CGFloat
    var height: CGFloat = 6.5
    var opacity: Double = 0.09

    var body: some View {
        Capsule()
            .fill(Color.black.opacity(opacity))
            .frame(width: width, height: height)
    }
}

private struct TeamsSpeakerNamesArtwork: View {
    var body: some View {
        SpotlightHeroCanvas {
            ZStack {
                LinearGradient(
                    colors: [
                        Color(red: 0.85, green: 0.93, blue: 0.30),
                        Color(red: 0.67, green: 0.84, blue: 0.24)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                SoftGlow(color: Color.white.opacity(0.35), center: UnitPoint(x: 0.62, y: 0.08), endRadius: 140)
                Ellipse()
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.13, green: 0.41, blue: 0.28),
                                Color(red: 0.08, green: 0.26, blue: 0.19)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 170, height: 220)
                    .rotationEffect(.degrees(-22))
                    .offset(x: -146, y: 22)
                Ellipse()
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.16, green: 0.45, blue: 0.30),
                                Color(red: 0.08, green: 0.26, blue: 0.19)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .frame(width: 162, height: 192)
                    .rotationEffect(.degrees(18))
                    .offset(x: 152, y: 40)
            }
        } card: {
            VStack(alignment: .leading, spacing: 12) {
                speakerRow(
                    name: "Aino Korhonen",
                    pillFill: Color(red: 0.96, green: 0.78, blue: 0.92),
                    pillText: Color(red: 0.31, green: 0.11, blue: 0.28),
                    lineWidths: [208, 154]
                )
                speakerRow(
                    name: "Mikko Salonen",
                    pillFill: Color(red: 0.86, green: 0.93, blue: 0.40),
                    pillText: Color(red: 0.20, green: 0.25, blue: 0.05),
                    lineWidths: [142]
                )
                speakerRow(
                    name: "Me",
                    pillFill: Color(red: 0.76, green: 0.85, blue: 0.99),
                    pillText: Color(red: 0.10, green: 0.21, blue: 0.44),
                    lineWidths: [180]
                )
            }
        }
    }

    private func speakerRow(name: String, pillFill: Color, pillText: Color, lineWidths: [CGFloat]) -> some View {
        VStack(alignment: .leading, spacing: 5.5) {
            Text(name)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(pillText)
                .padding(.horizontal, 9)
                .padding(.vertical, 3.5)
                .background(Capsule().fill(pillFill))
            ForEach(Array(lineWidths.enumerated()), id: \.offset) { _, width in
                SkeletonLine(width: width)
            }
        }
    }
}

private struct KnowledgeBasesArtwork: View {
    var body: some View {
        SpotlightHeroCanvas {
            ZStack {
                LinearGradient(
                    colors: [
                        Color(red: 0.22, green: 0.32, blue: 0.84),
                        Color(red: 0.14, green: 0.20, blue: 0.56)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                SoftGlow(color: Color(red: 0.38, green: 0.78, blue: 1.0).opacity(0.65),
                         center: UnitPoint(x: 0.16, y: 0.14), endRadius: 175)
                SoftGlow(color: Color(red: 0.62, green: 0.40, blue: 0.98).opacity(0.65),
                         center: UnitPoint(x: 0.88, y: 0.82), endRadius: 175)
            }
        } card: {
            VStack(alignment: .leading, spacing: 11) {
                HStack(spacing: 7) {
                    vaultChip(symbol: "folder.fill", title: "Product Docs", tint: Color(red: 0.22, green: 0.37, blue: 0.86))
                    vaultChip(symbol: "doc.text.fill", title: "Roadmap.md", tint: Color(red: 0.35, green: 0.28, blue: 0.78))
                }
                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(Color(red: 0.24, green: 0.35, blue: 0.84))
                    Text("Matched context")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Color(red: 0.24, green: 0.35, blue: 0.84))
                    Spacer()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5.5)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color(red: 0.92, green: 0.94, blue: 1.0))
                )
                VStack(alignment: .leading, spacing: 7) {
                    SkeletonLine(width: 224, opacity: 0.14)
                    SkeletonLine(width: 192, opacity: 0.10)
                    SkeletonLine(width: 210, opacity: 0.10)
                    SkeletonLine(width: 146, opacity: 0.08)
                }
                .padding(.top, 2)
            }
        }
    }

    private func vaultChip(symbol: String, title: String, tint: Color) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(tint)
            Text(title)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Color(white: 0.16))
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(white: 0.95))
        )
    }
}

private struct AppleOnDeviceSummariesArtwork: View {
    var body: some View {
        SpotlightHeroCanvas {
            ZStack {
                LinearGradient(
                    colors: [
                        Color(red: 0.42, green: 0.32, blue: 0.88),
                        Color(red: 0.78, green: 0.35, blue: 0.58),
                        Color(red: 0.95, green: 0.58, blue: 0.40)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                SoftGlow(color: Color(red: 0.32, green: 0.76, blue: 1.0).opacity(0.62),
                         center: UnitPoint(x: 0.14, y: 0.76), endRadius: 170)
                SoftGlow(color: Color(red: 1.0, green: 0.84, blue: 0.68).opacity(0.45),
                         center: UnitPoint(x: 0.84, y: 0.16), endRadius: 150)
            }
        } card: {
            VStack(alignment: .leading, spacing: 11) {
                HStack(spacing: 6) {
                    pillBadge(
                        symbol: "lock.fill",
                        title: "Stays on this Mac",
                        foreground: Color(red: 0.08, green: 0.42, blue: 0.25),
                        background: Color(red: 0.86, green: 0.97, blue: 0.90)
                    )
                    pillBadge(
                        symbol: "sparkles",
                        title: "On-device",
                        foreground: Color(red: 0.37, green: 0.21, blue: 0.68),
                        background: Color(red: 0.93, green: 0.89, blue: 0.99)
                    )
                }

                VStack(alignment: .leading, spacing: 8.5) {
                    SkeletonLine(width: 132, height: 8, opacity: 0.16)
                    bulletRow(width: 210, tint: Color(red: 0.56, green: 0.34, blue: 0.86))
                    bulletRow(width: 184, tint: Color(red: 0.84, green: 0.36, blue: 0.56))
                    bulletRow(width: 196, tint: Color(red: 0.28, green: 0.58, blue: 0.88))
                    bulletRow(width: 148, tint: Color(red: 0.20, green: 0.66, blue: 0.52))
                }
                .padding(.top, 2)
            }
        }
    }

    private func pillBadge(symbol: String, title: String, foreground: Color, background: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol)
                .font(.system(size: 9.5, weight: .semibold))
            Text(title)
                .font(.system(size: 10.5, weight: .semibold))
        }
        .foregroundStyle(foreground)
        .padding(.horizontal, 8.5)
        .padding(.vertical, 4)
        .background(Capsule().fill(background))
    }

    private func bulletRow(width: CGFloat, tint: Color) -> some View {
        HStack(spacing: 7) {
            Circle()
                .fill(tint.opacity(0.75))
                .frame(width: 5.5, height: 5.5)
            SkeletonLine(width: width)
        }
    }
}

private struct AskAcrossMeetingsArtwork: View {
    var body: some View {
        SpotlightHeroCanvas {
            ZStack {
                LinearGradient(
                    colors: [
                        Color(red: 0.96, green: 0.67, blue: 0.26),
                        Color(red: 0.85, green: 0.42, blue: 0.29)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                SoftGlow(color: Color(red: 1.0, green: 0.89, blue: 0.58).opacity(0.55),
                         center: UnitPoint(x: 0.20, y: 0.12), endRadius: 165)
                Ellipse()
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.13, green: 0.49, blue: 0.51),
                                Color(red: 0.08, green: 0.31, blue: 0.36)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .frame(width: 188, height: 214)
                    .rotationEffect(.degrees(20))
                    .offset(x: 138, y: 36)
            }
        } card: {
            VStack(alignment: .leading, spacing: 11) {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Color(red: 0.80, green: 0.42, blue: 0.14))
                    Text("What did we decide for launch?")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Color(white: 0.16))
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(Color(white: 0.95))
                )

                VStack(alignment: .leading, spacing: 7) {
                    SkeletonLine(width: 222, opacity: 0.14)
                    SkeletonLine(width: 196, opacity: 0.10)
                    SkeletonLine(width: 164, opacity: 0.09)
                }

                HStack(spacing: 6) {
                    citationChip("Product Sync")
                    citationChip("Design Crit")
                }
                .padding(.top, 2)
            }
        }
    }

    private func citationChip(_ title: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "doc.text")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(Color(red: 0.12, green: 0.45, blue: 0.47))
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Color(red: 0.10, green: 0.34, blue: 0.36))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4.5)
        .background(
            Capsule()
                .fill(Color(red: 0.88, green: 0.96, blue: 0.96))
        )
    }
}
