import SwiftUI

struct OnboardingPairingPage: View {
    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 18) {
                    OutpostIcon.image(systemName: "qrcode.viewfinder")
                        .font(.system(size: 36, weight: .light))
                        .foregroundStyle(.white)
                        .frame(width: 80, height: 80)
                        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 22))
                        .accessibilityHidden(true)

                    Text("Pair with your Mac")
                        .font(AppFont.system(size: 28, weight: .bold))
                    Text("Use the same network as your Mac, or connect both devices to your existing VPN if you enabled remote access on the Mac.")
                    Text("Open Outpost in the Mac menu bar. Choose **Start Outpost** if needed, then **Pair iPhone**.")
                    Text("Allow Local Network access so Outpost can find your Mac over Wi-Fi.")
                }
                .font(AppFont.body(weight: .regular))
                .foregroundStyle(.white.opacity(0.85))
                .multilineTextAlignment(.center)
                .lineSpacing(3)
                .padding(.horizontal, 28)
                .padding(.vertical, 24)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }
}

#Preview {
    OnboardingPairingPage()
        .background(.black)
        .preferredColorScheme(.dark)
}
