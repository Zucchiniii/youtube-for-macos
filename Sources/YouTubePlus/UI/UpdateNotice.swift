import SwiftUI

/// A small card in the corner saying an update is ready. Not an alert: it does
/// not interrupt a video or take the keyboard.
struct UpdateNotice: View {
    @ObservedObject var updates: UpdateChecker

    var body: some View {
        if updates.showsNotice, let release = updates.ready {
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("YouTube Plus \(release.version) is ready").font(.headline)
                    Text("Choose Later and it installs when you quit.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                HStack {
                    Button("Restart Now") { updates.restartToUpdate() }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                    Button("Later") { updates.showsNotice = false }
                    Spacer(minLength: 12)
                    Link("What's new", destination: release.page).font(.subheadline)
                }
            }
            .padding(14)
            .frame(width: 300)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.white.opacity(0.12)))
            .shadow(color: .black.opacity(0.35), radius: 16, y: 6)
            .padding(16)
        }
    }
}
