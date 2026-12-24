// Modified by Michael Tyson for Outpost.
// FILE: OnboardingView.swift
// Purpose: Split onboarding flow — swipeable pages with fixed bottom bar.
// Layer: View
// Exports: OnboardingView
// Depends on: SwiftUI, OnboardingWelcomePage, OnboardingFeaturesPage, OnboardingPairingPage

import SwiftUI

struct OnboardingView: View {
    let onScanQRCode: () -> Void
    let onPairWithCode: () -> Void
    @State private var currentPage = 0
    @State private var isShowingMacSetup = false

    private let pageCount = 3
    private let codexInstallCommand = "npm install -g @openai/codex@latest"

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 0) {
                TabView(selection: $currentPage) {
                    OnboardingWelcomePage()
                        .tag(0)

                    OnboardingFeaturesPage()
                        .tag(1)

                    OnboardingPairingPage()
                        .tag(2)
                }
                .tabViewStyle(.page(indexDisplayMode: .never))

                bottomBar
            }
        }
        .preferredColorScheme(.dark)
        .sheet(isPresented: $isShowingMacSetup) {
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        Text("1. Move Outpost to Applications on your Mac. Make sure Codex is installed and signed in.")
                        Text("2. Open Outpost from the menu bar. Choose the network your iPhone uses and select **Start Outpost**.")
                        Text("3. Choose **At home** for Wi-Fi. If you already use a VPN on both devices, choose **At home and away** to set it up now.")
                        Text("4. Choose **Pair iPhone** and scan the code with Outpost. Keep the code private.")
                        DisclosureGroup("Running from source?") {
                            VStack(alignment: .leading, spacing: 18) {
                                Text("If the Mac app is already running Outpost, use its pairing code and skip these steps.")
                                Text("In Terminal on your Mac, check that you have Node.js 18 or later and npm.")
                                OnboardingCommandCard(command: "node --version")
                                Text("Install the Codex CLI if needed and sign in.")
                                OnboardingCommandCard(command: codexInstallCommand)
                                Text("From the Outpost project folder, run the launcher. Leave Terminal open and scan the code it displays.")
                                OnboardingCommandCard(command: "./run-local-outpost.sh")
                            }
                            .padding(.top, 12)
                        }
                    }
                    .padding()
                }
                .navigationTitle("Set up your Mac")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    Button("Done") { isShowingMacSetup = false }
                }
            }
            .preferredColorScheme(.dark)
        }
    }

    // MARK: - Bottom bar

    private var bottomBar: some View {
        VStack(spacing: 20) {
            // Animated pill dots
            HStack(spacing: 8) {
                ForEach(0..<pageCount, id: \.self) { i in
                    Capsule()
                        .fill(i == currentPage ? Color.white : Color.white.opacity(0.18))
                        .frame(width: i == currentPage ? 24 : 8, height: 8)
                }
            }
            .animation(.spring(response: 0.35, dampingFraction: 0.8), value: currentPage)

            finalPageActions

            OpenSourceBadge(style: .light)
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 12)
        .background(
            LinearGradient(
                colors: [.clear, .black.opacity(0.6), .black],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: 50)
            .offset(y: -50),
            alignment: .top
        )
    }

    // MARK: - State

    @ViewBuilder
    private var finalPageActions: some View {
        if currentPage == pageCount - 1 {
            VStack(spacing: 10) {
                PrimaryCapsuleButton(
                    title: "Scan QR Code",
                    systemImage: "qrcode",
                    action: handleContinue
                )

                secondaryCapsuleButton(
                    title: "Pair with Code",
                    systemImage: "keyboard",
                    action: onPairWithCode
                )

                Button("Help me set up my Mac") { isShowingMacSetup = true }
                    .font(AppFont.subheadline())
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 6)
            }
        } else {
            PrimaryCapsuleButton(
                title: buttonTitle,
                action: handleContinue
            )
        }
    }

    // Offers the first-run manual pairing path without competing visually with the primary QR flow.
    private func secondaryCapsuleButton(title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                OutpostIcon.image(systemName: systemImage)
                    .font(.system(size: 15, weight: .semibold))

                Text(title)
                    .font(AppFont.body(weight: .semibold))
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .frame(height: 54)
            .background(
                Capsule()
                    .fill(Color.white.opacity(0.1))
            )
            .overlay(
                Capsule()
                    .stroke(Color.white.opacity(0.18), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    private var buttonTitle: String {
        switch currentPage {
        case 0: return "Get Started"
        case 1: return "Set Up"
        default: return "Continue"
        }
    }

    private func handleContinue() {
        if currentPage < pageCount - 1 {
            advanceToNextPage()
        } else {
            onScanQRCode()
        }
    }

    private func advanceToNextPage() {
        withAnimation(.easeInOut(duration: 0.3)) {
            currentPage += 1
        }
    }
}

// MARK: - Previews

#Preview("Full Flow") {
    OnboardingView(
        onScanQRCode: {
            print("Scan tapped")
        },
        onPairWithCode: {
            print("Code tapped")
        }
    )
}

#Preview("Light Override") {
    OnboardingView(
        onScanQRCode: {
            print("Scan tapped")
        },
        onPairWithCode: {
            print("Code tapped")
        }
    )
    .preferredColorScheme(.light)
}
